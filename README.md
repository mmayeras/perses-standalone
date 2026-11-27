# Standalone Perses on OpenShift, with OpenShift login

Perses runs outside the OpenShift console, with its own Route. Users log in with their
OpenShift account and read metrics with **their own permissions**: a user who can view
namespace `foo` sees Perses project `foo` and only the metrics of `foo`.

Tested with the upstream Helm chart `perses/perses` 0.24.0 and Perses v0.55.1.

> Community components (upstream Perses chart and image): not supported by Red Hat.
> The Red Hat build of Perses (Cluster Observability Operator) is delivered as a console
> plugin only; it has no standalone route.

## Prerequisites

- `oc` logged in as cluster-admin, `helm` >= 3.16, `openssl`.
- Cluster Observability Operator installed, for the `perses.dev` RBAC rules aggregated into
  the `view` / `edit` / `admin` roles (see [Permissions](#permissions)). The operator's
  Perses UI plugin does not need to be enabled.
- User workload monitoring enabled if you want metrics of your own applications.

## Install

```bash
./install.sh        # idempotent; prints the Perses URL at the end
```

Disconnected cluster: set `OAUTH_PROXY_IMAGE` and `NGINX_IMAGE` to your mirror, and mirror
`docker.io/persesdev/perses` (set `image.registry` / `image.name` in `helm/values-ocp.yaml`).

## Files

| Path | Content |
| --- | --- |
| `install.sh` | Generates secrets, creates the OAuthClient, applies manifests, provisioning ConfigMap, Helm release |
| `helm/values-ocp.yaml` | Helm values: SCC fix, Kubernetes auth, mounts, provisioning |
| `manifests/00-service-ca.yaml` | ConfigMap `service-ca` (injected service CA, to trust Thanos Querier) |
| `manifests/10-perses-rbac.yaml` | Perses ServiceAccount: `system:auth-delegator` + list namespaces |
| `manifests/20-oauth-proxy.yaml` | oauth-proxy + nginx sidecar (token header, POST-to-GET), Service, Route `perses` (reencrypt) |
| `provisioning/global-thanos.yaml` | GlobalSecret (CA only) + GlobalDatasource Thanos Querier 9091 |
| `provisioning/project-user.yaml` | Example tenant (namespace `user`), generated from the template |
| `provisioning/demo-tenancy-isolation.yaml` | Demo in project `user`: second datasource targeting namespace `user-not-allowed` + dashboard "Tenancy isolation demo" (allowed vs not allowed, side by side) |
| `provisioning/demo-dashboards.yaml` | Project `demo` + dashboard "Cluster overview" (cluster admins only) |
| `templates/tenant-project.yaml` | Tenant template (not loaded): Project, Secret, Datasource Thanos Querier 9092, dashboard "Namespace workloads", placeholder `TENANT` |
| `test/viewer-sa.yaml` | Non-admin test identity (`view` on tenant namespace `user` only) |

The `perses` namespace only hosts Perses itself; it is not a tenant and has no Perses project.

## How it works

1. The browser opens Route `perses` (reencrypt) -> oauth-proxy :8443.
2. oauth-proxy sends the user to the OpenShift login (OAuthClient `perses`, scope `user:full`),
   then passes the user token in `X-Forwarded-Access-Token` to an nginx sidecar (127.0.0.1:8081).
3. nginx rewrites it as `Authorization: Bearer <user token>` and forwards to Service `my-perses` :8080.
   OpenShift oauth-proxy has no option to write the token to `Authorization`, the only header Perses reads.
   nginx also turns the Prometheus plugin's read POSTs (`query`, `query_range`, `labels`, `series`)
   into GETs: Thanos Querier port 9092 maps POST to RBAC verb `create` on pods, which `view` lacks.
4. Perses (Kubernetes authentication and authorization providers) validates the token with a
   TokenReview and checks each action with a SubjectAccessReview on `perses.dev` resources.
   **A Perses project is the namespace of the same name.**
5. On a datasource query, Perses forwards the same user token to Thanos Querier, which applies
   the user's RBAC to the data.

No credential is stored in Perses: datasource secrets only hold the CA.

## Permissions

| Perses object / action | Kubernetes check (user) |
| --- | --- |
| See / edit project `X` and its dashboards | `get` / `create` / `patch` / `delete` `persesdashboards` in namespace `X` |
| Use a project datasource in `X` | `get persesdatasources` in `X` |
| Use a GlobalDatasource | `get persesglobaldatasources` cluster-wide (ClusterRoleBinding) |
| Global / project secrets | `secrets` in the namespace (cluster-wide for global ones) |
| Data from Thanos Querier 9091 (all namespaces) | `cluster-monitoring-view` |
| Data from Thanos Querier 9092 `?namespace=X` | `get pods` in `X` (role `view`) |

The Cluster Observability Operator aggregates the `perses.dev` rights into `view` / `edit` /
`admin`, so a RoleBinding `view` on namespace `X` is enough to read project `X`. Without the
operator, create an aggregated ClusterRole with those rules (group `perses.dev`).

## Key settings

| Setting | Why |
| --- | --- |
| `persistence.securityContext.fsGroup: null` | Chart default `fsGroup: 2000` is refused by SCC `restricted-v2`. `{}` does not remove it (Helm deep-merges maps) |
| `security.enable_auth` + `authentication.providers.kubernetes` + `authorization.provider.kubernetes` | Token validation and RBAC through the Kubernetes API; the caller token is forwarded to datasources |
| `--skip-schema-validation` | The chart 0.24.0 schema does not know `authorization.provider`; Perses v0.55 does |
| `encryption_key_file` | Mandatory (32 bytes) once auth is on. Secret `perses-encryption-key`, generated |
| `secret_file_allowed_directories` | Lets datasource secrets read the mounted CA file |
| Datasource secrets hold **only** `tlsConfig` | A secret with `authorization` would replace the user token with a shared one |
| OAuthClient + `--scope=user:full` | A ServiceAccount used as OAuth client cannot request `user:full`; narrower tokens are refused by Thanos Querier |
| `--pass-access-token` + `--pass-basic-auth=false` | Session token sent in `X-Forwarded-Access-Token`, no `Basic` header |
| nginx sidecar `token-header` | Copies `X-Forwarded-Access-Token` into `Authorization: Bearer`, always overwriting a client-sent `Authorization`. Listens on 127.0.0.1 only |
| nginx POST-to-GET for `/proxy/.../api/v1/{query,query_range,labels,series,parse_query}` | The plugin always POSTs these reads; Thanos Querier 9092 would require `create pods`. Rewritten as GET, so `view` (`get pods`) is enough. Perses API writes stay POST |
| Provisioning ConfigMap | Perses data is on an `emptyDir`; objects are re-created at start and every 10 min |
| `image.version: v0.55.1` | Newer patch release than the chart default |

## Share admin dashboards with tenants

The admin writes a dashboard once; each tenant gets a copy in their own project, and every
copy shows only that tenant's namespace. A dashboard never names a namespace: it names the
datasource `thanos-tenancy`, and each project's `thanos-tenancy` points at its own namespace.

```
templates/tenant-project.yaml                            provisioning/project-team-a.yaml
  Project TENANT                                         Project team-a
  Datasource thanos-tenancy                              Datasource thanos-tenancy
    queryParams.namespace: TENANT     ── generate ──>      queryParams.namespace: team-a
  Dashboard namespace-workloads                          Dashboard namespace-workloads
    query: sum by (pod)(...)                               query: sum by (pod)(...)    (unchanged)
```

### Dashboard rules

Every shared dashboard must follow these rules, or it leaks to the wrong datasource or breaks
in other projects:

1. **No namespace filter in queries.** Write `sum by (pod) (container_memory_working_set_bytes{container!=""})`,
   not `{namespace="team-a"}`. Thanos Querier port 9092 adds the namespace from the datasource.
2. **Name the project datasource in every query:**
   ```yaml
   plugin:
     kind: PrometheusTimeSeriesQuery
     spec:
       datasource: {kind: PrometheusDatasource, name: thanos-tenancy}
       query: ...
   ```
   Without it, a panel can fall back to the cluster-wide GlobalDatasource (9091), which
   tenants cannot query.
3. **No `namespace` variable.** A label-values variable over 9092 can only return the
   datasource's own namespace; it adds nothing.
4. **Namespaced metrics only.** Node or cluster metrics (node-exporter, `kube_node_*`) carry
   no namespace label and return nothing on 9092. Keep those in an admin project (see `demo`).

### Admin workflow

1. Build or edit the dashboard in the UI, in any tenant project (e.g. `user`), following the rules above.
2. Export it:
   ```bash
   oc port-forward -n perses svc/my-perses 18080:8080 &
   percli login http://localhost:18080 --token "$(oc whoami -t)"
   percli describe dashboard <name> -p user -o yaml > /tmp/<name>.yaml
   ```
3. Append it to `templates/tenant-project.yaml` after a `---` line, with `project: TENANT`
   in its metadata.
4. Regenerate the tenant files and re-run the install (next section).

Dashboards saved only in the UI are lost at the next pod restart (`emptyDir`): the template
is the source of truth.

### Add or update tenants

Users with `view` on a namespace see its project, its dashboards and its metrics, and nothing
else. One file per tenant namespace, generated from the template:

```bash
for ns in team-a team-b; do
  sed "s/TENANT/$ns/g" templates/tenant-project.yaml > "provisioning/project-$ns.yaml"
done
./install.sh
```

Re-run the loop after every template change so all tenants get the new dashboards. A Perses
project must have the same name as its namespace. To remove a tenant, delete its file and
re-run `./install.sh` (the pod restart drops it from the emptyDir database).

## Verify

```bash
oc apply -f test/viewer-sa.yaml
oc port-forward -n perses svc/my-perses 18080:8080 &
P=http://localhost:18080
ADM=$(oc whoami -t)                                           # cluster-admin
VW=$(oc create token perses-viewer-test -n perses --duration=1h)

curl -s $P/api/v1/projects                                    # 401
curl -s -H "Authorization: Bearer $ADM" $P/api/v1/projects    # demo, user
curl -s -H "Authorization: Bearer $VW"  $P/api/v1/projects    # user
curl -s -H "Authorization: Bearer $VW"  $P/api/v1/dashboards  # user/namespace-workloads only
curl -s -H "Authorization: Bearer $VW"  "$P/proxy/globaldatasources/thanos-querier/api/v1/query?query=up"
#   403 missing 'read' global permission for 'GlobalDatasource'
curl -s -H "Authorization: Bearer $VW"  "$P/proxy/projects/user/datasources/thanos-tenancy/api/v1/query?query=sum%20by%20(pod)(container_memory_working_set_bytes)&namespace=user"
#   success: pods of namespace user (empty result if it runs no pods)
curl -s -H "Authorization: Bearer $VW"  "$P/proxy/projects/user/datasources/thanos-tenancy/api/v1/query?query=up&namespace=openshift-monitoring"
#   403 Forbidden (... verb=get, resource=pods)
```

The `namespace=` parameter is added by the Prometheus plugin in the browser (`queryParams`),
not by the Perses server: raw `curl` calls must add it. Changing it bypasses nothing:
Thanos Querier checks the user's rights on the namespace asked.

Then open the Route URL in a browser and log in with an OpenShift user.

### Isolation demo

Dashboard "Tenancy isolation demo" (project `user`) runs the same panels against two datasources
of the same project: `thanos-tenancy` (namespace `user`) and `thanos-user-not-allowed`
(namespace `user-not-allowed`). A user with access to `user` only sees data on the left and
`Forbidden (user=..., verb=get, resource=pods)` on the right; a cluster admin sees both. It
shows that the datasource definition grants nothing: Thanos Querier checks the caller's own
token on every query.

Prerequisites: namespaces `user` (user has `view` or more) and `user-not-allowed` (user has no
role), each running at least one pod so the allowed panels show data.
