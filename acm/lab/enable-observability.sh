#!/usr/bin/env bash
# LAB ONLY: enable ACM observability on a single-node hub with no StorageClass and no S3.
# Steps: local PVs, S4 S3 (bucket "thanos"), Thanos object storage secret, pull secret, MCO.
# Idempotent. Needs oc logged in as cluster-admin on the ACM hub.
set -euo pipefail
cd "$(dirname "$0")"
OBS_NS=open-cluster-management-observability

oc get storageclass local-pv >/dev/null 2>&1 || ./local-pvs.sh

oc get ns s3-lab >/dev/null 2>&1 || oc create ns s3-lab
if ! oc get secret s4-credentials -n s3-lab >/dev/null 2>&1; then
  oc create secret generic s4-credentials -n s3-lab \
    --from-literal=AWS_ACCESS_KEY_ID=thanos \
    --from-literal=AWS_SECRET_ACCESS_KEY="$(openssl rand -hex 16)" \
    --from-literal=UI_USERNAME=admin \
    --from-literal=UI_PASSWORD="$(openssl rand -hex 12)" \
    --from-literal=JWT_SECRET="$(openssl rand -hex 32)"
fi
oc apply -f s3-s4.yaml
oc rollout status deploy/s4 -n s3-lab --timeout=300s
oc wait --for=condition=complete job/make-bucket -n s3-lab --timeout=300s

oc get ns "$OBS_NS" >/dev/null 2>&1 || oc create ns "$OBS_NS"
S3_KEY=$(oc get secret s4-credentials -n s3-lab -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d)
S3_SECRET=$(oc get secret s4-credentials -n s3-lab -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d)
oc create secret generic thanos-object-storage -n "$OBS_NS" --dry-run=client -o yaml \
  --from-literal=thanos.yaml="type: s3
config:
  bucket: thanos
  endpoint: s4.s3-lab.svc:7480
  insecure: true
  access_key: ${S3_KEY}
  secret_key: ${S3_SECRET}
" | oc apply -f -

# The observability components pull from registry.redhat.io with the cluster pull secret.
oc get secret pull-secret -n openshift-config -o jsonpath='{.data.\.dockerconfigjson}' | base64 -d \
  > "${TMPDIR:-/tmp}/pull-secret.json"
oc create secret generic multiclusterhub-operator-pull-secret -n "$OBS_NS" --dry-run=client -o yaml \
  --type=kubernetes.io/dockerconfigjson \
  --from-file=.dockerconfigjson="${TMPDIR:-/tmp}/pull-secret.json" | oc apply -f -
rm -f "${TMPDIR:-/tmp}/pull-secret.json"

oc apply -f mco.yaml
echo "Waiting for MCO to be Ready (several minutes)..."
oc wait --for=condition=Ready mco/observability --timeout=900s
