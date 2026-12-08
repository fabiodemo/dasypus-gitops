#!/usr/bin/env bash
# Seals the hand-made mlflow secrets that already live in the cluster, so the
# plaintext never touches disk or Git. Run on the VPS, from the repo root,
# after the sealed-secrets controller is running.
#
# Output: apps/mlflow/sealedsecrets.yaml (safe to commit)
set -euo pipefail

NS=mlflow
OUT=apps/mlflow/sealedsecrets.yaml

command -v kubeseal >/dev/null || { echo "kubeseal not found in PATH" >&2; exit 1; }

# Read one key of an existing Secret, decoded.
get_key() { kubectl get secret "$1" -n "$NS" -o jsonpath="{.data.$2}" | base64 -d; }

seal() { # name key
  kubectl create secret generic "$1" -n "$NS" \
    --from-literal="$2=$(get_key "$1" "$2")" \
    --dry-run=client -o yaml \
  | kubeseal --format yaml
}

{
  seal postgres-auth password
  echo "---"
  seal mlflow-basic-auth users
} > "$OUT"

# The controller refuses to overwrite Secrets it did not create unless they opt in.
for s in postgres-auth mlflow-basic-auth; do
  kubectl annotate secret "$s" -n "$NS" sealedsecrets.bitnami.com/managed=true --overwrite
done

echo "Wrote $OUT. Review with: grep -c encryptedData $OUT  (expect 2)"
