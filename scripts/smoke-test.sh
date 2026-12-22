#!/usr/bin/env bash
# End-to-end check of a running stack (kind or AKS, whatever kubectl points
# at). Used by the CI kind job and handy after ./scripts/kind-up.sh.
#
# Checks: pods healthy → /health and /ready → register + login + an
# authenticated call (proves the API ↔ Postgres path) → the backup job
# produces a valid dump → Prometheus is scraping the API.
#
#   SKIP_MONITORING=1   skip the Prometheus check
set -euo pipefail

NS=wallet
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done; }
trap cleanup EXIT

pass() { printf '\033[32m  ✔ %s\033[0m\n' "$*"; }
fail() { printf '\033[31m  ✘ %s\033[0m\n' "$*"; exit 1; }

# Opens a port-forward in the background and waits until it answers.
forward() { # forward <namespace> <service> <local-port> <remote-port> <probe-path>
  kubectl -n "$1" port-forward "svc/$2" "$3:$4" >/dev/null 2>&1 &
  PIDS+=("$!")
  for _ in $(seq 1 30); do
    curl -fsS -o /dev/null "http://127.0.0.1:$3$5" 2>/dev/null && return 0
    sleep 1
  done
  fail "port-forward to $1/$2 never became reachable"
}

echo "Pods"
if kubectl -n "$NS" wait --for=condition=Ready pod -l app.kubernetes.io/name=postgres --timeout=120s >/dev/null; then pass "postgres Ready"; else fail "postgres not Ready"; fi
if kubectl -n "$NS" wait --for=condition=Ready pod -l app.kubernetes.io/name=wallet-api --timeout=120s >/dev/null; then pass "wallet-api Ready"; else fail "wallet-api not Ready"; fi

echo "API"
forward "$NS" wallet-api 18080 80 /health
API=http://127.0.0.1:18080
if curl -fsS "$API/health" | grep -q '"ok"'; then pass "GET /health"; else fail "/health"; fi
if curl -fsS "$API/ready" | grep -q '"ready"'; then pass "GET /ready (database reachable)"; else fail "/ready"; fi

EMAIL="smoke-$(date +%s)-$RANDOM@example.com"
TOKEN=$(curl -fsS -X POST "$API/auth/register" -H 'Content-Type: application/json' \
  -d "{\"name\":\"Smoke Test\",\"email\":\"$EMAIL\",\"password\":\"smoke-test-password\"}" \
  | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
if [[ -n "$TOKEN" ]]; then pass "POST /auth/register"; else fail "register returned no token"; fi
if curl -fsS -X POST "$API/auth/login" -H 'Content-Type: application/json' \
  -d "{\"email\":\"$EMAIL\",\"password\":\"smoke-test-password\"}" | grep -q '"token"'; then
  pass "POST /auth/login"
else
  fail "login"
fi
if curl -fsS "$API/wallets/me" -H "Authorization: Bearer $TOKEN" | grep -q '"balance"'; then pass "GET /wallets/me with token"; else fail "authenticated wallet call"; fi

echo "Backup"
JOB="smoke-backup-$(date +%s)"
kubectl -n "$NS" create job --from=cronjob/postgres-backup "$JOB" >/dev/null
if kubectl -n "$NS" wait --for=condition=complete "job/$JOB" --timeout=180s >/dev/null; then
  if kubectl -n "$NS" logs "job/$JOB" | grep -q "Backup OK"; then pass "pg_dump backup job produced a valid dump"; else fail "backup job finished without 'Backup OK'"; fi
else
  kubectl -n "$NS" logs "job/$JOB" || true
  fail "backup job did not complete"
fi
kubectl -n "$NS" delete job "$JOB" >/dev/null

if [[ "${SKIP_MONITORING:-}" != "1" ]]; then
  echo "Monitoring"
  forward monitoring monitoring-kube-prometheus-prometheus 19090 9090 /-/ready
  # Prometheus picks up new ServiceMonitors within a minute or two.
  QUERY='sum(up{namespace="wallet",service="wallet-api-metrics"})'
  for _ in $(seq 1 24); do
    VALUE=$(curl -fsS --get "http://127.0.0.1:19090/api/v1/query" --data-urlencode "query=$QUERY" \
      | sed -n 's/.*"value":\[[^,]*,"\([0-9.]*\)"\].*/\1/p')
    [[ "$VALUE" == "1" ]] && break
    sleep 5
  done
  if [[ "${VALUE:-}" == "1" ]]; then pass "Prometheus is scraping the API"; else fail "Prometheus has no healthy wallet-api target"; fi
  if kubectl -n "$NS" get configmap wallet-api-dashboard >/dev/null; then pass "Grafana dashboard ConfigMap present"; else fail "dashboard ConfigMap missing"; fi
fi

printf '\n\033[1;32mSmoke test passed.\033[0m\n'
