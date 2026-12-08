# dasypus-gitops

GitOps repository for a single-node k3s cluster on a small VPS (2 vCPU, 8GB RAM).
Argo CD reconciles everything in this repo; nothing in the cluster is changed by hand.

Currently running: a self-hosted **MLflow** tracking server (PostgreSQL backend,
artifact proxying, TLS via Let's Encrypt, auth at the ingress).

## Architecture

```mermaid
flowchart LR
  dev[git push] --> gh[(GitHub<br/>dasypus-gitops)]
  gh -->|poll every 3 min| argo[Argo CD]
  subgraph k3s [k3s on VPS]
    argo --> root[root app]
    root --> ss[sealed-secrets]
    root --> cm[cert-manager]
    root --> infra[ClusterIssuer]
    root --> ml[mlflow app]
    ml --> mlflow[MLflow server] --> pg[(PostgreSQL)]
    mlflow --> art[(artifacts PVC)]
    traefik[Traefik + BasicAuth] --> mlflow
  end
  user[browser / mlflow client] -->|HTTPS| traefik
  admin[admin over Tailscale] -->|port-forward| argo
```

## Layout

```
bootstrap/          applied once by hand: Argo CD values + root Application
clusters/dasypus/   one Argo CD Application per component (app-of-apps)
infra/issuers/      cluster-scoped config (ClusterIssuer)
apps/mlflow/        MLflow + PostgreSQL manifests (Kustomize)
scripts/            secret sealing, backup before destructive tests
```

Sync order is enforced with sync waves: `argocd` (-3) → `sealed-secrets`, `cert-manager` (-2) → `infra` (-1) → `mlflow` (0).

## Design decisions

| Decision | Why |
|---|---|
| **Argo CD over Flux** | Measured ~4.4Gi available before install; Argo CD (no Dex, no notifications) fits in ~600MB. The UI makes drift and sync state visible, and Argo CD is what most platform teams run. Flux would have saved ~300MB and given native SOPS. |
| **App-of-apps, Argo CD manages itself** | One manual `kubectl apply`. After that, upgrading Argo CD is a commit. Self-management has `prune: false` so a bad commit cannot remove the controller. |
| **Sealed Secrets over SOPS** | No plugin needed in Argo CD, and the encryption key never leaves the cluster. Trade-off: the controller key must be backed up, or every sealed secret in Git is lost with the cluster. |
| **PVCs and namespace marked `Prune=false,Delete=false`** | k3s `local-path` volumes are deleted with their claims. Git restores configuration, not data, so data-bearing objects are never deleted by Argo CD. |
| **Auth at Traefik, not in MLflow** | MLflow's built-in basic-auth app had route-level bypasses (CVE-2026-2652). Proxy-level BasicAuth covers every route. |
| **Argo CD UI only over Tailscale** | No public Ingress for the control plane. Access is `kubectl port-forward` through an SSH session on the tailnet. |
| **Traefik HelmChartConfig stays on the host** | k3s re-applies files in `/var/lib/rancher/k3s/server/manifests/`. Letting Argo CD also own the object would give it two writers. The file is kept as a host-level bootstrap and documented below. |

## Troubleshooting log

**MLflow at 1.7Gi idle, close to its 2Gi limit.** `kubectl top` looked like page cache at first, but the
cgroup's `memory.stat` showed ~1.8GB of `anon` memory. The host process list explained it: besides the
uvicorn worker, MLflow 3.x starts a job runner and about ten Huey consumers for server-side jobs, each
a separate Python process importing mlflow (~240MB RSS). Fixed with `MLFLOW_SERVER_ENABLE_JOB_EXECUTION=false`,
which also removes the job endpoints from the attack surface.

**MLflow OOMKilled.** `mlflow server` starts 4 uvicorn workers by default, which exceeded a 1Gi limit.
Fixed with `--workers 1`, request 512Mi, limit 2Gi.

**UI shows `INTERNAL_ERROR` / "Failed to load child runs".** MLflow 3.5+ ships a security middleware that
blocks cross-origin POSTs. Behind Traefik the server sees internal HTTP, so browser requests from
`https://mlflow.dasypus.cloud` were rejected with 403 `Blocked cross-origin request`.
Fixed with `MLFLOW_SERVER_CORS_ALLOWED_ORIGINS` and `MLFLOW_SERVER_ALLOWED_HOSTS` (the latter avoids "Invalid Host header").

**Traefik redirect to `:8443`.** Redirecting HTTP to the `websecure` entryPoint produced `:8443` (the container port).
The redirect targets `:443` instead.

## Bootstrap (from an existing cluster)

Run on the VPS unless noted.

```bash
# 0. Back up data and remove leftovers that would live outside Git
./scripts/backup-before-test.sh
kubectl delete clusterissuer letsencrypt-staging --ignore-not-found
kubectl delete ingress,service,deployment whoami -n default --ignore-not-found
kubectl delete secret whoami-tls -n default --ignore-not-found

# 1. Tools
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
# kubeseal: grab the linux-amd64 tarball from github.com/bitnami-labs/sealed-secrets/releases

# 2. Pin chart versions (replace placeholders)
helm repo add argo https://argoproj.github.io/argo-helm
helm repo add sealed-secrets https://bitnami-labs.github.io/sealed-secrets
helm repo update
helm search repo argo/argo-cd
helm search repo sealed-secrets/sealed-secrets
sed -i 's/ARGOCD_CHART_VERSION/<x.y.z>/' clusters/dasypus/argocd.yaml
sed -i 's/SEALED_SECRETS_CHART_VERSION/<x.y.z>/' clusters/dasypus/sealed-secrets.yaml

# 3. Point Applications at this repo
grep -rl CHANGE_ME bootstrap clusters | xargs sed -i 's#CHANGE_ME#<github-user>#'

# 4. Confirm reconstructed objects match the live cluster
kubectl get clusterissuer letsencrypt-prod -o yaml   # compare with infra/issuers/
mkdir -p host && sudo cat /var/lib/rancher/k3s/server/manifests/traefik-config.yaml > host/traefik-config.yaml
git add -A && git commit -m "Initial cluster state" && git push

# 5. Install Argo CD (same chart version as in clusters/dasypus/argocd.yaml)
helm install argocd argo/argo-cd -n argocd --create-namespace \
  --version <x.y.z> -f bootstrap/argocd-values.yaml

# 6. Hand over to Git
kubectl apply -f bootstrap/root-app.yaml
kubectl get applications -n argocd -w     # wait for all Synced/Healthy

# 7. Move the hand-made secrets into Git
./scripts/seal-mlflow-secrets.sh
sed -i 's|^# - sealedsecrets.yaml|- sealedsecrets.yaml|' apps/mlflow/kustomization.yaml
git add -A && git commit -m "Seal mlflow secrets" && git push

# 8. Back up the Sealed Secrets key OFF the VPS
kubectl get secret -n kube-system -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml > sealed-secrets-key.yaml
# move it to the NAS / password manager, then: shred -u sealed-secrets-key.yaml
```

## Argo CD UI

From the local machine (over Tailscale):

```bash
ssh -L 8080:localhost:8080 dasypus \
  'kubectl port-forward -n argocd svc/argocd-server 8080:80'
# http://localhost:8080  user: admin
kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 -d
```

## Host-level configuration (not reconciled by Argo CD)

- `host/traefik-config.yaml`: copy of `/var/lib/rancher/k3s/server/manifests/traefik-config.yaml`
  (`externalTrafficPolicy: Local` for real client IPs, HTTP→HTTPS redirect to `:443`).
- OS hardening (SSH keys only via Tailscale, ufw, fail2ban, unattended-upgrades) is documented separately.

## Roadmap

- [ ] Disaster test: delete the `mlflow` Deployment/Ingress and watch Argo CD restore them
- [ ] `pg_dump` CronJob shipping backups to a NAS over Tailscale
- [ ] NetworkPolicy and `runAsNonRoot` for the `mlflow` namespace
- [ ] CI: `kubeconform` + `kustomize build` on every PR
- [ ] Observability: lean kube-prometheus-stack, Grafana and Loki behind Tailscale
# dasypus-gitops
