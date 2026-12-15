#!/bin/bash

set -e

# Variables
NAMESPACE="openbao"
RELEASE_NAME="openbao"
REPLICAS=3 # must match server.ha.replicas in the values file
RAFT_JOIN_THRESHOLD=3
RAFT_KEY_THRESHOLD=2
SECRET_FILE_UNSEAL_KEYS="secret-unseal-keys-unsealkey.yaml"

# The pods are created asynchronously after the helm install. Wait for all of them,
# otherwise the list below may be incomplete and the missing followers never join the raft cluster.
echo "Waiting for all ${REPLICAS} pods to be created..."
for ((i=0; i<REPLICAS; i++)); do
  kubectl wait -n "$NAMESPACE" --for=create "pod/${RELEASE_NAME}-${i}" --timeout=60s
done

# Get openbao pods
PODS=($(kubectl get pods -n $NAMESPACE -l app.kubernetes.io/name=openbao -o jsonpath="{.items[*].metadata.name}"))
LEADER_POD="${PODS[0]}"

echo "Wait for pod ${LEADER_POD}..."
kubectl wait -n "$NAMESPACE" --for=jsonpath='{.status.phase}'=Running "pod/$LEADER_POD" --timeout=180s

wait_for_openbao_api() {
  local attempts=0
  until kubectl exec -n "$NAMESPACE" "$LEADER_POD" -- bao status -format=json 2>/dev/null | jq -e 'type == "object"' >/dev/null; do
    attempts=$((attempts + 1))
    if [ "$attempts" -ge 30 ]; then
      echo "OpenBao API did not become ready in time"
      kubectl describe pod -n "$NAMESPACE" "$LEADER_POD" || true
      kubectl logs -n "$NAMESPACE" "$LEADER_POD" --tail=200 || true
      exit 1
    fi
    echo "Waiting for OpenBao API on ${LEADER_POD}... (${attempts}/30)"
    sleep 2
  done
}

wait_for_openbao_api

# Initialize openbao on first pod
echo "Initializing openbao on ${PODS[0]}..."
INIT_OUTPUT=$(kubectl exec -n $NAMESPACE "${PODS[0]}" -- bao operator init -format=json -key-shares=$RAFT_JOIN_THRESHOLD -key-threshold=$RAFT_KEY_THRESHOLD)
echo "$INIT_OUTPUT" > openbao-init.json

# Extract keys
UNSEAL_KEYS=($(echo "$INIT_OUTPUT" | jq -r '.unseal_keys_b64[]'))
ROOT_TOKEN=$(echo "$INIT_OUTPUT" | jq -r '.root_token')

# Unseal leader pod
echo "Unsealing leader openbao pod..."
for ((i=0; i<RAFT_KEY_THRESHOLD; i++)); do
    kubectl exec -n "$NAMESPACE" "$LEADER_POD" -- bao operator unseal "${UNSEAL_KEYS[$i]}"
done

echo "Initializing and unsealing other openbao pods..."
for ((i=1; i<${#PODS[@]}; i++)); do
  FOLLOWER="${PODS[$i]}"
  echo "Waiting for pod ${FOLLOWER} to be running..."
  kubectl wait -n "$NAMESPACE" --for=jsonpath='{.status.phase}'=Running "pod/$FOLLOWER" --timeout=180s
  kubectl exec -n $NAMESPACE "$FOLLOWER" -- bao operator raft join "http://${LEADER_POD}.openbao-internal:8200"
  #echo "Unsealing $POD..."
  #kubectl exec -n $NAMESPACE "$FOLLOWER" -- bao operator unseal "${UNSEAL_KEYS[0]}"
  #kubectl exec -n $NAMESPACE "$FOLLOWER" -- bao operator unseal "${UNSEAL_KEYS[1]}"
done

# Write unseal keys directly into the Kubernetes Secret (unsealkey source)
echo "Writing unseal keys directly to Kubernetes Secret..."
cat <<EOF > $SECRET_FILE_UNSEAL_KEYS
apiVersion: v1
stringData:
  unsealKey1: ${UNSEAL_KEYS[0]}
  unsealKey2: ${UNSEAL_KEYS[1]}
  unsealKey3: ${UNSEAL_KEYS[2]}

kind: Secret
metadata:
  labels:
    vault-unsealer.bakito.net/stateful-set: ${RELEASE_NAME}
  name: unseal
  namespace: ${NAMESPACE}
type: Opaque
EOF

kubectl apply -f $SECRET_FILE_UNSEAL_KEYS
