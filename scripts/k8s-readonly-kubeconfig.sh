#!/usr/bin/env bash
# Generate a least-privilege, namespace-scoped, read-only ServiceAccount kubeconfig
# for passing to `dsh-sbx --k8s-kubeconfig <output-file>` instead of an admin context.
#
# Usage:
#   ./scripts/k8s-readonly-kubeconfig.sh <namespace> [output-file] [duration]
# Example:
#   ./scripts/k8s-readonly-kubeconfig.sh staging ~/.kube/dsh-staging-ro.yaml 4h
set -euo pipefail

NS="${1:-}"
OUT="${2:-${HOME}/.kube/dsh-${NS}-ro.yaml}"
DURATION="${3:-4h}"
SA_NAME="dsh-sandbox-ro"

if [ -z "$NS" ]; then
  echo "Usage: $0 <namespace> [output-file] [token-duration=4h]" >&2
  exit 2
fi

if ! [[ "$NS" =~ ^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$ ]]; then
  echo "k8s-readonly-kubeconfig: invalid Kubernetes namespace '${NS}' (must match DNS-1123 label)" >&2
  exit 2
fi

if ! [[ "$DURATION" =~ ^[0-9]+[smh]$ ]]; then
  echo "k8s-readonly-kubeconfig: invalid token duration '${DURATION}' (expected e.g. 30m, 4h)" >&2
  exit 2
fi

kubectl -n "$NS" apply -f - <<EOF
apiVersion: v1
kind: ServiceAccount
metadata:
  name: ${SA_NAME}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: ${SA_NAME}-view
rules:
  - apiGroups: [""]
    resources: ["pods", "pods/log", "services", "endpoints", "events", "configmaps"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["apps"]
    resources: ["deployments", "replicasets", "statefulsets", "daemonsets"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["batch"]
    resources: ["jobs", "cronjobs"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["networking.k8s.io"]
    resources: ["ingresses"]
    verbs: ["get", "list", "watch"]
  - apiGroups: ["autoscaling"]
    resources: ["horizontalpodautoscalers"]
    verbs: ["get", "list", "watch"]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: ${SA_NAME}-view
subjects:
  - kind: ServiceAccount
    name: ${SA_NAME}
    namespace: ${NS}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: ${SA_NAME}-view
EOF

TOKEN="$(kubectl -n "$NS" create token "$SA_NAME" --duration="$DURATION")"
CLUSTER_NAME="$(kubectl config view --minify -o jsonpath='{.clusters[0].name}')"
SERVER="$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')"
CA_DATA="$(kubectl config view --minify --flatten --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')"

if [ -z "$CLUSTER_NAME" ] || [ -z "$SERVER" ]; then
  echo "k8s-readonly-kubeconfig: could not read current cluster name/server from kubectl config" >&2
  exit 1
fi

umask 077
OUT_DIR="$(dirname "$OUT")"
mkdir -p "$OUT_DIR"
TMP_OUT="$(mktemp "${OUT_DIR%/}/.dsh-kubeconfig.XXXXXX")"
trap 'rm -f "$TMP_OUT"' EXIT INT TERM HUP
chmod 0600 "$TMP_OUT"

{
  printf 'apiVersion: v1\nkind: Config\nclusters:\n  - name: %s\n    cluster:\n      server: %s\n' "$CLUSTER_NAME" "$SERVER"
  if [ -n "$CA_DATA" ]; then
    printf '      certificate-authority-data: %s\n' "$CA_DATA"
  fi
  cat <<EOF
contexts:
  - name: dsh-${NS}-ro
    context:
      cluster: ${CLUSTER_NAME}
      namespace: ${NS}
      user: ${SA_NAME}
current-context: dsh-${NS}-ro
users:
  - name: ${SA_NAME}
    user:
      token: ${TOKEN}
EOF
} > "$TMP_OUT"

mv -f "$TMP_OUT" "$OUT"
trap - EXIT INT TERM HUP

echo "[k8s-ro] Wrote read-only, ${DURATION}-expiring kubeconfig for namespace '${NS}' -> ${OUT}"
echo "[k8s-ro] Note: intentionally excludes 'secrets' and all write/exec verbs."
echo "[k8s-ro] Use with: dsh-sbx --k8s-kubeconfig '${OUT}'"
