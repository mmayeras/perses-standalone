#!/usr/bin/env bash
# Standalone Perses on OpenShift with OpenShift login and per-user metric access.
# Idempotent: safe to re-run. Generated secrets are kept if they already exist.
# Needs: oc (logged in as cluster-admin), helm >= 3.16, openssl.
set -euo pipefail
cd "$(dirname "$0")"

# The manifests and provisioning files use namespace "perses" and release "my-perses":
# change them there too if you change these.
NS=perses
RELEASE=my-perses
CHART_VERSION=0.24.0
DOMAIN=$(oc get ingresses.config cluster -o jsonpath='{.spec.domain}')
HOST="perses-${NS}.${DOMAIN}"

# Images (override with env vars, e.g. for a disconnected mirror):
# oauth-proxy = the cluster's own release image (openshift/oauth-proxy image stream),
# nginx = Red Hat UBI nginx (pulled with the cluster pull secret).
OAUTH_PROXY_IMAGE=${OAUTH_PROXY_IMAGE:-$(oc get istag -n openshift oauth-proxy:v4.4 \
  -o jsonpath='{.image.dockerImageReference}')}
NGINX_IMAGE=${NGINX_IMAGE:-registry.redhat.io/ubi9/nginx-126:latest}

oc get ns "$NS" >/dev/null 2>&1 || oc new-project "$NS" >/dev/null

# 1. Generated secrets (created once, never rotated by this script)
if ! oc get secret perses-encryption-key -n "$NS" >/dev/null 2>&1; then
  oc create secret generic perses-encryption-key -n "$NS" \
    --from-literal=key="$(openssl rand -hex 16)"            # 32 bytes, required by enable_auth
fi
if ! oc get secret perses-oauth-proxy -n "$NS" >/dev/null 2>&1; then
  oc create secret generic perses-oauth-proxy -n "$NS" \
    --from-literal=cookie_secret="$(openssl rand -hex 16)" \
    --from-literal=client_secret="$(openssl rand -hex 32)"
fi
CLIENT_SECRET=$(oc get secret perses-oauth-proxy -n "$NS" -o jsonpath='{.data.client_secret}' | base64 -d)

# 2. OAuthClient (cluster-scoped). Holds the same secret as oauth-proxy.
oc apply -f - <<EOF
apiVersion: oauth.openshift.io/v1
kind: OAuthClient
metadata:
  name: perses
grantMethod: auto
redirectURIs:
  - https://${HOST}/oauth/callback
secret: ${CLIENT_SECRET}
EOF

# 3. Service CA, Perses server RBAC, oauth-proxy (+ nginx sidecar) and Route
oc apply -f manifests/00-service-ca.yaml -f manifests/10-perses-rbac.yaml
sed -e "s|OAUTH_PROXY_IMAGE|${OAUTH_PROXY_IMAGE}|" -e "s|NGINX_IMAGE|${NGINX_IMAGE}|" \
  manifests/20-oauth-proxy.yaml | oc apply -f -

# 4. Perses objects (datasources, projects, dashboards) loaded by provisioning.
# On an ACM hub with observability enabled, also load acm/provisioning/ (project "acm-fleet",
# which needs a namespace of the same name).
PROVISIONING=(--from-file=provisioning/)
if oc get multiclusterobservability observability >/dev/null 2>&1; then
  oc get ns acm-fleet >/dev/null 2>&1 || oc create ns acm-fleet >/dev/null
  PROVISIONING+=(--from-file=acm/provisioning/)
fi
oc create configmap perses-provisioning -n "$NS" "${PROVISIONING[@]}" \
  --dry-run=client -o yaml | oc apply -f -

# 5. Perses server
helm repo add perses https://perses.github.io/helm-charts >/dev/null 2>&1 || true
helm repo update perses >/dev/null
# --skip-schema-validation: the chart 0.24.0 schema does not know
# config.security.authorization.provider (Kubernetes authz), which Perses v0.55 supports.
helm upgrade --install "$RELEASE" perses/perses --version "$CHART_VERSION" \
  -n "$NS" -f helm/values-ocp.yaml --skip-schema-validation
# The pod only reloads provisioning files every 10m: restart to pick up ConfigMap changes now.
oc rollout restart statefulset/"$RELEASE" -n "$NS"
oc rollout restart deployment/perses-oauth-proxy -n "$NS"   # nginx reads its ConfigMap at start only
oc rollout status statefulset/"$RELEASE" -n "$NS" --timeout=180s
oc rollout status deployment/perses-oauth-proxy -n "$NS" --timeout=180s

echo "Perses: https://${HOST}"
