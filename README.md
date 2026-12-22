# Ajo — Wallet & Rotating-Savings Backend

A Node.js/Express and PostgreSQL wallet backend for **Ajo** (esusu), a rotating-savings product. Users fund an NGN wallet through Paystack, send money to each other, withdraw to Nigerian bank accounts, and join savings groups in which one member collects the pot each round. Every balance change goes through an append-only ledger inside a PostgreSQL ACID transaction with row-level locks, and money-moving requests require an idempotency key. Background reconciliation recovers webhooks that Paystack never delivered, so a lost callback cannot leave money in limbo.

---

## Tech Stack & Infrastructure

| Layer | Technology |
|---|---|
| **Language / Runtime** | JavaScript (CommonJS) on Node.js (`node --watch` used for dev) |
| **Web framework** | Express 4 |
| **Database** | PostgreSQL 16 via `pg` (connection pool), `pgcrypto` for `gen_random_uuid()` |
| **Payments** | Paystack REST API through `axios`: Transactions, Transfers, Transfer Recipients, Bank Resolve, Bank List |
| **Auth / Crypto** | `jsonwebtoken` (HS256 JWT), `bcryptjs` (cost 12), Node `crypto` (HMAC-SHA512, secure random invite codes) |
| **Config** | `dotenv` |
| **CORS** | `cors` with an explicit origin allowlist |
| **Background jobs** | In-process interval schedulers (`src/services/scheduler.js`) — no external queue |
| **Caching** | In-memory, 24h TTL cache for the Paystack bank list — no Redis |
| **Containers** | Multi-stage `Dockerfile` (Node 24 Alpine, non-root, `tini`, healthcheck); Docker Compose for local dev (API + PostgreSQL) |
| **Orchestration** | Kubernetes with Kustomize (`k8s/base` + `overlays/aks`, `overlays/kind`); PostgreSQL as a StatefulSet; daily `pg_dump` CronJob |
| **Cloud / IaC** | Azure via Terraform (`infra/`): AKS, ACR, Log Analytics, remote state in Azure Storage |
| **CI/CD** | GitHub Actions: lint/test, Trivy image scan, kind smoke test, Terraform plan/apply, deploy with auto-rollback, all with Azure OIDC login (no stored cloud credentials) |
| **Observability** | `prom-client` metrics on a private port, kube-prometheus-stack (Prometheus + Grafana), a provisioned RED dashboard, Container Insights |
| **Hosting signals in code** | Render (`RENDER` env var triggers production checks); frontend on Netlify (CORS allowlist) |

> No Redis or message broker exists in this repository. See [DevOps & Infrastructure](#devops--infrastructure) for the deployment platform.

---

## System Architecture & Design Decisions

### Layout

```
.
├── server.js                 # Boot: migrate, listen (API + metrics ports), graceful shutdown
├── Dockerfile                # Production image
├── docker-compose.yml        # Local API + PostgreSQL 16
├── infra/                    # Terraform: Azure resource group, ACR, AKS, Log Analytics
├── k8s/                      # Kubernetes manifests (Kustomize base + overlays) and Helm values
├── scripts/                  # kind-up.sh / kind-down.sh / smoke-test.sh
├── docs/runbook.md           # Incident procedures
├── .github/workflows/        # ci, terraform, deploy, destroy
├── test/                     # node:test unit + HTTP tests
└── src/
    ├── app.js                # Express app factory: CORS, metrics, probes, routers, error handler
    ├── metrics.js            # prom-client registry + request-duration histogram
    ├── config.js             # Env normalization + production boot guards
    ├── db/
    │   ├── pool.js           # pg Pool + withTransaction() (BEGIN/COMMIT/ROLLBACK)
    │   ├── schema.sql        # Idempotent DDL, re-applied on every boot
    │   └── migrate.js        # Runs schema.sql under an advisory lock (CLI or at startup)
    ├── middleware/
    │   ├── requireAuth.js    # Bearer JWT verification
    │   └── asyncRoute.js     # Forwards async rejections to the Express error handler
    ├── routes/               # Thin HTTP layer: validation, status codes, response shaping
    │   ├── auth.js  wallets.js  transfers.js  withdrawals.js
    │   ├── contributions.js  webhooks.js  fundCallback.js
    └── services/             # Domain logic, no HTTP awareness
        ├── ledger.js         # credit/debit/transfer/fee primitives
        ├── idempotency.js    # Transaction reservation by idempotency key
        ├── funding.js        # Paystack charge crediting + reconciliation
        ├── withdrawals.js    # Bank payouts: hold → transfer → settle/refund
        ├── ajo.js            # Savings-group lifecycle and round engine
        ├── fees.js           # Tiered fee schedules + platform fee wallet
        ├── paystack.js       # Paystack API client + webhook signature check
        ├── auth.js           # Hashing and JWT helpers
        └── scheduler.js      # Overlap-guarded background sweeps
```

This is a **layered monolith**. Routes handle HTTP concerns, and services hold domain rules and SQL. Services raise typed errors (`WalletError`, `AjoError`, `WithdrawalError`) that carry a machine-readable `code` and an HTTP `status`, and the routers map them to responses.

### Key design decisions

**1. Ledger-backed balances with ACID transactions.**
Every balance mutation writes a `ledger_entries` row (`direction`, `amount`, `balance_after`, `transaction_id`, optional `memo`) in the same database transaction that updates `wallets.balance`. `withTransaction()` wraps multi-step operations in `BEGIN … COMMIT`, with `ROLLBACK` on any error. Internal movements (transfers, Ajo contributions, payouts, fees) always post both a debit leg and a credit leg under one `transaction_id`.

**2. Pessimistic locking and deadlock avoidance.**
`creditWallet` and `debitWallet` read the balance with `SELECT … FOR UPDATE`. `transferBetweenWallets` locks both wallets in **sorted ID order** before moving money, so two opposing concurrent transfers cannot deadlock. The platform fee wallet is always locked *after* user wallets for the same reason.

**3. Database-enforced invariants.**
- `CHECK (balance >= 0)` on wallets, and `CHECK (amount > 0)` on ledger entries and contributions.
- `NUMERIC(18,2)` for every monetary column. Paystack amounts are converted to and from kobo explicitly.
- Wallet `kind` (`user` | `escrow` | `fees`) is constrained so that only user wallets have an owner. Partial unique indexes enforce one personal wallet per user and exactly one platform fee wallet.
- Uniqueness on `(contribution_id, user_id)`, `(contribution_id, payout_slot)`, `(contribution_id, round_number)`, and `(round_id, member_id)`.

**4. Idempotency.**
`POST /transfers`, `POST /wallets/me/fund`, and `POST /wallets/me/withdraw` require an `Idempotency-Key` header. `reserveTransaction()` returns the original transaction for a repeated key instead of re-executing, and `transactions.idempotency_key` is `UNIQUE` as a backstop. Internal jobs derive deterministic keys (`ajo:contribution:<id>`, `ajo:payout:<roundId>`), so a re-run sweep never double-charges or double-pays.

**5. Exactly-once settlement of external events.**
`creditFunding()` and `settleWithdrawal()` lock the transaction row and check its current status before acting. The same Paystack outcome can arrive through a webhook, a webhook retry, the browser callback, or the reconciliation sweep, and it is applied only once. A withdrawal reported as successful after it was already refunded is logged as an `ALERT` and is not reprocessed.

**6. Hold-then-send withdrawals.**
The amount and fee are debited (held) in the same transaction that reserves the idempotency key, *before* Paystack is called. Responses are then handled by type:
- **Paystack 4xx** → the transfer definitely does not exist, so the hold is refunded immediately.
- **Timeout / 5xx / network error** → the outcome is unknown, so the money stays held and the reconciliation sweep resolves it later. If Paystack has no record after a 10-minute grace period, the hold is refunded.

**7. Webhook-loss recovery (reconciliation).**
`scheduler.js` runs three independent sweeps. Each has its own overlap guard, so a slow Paystack response cannot stall Ajo collections:
| Sweep | Interval | Purpose |
|---|---|---|
| `ajo` | `AJO_TICK_MS` (default 60s) | Activate due groups, collect contributions, pay out rounds |
| `funding` | 60s | Verify pending charges older than 1 min with Paystack; fail abandoned ones after 24h |
| `withdrawal` | 60s | Verify pending transfers older than 2 min; refund failed or never-sent ones |

The fund callback page also reconciles inline, so a user returning from checkout sees the real status even when the webhook is late.

**8. Ajo round engine.**
Each group gets its own **escrow wallet**. When the start date arrives with at least 2 members, the group activates and payout slots are locked (creator-defined order, then join order). One round is generated per member with `due_date = start_date + (slot − 1) × frequency`, and per-member dues are pre-created. A round is paid out only when every due is collected. Insufficient balance records `attempts`, `last_error`, and `missed_rounds`, and collection retries on the next tick. `FOR UPDATE SKIP LOCKED` lets concurrent sweepers (or a manual `/run`) skip a group that is already being processed instead of blocking on it.

**9. Tiered fees on top of the amount.**
Transfer and withdrawal fees (₦10 / ₦25 / ₦50 at ₦5k and ₦50k thresholds) follow Paystack's NGN transfer pricing. They are charged on top of the amount, so the recipient always receives the full amount. Fees post to the platform fee wallet as `memo = 'fee'` ledger lines and are reversed with `memo = 'fee refund'`.

**10. Self-migrating, fail-fast boot.**
`schema.sql` is written to be safely re-runnable (`IF NOT EXISTS`, drop/re-add constraints) and is applied on every startup, so new code never runs against an old schema. The process refuses to start if `JWT_SECRET` is missing, if the migration fails, or, in production, if `APP_BASE_URL` / `FRONTEND_BASE_URL` is unset or points at localhost.

**Indexing:** `ledger_entries(wallet_id)`, `ledger_entries(transaction_id)`, `contributions(creator_id)`, `contributions(status)`, `contribution_members(contribution_id)`, `contribution_members(user_id)`, `contribution_rounds(contribution_id)`, and `round_contributions(round_id)` cover the statement, membership, and sweep query paths.

---

## Security & Authentication

| Control | Implementation |
|---|---|
| **Authentication** | Stateless JWT (`jsonwebtoken`), 7-day expiry, sent as `Authorization: Bearer <token>`, verified by `requireAuth` middleware |
| **Password storage** | `bcryptjs` with cost factor 12. Login returns the same error for an unknown email and a wrong password |
| **Step-up auth for withdrawals** | `POST /wallets/me/withdraw` re-verifies the user's password, so a stolen token alone cannot move money off the platform |
| **Authorization** | Resource-level ownership checks: users act only on their own wallet. Group detail requires membership. Only the creator can reorder payouts or cancel. The creator cannot leave |
| **Webhook integrity** | Paystack `x-paystack-signature` HMAC-SHA512 is verified against the **raw** request body (mounted with `express.raw` before the JSON parser) |
| **Input validation** | Email regex, password length ≥ 8, amounts limited to 2 decimal places and > 0, minimum withdrawal of ₦100, 10-digit NUBAN check, member limit 2–50, start date not in the past, frequency enum |
| **SQL injection** | All queries are parameterized (`$1, $2 …`) |
| **XSS** | The server-rendered fund callback page HTML-escapes the payment reference and the frontend URL |
| **Invite codes** | 80-bit `crypto.randomBytes` encoded as base64url |
| **CORS** | Explicit origin allowlist, extendable through `CORS_ORIGINS` |
| **Secret management** | All secrets come from environment variables. `.env` is git-ignored and `.env.example` ships with blank secrets |
| **Error hygiene** | A global handler returns a generic `500` without stack traces. Missed-payment reasons are hidden from other group members |

> Not present in this codebase: rate limiting, RBAC/admin roles, refresh-token rotation, or security headers middleware.

---

## Key API Endpoints

### Auth
| Method | Endpoint | Description | Auth |
|---|---|---|---|
| POST | `/auth/register` | Create a user and a personal wallet atomically; returns a JWT | No |
| POST | `/auth/login` | Exchange email and password for a JWT | No |

### Wallets & Transfers
| Method | Endpoint | Description | Auth |
|---|---|---|---|
| GET | `/wallets/me` | Current wallet and balance | Yes |
| GET | `/wallets/me/ledger` | Ledger entries, newest first | Yes |
| POST | `/wallets/me/fund` | Start a Paystack checkout (`Idempotency-Key` required); returns `authorization_url` | Yes |
| GET | `/wallets/fund/callback` | Paystack redirect target; reconciles and renders the payment status page | No |
| GET | `/users/lookup?email=` | Resolve a recipient's name before transferring | Yes |
| GET | `/fees?type=&amount=` | Fee quote for a `transfer` or `withdrawal` | Yes |
| POST | `/transfers` | Wallet-to-wallet transfer by recipient email (`Idempotency-Key` required) | Yes |

### Bank Withdrawals
| Method | Endpoint | Description | Auth |
|---|---|---|---|
| GET | `/banks` | Active Nigerian banks (cached for 24h) | Yes |
| GET | `/banks/resolve?accountNumber=&bankCode=` | Resolve the account holder name | Yes |
| POST | `/wallets/me/withdraw` | Withdraw to a bank (`Idempotency-Key` and password required) | Yes |
| GET | `/wallets/me/withdrawals` | Last 50 withdrawals with status | Yes |

### Ajo (Savings Groups)
| Method | Endpoint | Description | Auth |
|---|---|---|---|
| POST | `/contributions` | Create a group with an escrow wallet and invite code | Yes |
| GET | `/contributions` | Groups the user belongs to, with member count, rounds paid, and pot balance | Yes |
| GET | `/contributions/:id` | Group detail: members, rounds, and per-round payment status (members only) | Yes |
| PUT | `/contributions/:id/payout-order` | Set payout slots (creator, before start) | Yes |
| POST | `/contributions/:id/cancel` | Cancel an unstarted group (creator) | Yes |
| POST | `/contributions/:id/leave` | Leave an unstarted group (non-creator) | Yes |
| POST | `/contributions/:id/run` | Trigger processing immediately instead of waiting for the sweep (members only) | Yes |
| GET | `/invites/:code` | Public invite preview | No |
| POST | `/invites/:code/join` | Join a group by invite code | Yes |

### Webhooks
| Method | Endpoint | Description | Auth |
|---|---|---|---|
| POST | `/webhooks/paystack` | Handles `charge.success`, `transfer.success`, `transfer.failed`, and `transfer.reversed` | HMAC signature |

---

## Local Setup & Containerization

### Prerequisites
- Node.js 22+ (CI and the image use Node 24)
- Docker and Docker Compose (or your own PostgreSQL 16 instance)
- A Paystack account (test keys are sufficient)

### Quickest: everything in Docker
```bash
docker compose up --build
```
This builds the production image and starts it with PostgreSQL. The API is at `http://localhost:4000` and metrics are at `http://localhost:9464/metrics`. Your `.env` is picked up if it exists, but `DATABASE_URL` is overridden to point at the Compose database.

Or run only the database in Docker and the API with Node (steps 1–4).

### 1. Start PostgreSQL
```bash
docker compose up -d postgres
```
This starts `postgres:16` on `localhost:5432` with database `ourwallet`, a healthcheck, and the persistent volume `outwallet_postgres_data`. The credentials in `docker-compose.yml` are for local development only.

### 2. Install dependencies
```bash
npm install
```

### 3. Configure the environment
```bash
cp .env.example .env
```

| Variable | Required | Description |
|---|---|---|
| `PORT` | No | HTTP port (default `4000`) |
| `DATABASE_URL` | Yes | PostgreSQL connection string; the example matches `docker-compose.yml` |
| `JWT_SECRET` | Yes | JWT signing key; the server will not boot without it. Generate one with `node -e "console.log(require('crypto').randomBytes(64).toString('hex'))"` |
| `PAYSTACK_SECRET_KEY` | Yes | Paystack secret key (`sk_test_…` for development); also used to verify webhooks |
| `PAYSTACK_BASE_URL` | No | Defaults to `https://api.paystack.co` |
| `APP_BASE_URL` | Prod | This backend's public origin; used to build the Paystack callback URL |
| `FRONTEND_BASE_URL` | Prod | The frontend origin; invite links point to `/join/:code` there |
| `CORS_ORIGINS` | No | Comma-separated extra allowed origins |
| `NODE_ENV` | Prod | Set to `production` to enable the boot-time URL guards (also enabled automatically on Render) |
| `AJO_TICK_MS` | No | Ajo sweep interval in ms (default `60000`); lower it for demos |

### 4. Migrate and run
```bash
npm run migrate   # optional, since the server also migrates on boot
npm run dev       # watch mode
# or
npm start
```

The API listens on `http://localhost:4000`. On boot it logs the invite link base and the Paystack callback URL it will use.

| Endpoint | Port | Purpose |
|---|---|---|
| `GET /health` | 4000 | Liveness: the process is up. Never touches the DB |
| `GET /ready` | 4000 | Readiness: runs `SELECT 1`; `503` if the DB is unreachable |
| `GET /metrics` | 9464 (`METRICS_PORT`) | Prometheus metrics. A separate port so it's never exposed publicly |

### Lint and test
```bash
npm run lint
DATABASE_URL=postgresql://ourwallet_user:ourwallet_password@localhost:5432/ourwallet npm test
```

### 5. Receive Paystack webhooks locally
Set the webhook URL in the Paystack dashboard to `https://<public-tunnel>/webhooks/paystack`. Webhooks are not strictly required in development, because the reconciliation sweeps and the fund callback page verify pending payments directly with Paystack.

> **Withdrawals:** Disable *Transfer OTP* in the Paystack dashboard. Otherwise transfers wait for an OTP that this API does not submit.

### Example
```bash
TOKEN=$(curl -s localhost:4000/auth/register \
  -H 'Content-Type: application/json' \
  -d '{"name":"Ada","email":"ada@example.com","password":"supersecret"}' | jq -r .token)

curl -s localhost:4000/wallets/me/fund \
  -H "Authorization: Bearer $TOKEN" \
  -H "Idempotency-Key: $(uuidgen)" \
  -H 'Content-Type: application/json' \
  -d '{"amount":5000,"email":"ada@example.com"}'
```

---

## DevOps & Infrastructure

The same container image runs in three places: Docker Compose on your laptop, a local Kubernetes cluster ([kind](https://kind.sigs.k8s.io/)) on your laptop or in CI, and Azure Kubernetes Service (AKS). Terraform builds the Azure side, and GitHub Actions tests, scans, deploys and tears it down.

### Architecture

```mermaid
flowchart LR
    dev([Developer]) -- "git push / PR" --> gh

    subgraph gh["GitHub Actions"]
        ci["ci.yml<br/>lint · test · Trivy scan<br/>kind smoke test"]
        tf["terraform.yml<br/>fmt · validate · tflint<br/>plan · apply"]
        dp["deploy.yml<br/>build · push · apply<br/>rollout / rollback"]
        ds["destroy.yml"]
    end

    gh -. "OIDC token<br/>(no stored secrets)" .-> entra["Microsoft Entra ID"]
    tf -- "state" --> state[("Azure Storage<br/>tfstate blob")]
    tf -- "creates" --> azure
    dp -- "docker push :sha" --> acr

    subgraph azure["Azure: rg-wallet-dev"]
        acr["Container Registry<br/>(Basic)"]
        law["Log Analytics<br/>(capped 0.15 GB/day)"]
        subgraph aks["AKS: 1 × Standard_B2s"]
            subgraph ns_wallet["namespace: wallet"]
                lb["Service<br/>LoadBalancer :80"] --> api["wallet-api<br/>Deployment"]
                api -- "5432" --> pg[("postgres<br/>StatefulSet + 4Gi disk")]
                cron["postgres-backup<br/>CronJob 02:00 UTC"] -- "pg_dump" --> pg
                cron --> bk[("backups<br/>4Gi disk")]
            end
            subgraph ns_mon["namespace: monitoring"]
                prom["Prometheus"] -- "scrape :9464/metrics" --> api
                graf["Grafana<br/>Wallet API dashboard"] --> prom
            end
        end
        acr -- "AcrPull" --> aks
        aks -- "Container Insights" --> law
    end

    users([Users / Netlify frontend]) -- "http://wallet-dev-api-xxxxx.uksouth.cloudapp.azure.com" --> lb
    paystack([Paystack]) -- "webhooks" --> lb
```

### Repository map

| Path | What it is |
|---|---|
| `Dockerfile`, `.dockerignore` | Two-stage production image: 188 MB, runs as uid 1000, `tini` as PID 1 |
| `docker-compose.yml` | Local API + Postgres |
| `infra/` | Terraform: `main.tf` (RG, ACR, Log Analytics), `aks.tf` (cluster + role assignments), `envs/dev.*` (per-environment values) |
| `k8s/base/` | Manifests shared by every cluster: namespace, API Deployment/Services/ServiceMonitor, Postgres StatefulSet, backup PVC + CronJob, dashboard |
| `k8s/overlays/kind/` | Local cluster: sets the app's base URL |
| `k8s/overlays/aks/` | Azure: makes the API Service a public LoadBalancer with a DNS name |
| `k8s/monitoring/` | Helm values that shrink kube-prometheus-stack to fit one small node |
| `k8s/tools/backup-shell.yaml` | Throwaway pod for browsing, copying and restoring backups |
| `scripts/` | `kind-up.sh`, `kind-down.sh`, `smoke-test.sh` |
| `.github/workflows/` | `ci.yml`, `terraform.yml`, `deploy.yml`, `destroy.yml` |
| `docs/runbook.md` | Failed deploy, rollback, crashloop, restoring from backup |

### Run it locally on Kubernetes (kind)

No cloud account needed. The whole cluster runs as a single Docker container.

**Install the tools once** (Linux; on macOS use `brew install kind kubectl helm`):

```bash
# kind
curl -Lo ./kind https://kind.sigs.k8s.io/dl/v0.33.0/kind-linux-amd64 && chmod +x kind && sudo mv kind /usr/local/bin/
# kubectl
sudo snap install kubectl --classic
# helm
curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-4 | bash
```

**Bring it up, check it, tear it down:**

```bash
./scripts/kind-up.sh        # ~5 min the first time (image downloads), ~1 min after
./scripts/smoke-test.sh     # end-to-end checks, see below
./scripts/kind-down.sh      # deletes the cluster and its data
```

`kind-up.sh` does five things, and each step is safe to re-run:

1. Creates a kind cluster named `wallet`.
2. Builds the image and loads it into the cluster (kind's stand-in for a registry).
3. Installs kube-prometheus-stack with Helm (`SKIP_MONITORING=1` skips it and saves about 1.5 GB of RAM).
4. Creates the Kubernetes Secrets with random values. On AKS these come from GitHub secrets.
5. Applies `k8s/overlays/kind` and waits for Postgres and the API to be ready.

It then prints the `port-forward` commands for the API, Grafana and Prometheus. `smoke-test.sh` checks that:

- the pods are Ready
- `/health` and `/ready` respond
- you can register, log in and make an authenticated request
- a manual run of the backup job produces a valid dump
- Prometheus is scraping the API

### Pipelines

| Workflow | Runs on | What it does | Needs Azure? |
|---|---|---|---|
| **`ci.yml`** | PRs and pushes to `master` | **test:** ESLint, then `node --test` against a Postgres service container. **image:** builds the image, then Trivy fails the build on fixable HIGH/CRITICAL CVEs and uploads a SARIF report. **kind-smoke:** runs `kind-up.sh` + `smoke-test.sh` on the runner | No |
| **`terraform.yml`** | PRs/pushes touching `infra/`, or manual | **static** (always): `fmt -check`, `init -backend=false`, `validate`, `tflint`. **plan** (manual, or on PRs once `AZURE_ENABLED=true`): plan posted as a PR comment and the run summary. **apply** (manual `action=apply`, or on push once enabled): gated by the `production` environment | static: no. plan/apply: yes |
| **`deploy.yml`** | Manual (for now) | Reads names from `terraform output` → builds and pushes `acr/wallet-api:<git-sha>` → GitHub secrets become K8s Secrets → `helm upgrade --install` monitoring → `kubectl apply` the AKS overlay → waits for rollout. **If the new pod never becomes Ready, it runs `kubectl rollout undo` and fails** → checks the public URL | Yes |
| **`destroy.yml`** | Manual; you must type `destroy` | `terraform destroy` of the whole dev environment | Yes |

Conventions used in every workflow:
- **Pinned actions.** Every `uses:` is a full commit SHA, with the version in a comment. A tag like `v4` can be moved to point at different code, but a SHA can't.
- **Least privilege.** The default token is read-only. Jobs ask for `id-token: write` (OIDC) or `pull-requests: write` only where needed.
- **OIDC, no cloud secrets.** GitHub issues a short-lived token for that one run. Azure trusts it through a federated credential, and no client secret exists to leak.
- **No secrets in git.** Kubernetes Secrets are created at deploy time from GitHub secrets.
- **Concurrency guards.** Terraform runs never overlap or get cancelled mid-apply, and deploys queue instead of racing.

### Going to Azure (one-time setup)

Everything below is done once, from your laptop, with the [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli). Replace `<...>` placeholders.

**1. Log in and pick the subscription**
```bash
az login
SUB=$(az account show --query id -o tsv); TENANT=$(az account show --query tenantId -o tsv)
```

**2. Create the Terraform state storage** (Terraform can't create the place it stores its own state)
```bash
az group create -n rg-tfstate -l uksouth
az storage account create -n <sttfstateunique> -g rg-tfstate -l uksouth \
  --sku Standard_LRS --min-tls-version TLS1_2 --allow-blob-public-access false
STATE_ID=$(az storage account show -n <sttfstateunique> -g rg-tfstate --query id -o tsv)
az role assignment create --assignee "$(az ad signed-in-user show --query id -o tsv)" \
  --role "Storage Blob Data Contributor" --scope "$STATE_ID"
az storage container create -n tfstate --account-name <sttfstateunique> --auth-mode login
```
Then put those names into `infra/envs/dev.backend.hcl` and commit the change. They're names, not secrets.

**3. Create the identity GitHub Actions logs in as**
```bash
APP_ID=$(az ad app create --display-name github-wallet-system --query appId -o tsv)
az ad sp create --id "$APP_ID"

# Trust GitHub's OIDC tokens for: the master branch, pull requests, and the
# "production" environment (deploy/apply/destroy jobs run in it).
REPO=<github-user>/<repo>
for pair in "master:ref:refs/heads/master" "pr:pull_request" "production:environment:production"; do
  az ad app federated-credential create --id "$APP_ID" --parameters "{
    \"name\": \"github-${pair%%:*}\",
    \"issuer\": \"https://token.actions.githubusercontent.com\",
    \"subject\": \"repo:${REPO}:${pair#*:}\",
    \"audiences\": [\"api://AzureADTokenExchange\"]}"
done
```

**4. Give it permissions**
```bash
# Create and manage resources
az role assignment create --assignee "$APP_ID" --role Contributor --scope "/subscriptions/$SUB"

# Read/write Terraform state
az role assignment create --assignee "$APP_ID" --role "Storage Blob Data Contributor" --scope "$STATE_ID"

# Create role assignments, but ONLY these two roles: AcrPull (nodes pull
# images) and AKS RBAC Cluster Admin (pipeline deploys). The condition stops
# it from granting itself anything else, such as Owner.
az role assignment create --assignee "$APP_ID" --role "Role Based Access Control Administrator" \
  --scope "/subscriptions/$SUB" --condition-version 2.0 --condition "
((!(ActionMatches{'Microsoft.Authorization/roleAssignments/write'})) OR
 (@Request[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals
  {7f951dda-4ed3-4680-a7ca-43fe172d538d, b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b}))
AND
((!(ActionMatches{'Microsoft.Authorization/roleAssignments/delete'})) OR
 (@Resource[Microsoft.Authorization/roleAssignments:RoleDefinitionId] ForAnyOfAnyValues:GuidEquals
  {7f951dda-4ed3-4680-a7ca-43fe172d538d, b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b}))"
```

**5. GitHub settings** (with the [GitHub CLI](https://cli.github.com/), or in Settings → Secrets and variables → Actions)
```bash
gh secret set AZURE_CLIENT_ID       --body "$APP_ID"
gh secret set AZURE_TENANT_ID       --body "$TENANT"
gh secret set AZURE_SUBSCRIPTION_ID --body "$SUB"
gh secret set POSTGRES_PASSWORD      --body "$(openssl rand -hex 24)"   # hex = URL-safe
gh secret set JWT_SECRET             --body "$(openssl rand -hex 64)"
gh secret set GRAFANA_ADMIN_PASSWORD --body "$(openssl rand -hex 16)"
gh secret set PAYSTACK_SECRET_KEY    # paste your sk_test_... when prompted
```
Then create the **`production`** environment (Settings → Environments). Add yourself as a *Required reviewer* so every apply, deploy and destroy waits for your click.

**6. Build it**
1. Actions → **Terraform** → Run workflow → `apply`. This takes about 10 minutes, and the summary lists the outputs.
2. Actions → **Deploy** → Run workflow. The summary shows the public API URL.
3. In Paystack, set the webhook URL to `<api_url>/webhooks/paystack`.
4. Optional: set the repository variable `AZURE_ENABLED=true`. From then on, PRs touching `infra/` get a plan comment, and merges apply automatically (still behind the environment approval).
5. Optional: add your own object ID (`az ad signed-in-user show --query id -o tsv`) to `cluster_admin_object_ids` in `infra/envs/dev.tfvars` so you can run `kubectl` from your laptop.

**7. Tear it down when you're not using it:** Actions → **Destroy** → type `destroy`. Copy a backup off first if you want to keep the data ([runbook §5.4](docs/runbook.md#54-copy-a-backup-to-your-machine-do-this-before-destroy)).

### What it costs

Approximate pay-as-you-go prices for `uksouth`, while the environment is running:

| Resource | ≈ / month | Notes |
|---|---|---|
| AKS control plane | $0 | Free tier, no uptime SLA |
| 1 × Standard_B2s node | ~$35 | 2 vCPU (burstable), 4 GB RAM |
| Standard Load Balancer + 2 public IPs | ~$25 | AKS always creates one for outbound traffic; the second IP is the API's |
| Disks: 30 GB OS + 2 × 4 GB | ~$4 | Standard SSD |
| Container Registry, Basic | ~$5 | |
| Log Analytics | ~$0 | Daily cap 0.15 GB keeps it inside the 5 GB/month free allowance |
| Terraform state storage | < $0.10 | |
| **Total** | **≈ $65–70** | **≈ $2.20/day.** Run **Destroy** when you're done |

A new Azure account's $200 free credit covers this for the first 30 days. Cost guard-rails in the code:

- `node_provisioning_profile.mode = "Manual"`, so AKS can't add nodes by itself.
- The Log Analytics daily cap.
- A 30 GB OS disk instead of the 128 GB default.
- No managed database, NAT gateway or Application Gateway.
- Prometheus keeps its data on the pod's scratch disk (`emptyDir`), not a paid disk.

### Security choices, briefly

- **Image:** non-root user, read-only root filesystem, all Linux capabilities dropped, seccomp `RuntimeDefault`. The `wallet` namespace enforces the Kubernetes **restricted** Pod Security Standard, so a pod that breaks these rules is rejected.
- **Network exposure:** only port 80 of the API is public. Postgres, metrics, Grafana and Prometheus are cluster-internal; you reach them with `kubectl port-forward`.
- **Cluster access:** AKS has local accounts disabled. Who can use `kubectl` is controlled by Azure role assignments, and no admin certificate exists.
- **Registry:** ACR's admin user is off. The nodes pull with their managed identity (`AcrPull`) and CI pushes with its OIDC identity.

### Known limitations and next steps

- **HTTP only.** Add ingress-nginx and cert-manager for Let's Encrypt TLS (no extra Azure cost, but more pods on the node).
- **Backups live in the cluster.** Ship the dumps to Azure Blob Storage using workload identity, so they survive `destroy`.
- **Single replica.** The ajo and Paystack sweeps run inside the web process. Move them to a CronJob or a separate Deployment before adding API replicas.
- **One node.** No high availability. Fine for dev; production would use 3 nodes across availability zones and Azure Database for PostgreSQL.
- **No alerting.** Alertmanager is disabled. Enable it with a Slack/email receiver and alert on the dashboard's error-rate and p95 thresholds.
