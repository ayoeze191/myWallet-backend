#!/usr/bin/env bash
# Runs the full stack on your laptop in a local Kubernetes cluster (kind =
# "Kubernetes IN Docker": the whole cluster is one Docker container).
#
#   ./scripts/kind-up.sh          # create/update everything
#   ./scripts/smoke-test.sh       # check it works
#   ./scripts/kind-down.sh        # delete the cluster
#
# Needs: docker, kind, kubectl, helm. Safe to re-run: every step is
# "create or update", and existing secrets are kept (see step 4).
#
# Environment overrides:
#   CLUSTER_NAME          default: wallet
#   PAYSTACK_SECRET_KEY   default: a dummy value (Paystack calls will fail,
#                         everything else works)
#   SKIP_MONITORING=1     skip Prometheus/Grafana (faster, ~1.5 GB less RAM)
set -euo pipefail

CLUSTER_NAME="${CLUSTER_NAME:-wallet}"
IMAGE="wallet-api:local"
# Pinned so local, CI and AKS all run the same chart version.
KPS_CHART_VERSION="93.5.0"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

step() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }

for tool in docker kind kubectl helm; do
  command -v "$tool" >/dev/null || { echo "Missing required tool: $tool (see README, 'Run it locally on Kubernetes')"; exit 1; }
done

# ---- 1. Cluster ---------------------------------------------------------------
step "1/5 Cluster '$CLUSTER_NAME'"
if kind get clusters 2>/dev/null | grep -qx "$CLUSTER_NAME"; then
  echo "Already exists, reusing it."
else
  kind create cluster --name "$CLUSTER_NAME" --wait 120s
fi
kubectl config use-context "kind-$CLUSTER_NAME" >/dev/null

# ---- 2. Image -----------------------------------------------------------------
# kind can't see images on your machine's Docker; `kind load` copies the
# image into the cluster's node, standing in for "push to a registry".
step "2/5 Build and load $IMAGE"
docker build -t "$IMAGE" .
kind load docker-image "$IMAGE" --name "$CLUSTER_NAME"

# ---- 3. Monitoring ------------------------------------------------------------
# Installed before the app because the app's ServiceMonitor is a resource
# type that this chart adds to the cluster.
if [[ "${SKIP_MONITORING:-}" == "1" ]]; then
  step "3/5 Monitoring skipped — installing only the ServiceMonitor CRD"
  kubectl apply --server-side -f \
    https://raw.githubusercontent.com/prometheus-operator/prometheus-operator/v0.95.2/example/prometheus-operator-crd/monitoring.coreos.com_servicemonitors.yaml
else
  step "3/5 kube-prometheus-stack $KPS_CHART_VERSION (takes a few minutes the first time)"
  kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
  if ! kubectl -n monitoring get secret grafana-admin >/dev/null 2>&1; then
    kubectl -n monitoring create secret generic grafana-admin \
      --from-literal=admin-user=admin \
      --from-literal=admin-password="$(openssl rand -hex 12)"
  fi
  helm repo add prometheus-community https://prometheus-community.github.io/helm-charts >/dev/null 2>&1 || true
  helm repo update prometheus-community >/dev/null
  helm upgrade --install monitoring prometheus-community/kube-prometheus-stack \
    --version "$KPS_CHART_VERSION" \
    --namespace monitoring \
    --values k8s/monitoring/kube-prometheus-stack-values.yaml \
    --wait --timeout 10m
fi

# ---- 4. Secrets ---------------------------------------------------------------
# On AKS these come from GitHub secrets. Locally they're random values,
# created ONCE: Postgres only reads its password when it first initialises
# its data disk, so changing the secret later would lock the app out.
step "4/5 Secrets"
kubectl apply -f k8s/base/namespace.yaml
if kubectl -n wallet get secret postgres-credentials >/dev/null 2>&1; then
  echo "Secrets already exist, keeping them."
else
  PG_PASSWORD="$(openssl rand -hex 16)" # hex: safe inside a URL, no escaping
  kubectl -n wallet create secret generic postgres-credentials \
    --from-literal=POSTGRES_USER=wallet \
    --from-literal=POSTGRES_DB=wallet \
    --from-literal=POSTGRES_PASSWORD="$PG_PASSWORD"
  kubectl -n wallet create secret generic wallet-api-secrets \
    --from-literal=DATABASE_URL="postgresql://wallet:${PG_PASSWORD}@postgres:5432/wallet" \
    --from-literal=JWT_SECRET="$(openssl rand -hex 32)" \
    --from-literal=PAYSTACK_SECRET_KEY="${PAYSTACK_SECRET_KEY:-sk_test_dummy_local_only}"
fi

# ---- 5. App -------------------------------------------------------------------
step "5/5 Apply k8s/overlays/kind"
kubectl apply -k k8s/overlays/kind
kubectl -n wallet rollout status statefulset/postgres --timeout=180s
# The image tag is always "local", so Kubernetes can't tell the code
# changed. Restarting makes the pod pick up the image just loaded.
kubectl -n wallet rollout restart deployment/wallet-api
kubectl -n wallet rollout status deployment/wallet-api --timeout=180s

cat <<EOF

$(printf '\033[1;32m')Stack is up.$(printf '\033[0m')

  API:      kubectl -n wallet port-forward svc/wallet-api 8080:80
            then  curl http://localhost:8080/health

  Grafana:  kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80
            then open http://localhost:3000  (user: admin)
            password: kubectl -n monitoring get secret grafana-admin -o jsonpath='{.data.admin-password}' | base64 -d; echo
            Dashboard: Dashboards → "Wallet API"

  Prometheus: kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090:9090

  Check everything:  ./scripts/smoke-test.sh
  Tear down:         ./scripts/kind-down.sh
EOF
