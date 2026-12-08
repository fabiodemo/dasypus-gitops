#!/usr/bin/env bash
# Backs up MLflow state before any destructive test (namespace deletion, rebuild).
# local-path PVs are deleted with their PVCs, so Git alone cannot restore data.
# Run on the VPS. Output goes to ~/backups/mlflow-<timestamp>/
set -euo pipefail

NS=mlflow
DEST="$HOME/backups/mlflow-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DEST"

echo "pg_dump -> $DEST/mlflow.dump"
kubectl exec -n "$NS" deploy/postgres -- pg_dump -U mlflow -Fc mlflow > "$DEST/mlflow.dump"

echo "artifacts -> $DEST/artifacts.tar.gz"
kubectl exec -n "$NS" deploy/mlflow -- tar czf - -C /mlartifacts . > "$DEST/artifacts.tar.gz"

ls -lh "$DEST"
echo
echo "Restore (after the namespace is back and pods are Ready):"
echo "  kubectl exec -i -n $NS deploy/postgres -- pg_restore -U mlflow -d mlflow --clean --if-exists < $DEST/mlflow.dump"
echo "  kubectl exec -i -n $NS deploy/mlflow -- tar xzf - -C /mlartifacts < $DEST/artifacts.tar.gz"
