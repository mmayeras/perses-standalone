#!/usr/bin/env bash
# LAB ONLY: static local PVs on a single-node cluster that has no StorageClass.
# Creates directories under /var/mnt/local-pv on the node and one PV per directory,
# exposed through StorageClass "local-pv" (no provisioner, WaitForFirstConsumer).
# Not for production: no capacity enforcement, data lost if the node is reinstalled.
set -euo pipefail
COUNT=${COUNT:-12}
SIZE=${SIZE:-20Gi}
NODE=${NODE:-$(oc get nodes -o jsonpath='{.items[0].metadata.name}')}
BASE=/var/mnt/local-pv

oc debug node/"$NODE" -q -- chroot /host bash -c "
  for i in \$(seq -w 1 $COUNT); do mkdir -p $BASE/pv\$i; done
  chmod 0777 $BASE/pv*
  chcon -R -t container_file_t $BASE
"

oc apply -f - <<YAML
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: local-pv
provisioner: kubernetes.io/no-provisioner
volumeBindingMode: WaitForFirstConsumer
reclaimPolicy: Retain
YAML

for i in $(seq -w 1 "$COUNT"); do
oc apply -f - <<YAML
apiVersion: v1
kind: PersistentVolume
metadata:
  name: local-pv$i
spec:
  capacity:
    storage: $SIZE
  accessModes: [ReadWriteOnce]
  persistentVolumeReclaimPolicy: Retain
  storageClassName: local-pv
  local:
    path: $BASE/pv$i
  nodeAffinity:
    required:
      nodeSelectorTerms:
        - matchExpressions:
            - key: kubernetes.io/hostname
              operator: In
              values: [$NODE]
YAML
done
