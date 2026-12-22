# Runbook

What to do when something goes wrong. Each section starts with **how you'd
notice**, then gives the commands to run in order. Every command works the
same on the local kind cluster and on AKS; only how kubectl connects differs:

```bash
# kind (local)
kubectl config use-context kind-wallet

# AKS
az aks get-credentials -g rg-wallet-dev -n aks-wallet-dev --overwrite-existing
kubelogin convert-kubeconfig -l azurecli
```

All app resources live in the `wallet` namespace, and monitoring lives in
`monitoring`. To avoid typing `-n wallet` on every command:

```bash
kubectl config set-context --current --namespace=wallet
```

---

## 0. First look (start here for any incident)

```bash
kubectl -n wallet get pods -o wide        # STATUS and RESTARTS columns
kubectl -n wallet get events --sort-by=.lastTimestamp | tail -20
kubectl top nodes                          # is the single node out of CPU/memory?
```

| `STATUS` you see | What it means | Go to |
|---|---|---|
| `Running`, `READY 1/1` | Healthy | — |
| `Running`, `READY 0/1` | Up, but failing its readiness probe (usually the DB) | [Readiness failing](#4-pod-running-but-not-ready) |
| `CrashLoopBackOff` | Starts, crashes, and Kubernetes keeps retrying with growing delays | [Crashloop](#3-pod-in-crashloopbackoff) |
| `ImagePullBackOff` / `ErrImagePull` | Can't download the image | [Failed deploy](#1-failed-deploy) |
| `Pending` | No node has room for it | [Failed deploy](#1-failed-deploy) |
| `OOMKilled` (in `describe`) | Used more memory than its limit | [Crashloop](#3-pod-in-crashloopbackoff) |

Dashboards: `kubectl -n monitoring port-forward svc/monitoring-grafana 3000:80`,
then open http://localhost:3000 → **Wallet API**.

---

## 1. Failed deploy

**How you'd notice:** the *Deploy* workflow fails at **"Wait for rollout
(auto-rollback on failure)"**.

**What already happened automatically:** the new pod didn't become Ready
within 5 minutes, so the pipeline ran `kubectl rollout undo`, and the
previous version is serving again. While the new pod was failing, the old one
stayed up (`maxUnavailable: 0`), so users saw no downtime. You're diagnosing
calmly, not firefighting.

1. **Read the workflow log.** The failing step prints pod status, the
   deployment's events and the new pod's last 100 log lines. The cause is
   usually there.
2. **Match the symptom:**

   | Symptom in the log | Likely cause | Fix |
   |---|---|---|
   | `ImagePullBackOff`, `401 Unauthorized` | AKS can't pull from ACR | Check the `AcrPull` role assignment exists: `terraform plan` should show no changes. Re-run *Terraform → apply*. |
   | `ImagePullBackOff`, `manifest unknown` | The tag was never pushed | Look at the "Build & push" step. |
   | `0/1 nodes are available: Insufficient memory` | The single node is full | During a rollout, 2 API pods run briefly. Check `kubectl describe node` → *Allocated resources*. Lower requests, or skip monitoring for a while. |
   | Pod logs show a crash | A code or config bug | See [Crashloop](#3-pod-in-crashloopbackoff). |
   | `Readiness probe failed: HTTP 503` | The DB is unreachable from the new pod | See [Readiness](#4-pod-running-but-not-ready). |

3. **Fix forward:** push a fix (or `git revert` the bad commit) and run
   *Deploy* again.

**If the auto-rollback itself failed** (the log says "No previous revision",
which happens on a first deploy), there's nothing to go back to. Fix forward.

---

## 2. Rollback (manual)

Use this when a deploy *succeeded* (probes pass) but the new version is
wrong, for example returning bad data or a spike of 5xx on the dashboard.

```bash
# What versions exist? Each revision is one pod template (= one image/config).
kubectl -n wallet rollout history deployment/wallet-api

# See which image a revision ran
kubectl -n wallet rollout history deployment/wallet-api --revision=3 | grep -i image

# Go back one revision...
kubectl -n wallet rollout undo deployment/wallet-api
# ...or to a specific one
kubectl -n wallet rollout undo deployment/wallet-api --to-revision=3

# Watch it finish
kubectl -n wallet rollout status deployment/wallet-api
```

The image tag is the git commit SHA, so `git show <sha>` tells you exactly
what code is running.

**Make it stick:** the next *Deploy* run ships `master` again, bad code
included. Run `git revert <bad-sha>`, push, and deploy.

**Database caveat:** a rollback changes the code, not the database.
`src/db/schema.sql` only ever *adds* things (`IF NOT EXISTS`), so older code
keeps working on a newer schema. Keep it that way: never drop or rename a
column in the same release that stops using it. Do it in two releases.

---

## 3. Pod in CrashLoopBackOff

**How you'd notice:** `RESTARTS` keeps climbing, and the *API pods up* panel
in Grafana drops to 0.

```bash
# Logs from the crash itself (the *previous* container, not the fresh one)
kubectl -n wallet logs deployment/wallet-api --previous

# Why the last container ended: exit code, OOMKilled, probe failures
kubectl -n wallet describe pod -l app.kubernetes.io/name=wallet-api | sed -n '/Last State/,/Ready/p;/Events/,$p'
```

Messages this app prints right before exiting:

| Log line | Cause | Fix |
|---|---|---|
| `JWT_SECRET is not set` | Secret missing or empty | AKS: set the `JWT_SECRET` GitHub secret and redeploy. kind: `./scripts/kind-down.sh && ./scripts/kind-up.sh` |
| `APP_BASE_URL must be a public URL in production` | ConfigMap has localhost or an empty value | AKS: check the "Render AKS overlay" step. kind: check `k8s/overlays/kind/kustomization.yaml` |
| `Database migration failed` + `password authentication failed` | `DATABASE_URL` password ≠ the password Postgres was initialised with | See below |
| `Database migration failed` + `ECONNREFUSED` / `ENOTFOUND postgres` | Postgres not running | `kubectl -n wallet get pods -l app.kubernetes.io/name=postgres`, then check its logs |
| `Last State: Terminated, Reason: OOMKilled` | Hit the 256Mi memory limit | Raise `limits.memory` in `k8s/base/api/deployment.yaml` and deploy |
| `Liveness probe failed` in events, no error in logs | Process hung (event loop blocked) | Logs before the restart; the *Latency* panel for what was slow |

**Password mismatch:** Postgres reads `POSTGRES_PASSWORD` only the *first*
time it starts on an empty disk. If the GitHub secret was changed later, the
DB still has the old password. Either set the secret back, or change the
password inside the DB to match the new one:

```bash
kubectl -n wallet exec -it postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "ALTER USER \"$POSTGRES_USER\" PASSWORD '"'"'<new-password>'"'"'"'
kubectl -n wallet rollout restart deployment/wallet-api
```

**Postgres itself crashlooping:** `kubectl -n wallet logs postgres-0 --previous`.
A full disk shows as `No space left on device`. Check with
`kubectl -n wallet exec postgres-0 -- df -h /var/lib/postgresql/data` and
grow the PVC (Azure disks can be expanded in place: edit the PVC's
`storage` request).

---

## 4. Pod running but not Ready

`/ready` runs `SELECT 1`. If it fails, Kubernetes stops sending traffic to the
pod but does **not** restart it, because restarting can't fix a database. So
look at the database:

```bash
kubectl -n wallet get pods -l app.kubernetes.io/name=postgres
kubectl -n wallet logs postgres-0 --tail=50
kubectl -n wallet exec postgres-0 -- pg_isready -h 127.0.0.1
```

---

## 5. Restore Postgres from a `pg_dump` backup

Backups: the `postgres-backup` CronJob runs daily at 02:00 UTC and keeps the
newest 7 dumps on the `postgres-backups` disk. Each dump is a complete,
compressed copy of the database (`pg_dump -Fc`) and is checked with
`pg_restore --list` before the job counts it as a success.

### 5.1 Check backups exist

```bash
kubectl -n wallet get cronjob postgres-backup        # LAST SCHEDULE
kubectl -n wallet get jobs -l app.kubernetes.io/name=postgres-backup

# Take one right now (e.g. before a risky change)
kubectl -n wallet create job --from=cronjob/postgres-backup manual-$(date +%s)
```

### 5.2 Open the backup shell and pick a dump

```bash
kubectl apply -f k8s/tools/backup-shell.yaml
kubectl -n wallet wait --for=condition=Ready pod/backup-shell
kubectl -n wallet exec backup-shell -- ls -lh /backups
```

### 5.3 Restore

Restoring **replaces** the current data with the backup's. Anything written
after the backup was taken is lost, so take a fresh backup first (5.1) in case
you need to go back.

```bash
# 1. Stop the API. This stops new writes and the background sweeps (ajo
#    payouts, Paystack reconciliation) from running mid-restore.
kubectl -n wallet scale deployment/wallet-api --replicas=0

# 2. Restore. --clean --if-exists drops each object before recreating it,
#    so the result exactly matches the dump. Use --single-transaction so a
#    failure leaves the DB untouched rather than half-restored.
DUMP=/backups/wallet-20260101T020000Z.dump      # ← the file you picked
kubectl -n wallet exec backup-shell -- \
  pg_restore --clean --if-exists --no-owner --single-transaction -d wallet "$DUMP"

# 3. Sanity check
kubectl -n wallet exec backup-shell -- \
  psql -c "select count(*) as users from users" -c "select count(*) as ledger_entries from ledger_entries"

# 4. Start the API again. On boot it re-applies schema.sql, which is a no-op
#    when the schema is already current.
kubectl -n wallet scale deployment/wallet-api --replicas=1
kubectl -n wallet rollout status deployment/wallet-api

# 5. Clean up
kubectl -n wallet delete pod backup-shell
```

### 5.4 Copy a backup to your machine (do this before `destroy`)

The backup disk lives inside the cluster, so **destroying the cluster
destroys the backups**. Download one first:

```bash
kubectl apply -f k8s/tools/backup-shell.yaml
kubectl -n wallet wait --for=condition=Ready pod/backup-shell
kubectl -n wallet exec backup-shell -- ls -1t /backups | head -1    # newest
kubectl -n wallet cp backup-shell:/backups/<file>.dump ./<file>.dump
kubectl -n wallet delete pod backup-shell
```

### 5.5 Restore a dump from your machine into a new cluster

After a fresh `apply` + *Deploy* (or `kind-up.sh`):

```bash
kubectl apply -f k8s/tools/backup-shell.yaml
kubectl -n wallet wait --for=condition=Ready pod/backup-shell
kubectl -n wallet cp ./<file>.dump backup-shell:/backups/<file>.dump
# then follow 5.3 with DUMP=/backups/<file>.dump
```

---

## 6. Useful one-liners

```bash
# Shell inside the API container (read-only filesystem, no root)
kubectl -n wallet exec -it deployment/wallet-api -- sh

# psql into the database
kubectl -n wallet exec -it postgres-0 -- sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB"'

# Hit the API from your laptop
kubectl -n wallet port-forward svc/wallet-api 8080:80 & curl localhost:8080/ready

# Raw metrics
kubectl -n wallet port-forward svc/wallet-api-metrics 9464 & curl -s localhost:9464/metrics | grep http_request

# Is Prometheus scraping the API? (Status → Targets in the UI)
kubectl -n monitoring port-forward svc/monitoring-kube-prometheus-prometheus 9090
```
