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
| **Local infrastructure** | Docker Compose (PostgreSQL 16 with healthcheck and a named volume) |
| **Hosting signals in code** | Render (`RENDER` env var triggers production checks); frontend on Netlify (CORS allowlist) |

> No Dockerfile, CI/CD pipeline, Redis, or message broker exists in this repository.

---

## System Architecture & Design Decisions

### Layout

```
.
├── server.js                 # Composition root: CORS, body parsers, routers, error handler, boot
├── docker-compose.yml        # Local PostgreSQL 16
└── src/
    ├── config.js             # Env normalization + production boot guards
    ├── db/
    │   ├── pool.js           # pg Pool + withTransaction() (BEGIN/COMMIT/ROLLBACK)
    │   ├── schema.sql        # Idempotent DDL, re-applied on every boot
    │   └── migrate.js        # Runs schema.sql (CLI or at startup)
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
- Node.js with `--watch` support (v18.11+)
- Docker and Docker Compose (or your own PostgreSQL 16 instance)
- A Paystack account (test keys are sufficient)

### 1. Start PostgreSQL
```bash
docker compose up -d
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
