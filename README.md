# 💸 Payments Backend — Go Microservices, Zero to Hero

A production-style **payments backend in Go**: six microservices that let users
sign up, open wallets, deposit money, pay each other, convert currencies, and
get notified — without ever losing or double-spending a cent.

This README explains the whole system **from zero**: what a double-entry
ledger is, why money is never a float, how a transfer survives crashes, and
every API endpoint, with diagrams along the way.

> 🧭 **New here?** Read [The Big Picture](#-the-big-picture) and
> [Concepts, Zero to Hero](#-concepts-zero-to-hero), then
> [run it locally](#️-run-it-locally) and try the
> [Alice-pays-Bob walkthrough](#-walkthrough-alice-pays-bob-with-curl).

---

## 📑 Table of Contents

- [🌍 The Big Picture](#-the-big-picture)
- [🏗️ Architecture](#️-architecture)
- [🧩 The Services](#-the-services)
- [🎓 Concepts, Zero to Hero](#-concepts-zero-to-hero)
  - [1. Money is an integer](#1-money-is-an-integer-never-a-float)
  - [2. The double-entry ledger](#2-the-double-entry-ledger)
  - [3. Holds: hold → capture / release](#3-holds-hold--capture--release)
  - [4. Idempotency keys](#4-idempotency-keys-safe-retries)
  - [5. Sagas: transfers across services](#5-sagas-transfers-across-services)
  - [6. Events: transactional outbox + NATS](#6-events-transactional-outbox--nats-jetstream)
  - [7. Auth: passwords, JWTs and refresh tokens](#7-auth-passwords-jwts-and-refresh-tokens)
  - [8. gRPC between services](#8-grpc-between-services)
  - [9. Rate limiting, fraud checks and FX](#9-rate-limiting-fraud-checks-and-fx)
  - [10. Webhooks, reconciliation and observability](#10-webhooks-reconciliation-and-observability)
- [🔁 A Transfer, Step by Step](#-a-transfer-step-by-step)
- [📡 API Reference](#-api-reference)
- [▶️ Run It Locally](#️-run-it-locally)
- [🧪 Walkthrough: Alice Pays Bob with curl](#-walkthrough-alice-pays-bob-with-curl)
- [✅ Tests](#-tests)
- [🗂️ Project Structure](#️-project-structure)
- [🎤 Interview Cheat Sheet](#-interview-cheat-sheet)
- [📜 License & Credits](#-license--credits)

---

## 🌍 The Big Picture

Imagine a Paytm-style app. Alice has ₹500 in her wallet and pays Bob ₹150.
That one tap hides a lot of hard problems:

- What if Alice double-taps **Pay**? Bob must not get ₹300.
- What if the server crashes halfway? The money must not vanish.
- What if Alice only has ₹100? The payment must fail cleanly.
- What if a fraudster fires 1,000 transfers a minute? Someone must stop them.
- Afterwards, finance must be able to prove **every rupee** is accounted for.

This project solves each problem with a classic, interview-favourite pattern:
a **double-entry ledger**, **holds**, **idempotency keys**, **sagas**, a
**transactional outbox**, and **events** on NATS JetStream.

Three rules the code never breaks:

1. 💰 Money is an `int64` count of minor units (paise/cents), **never a float**.
2. 📒 Balances are **derived from ledger entries**, and every transaction's
   entries sum to **zero** per currency.
3. 🔁 Every write that moves money is **idempotent**, and events leave through
   a **transactional outbox**.

---

## 🏗️ Architecture

Clients only ever talk to the **gateway**. Behind it, each service owns its
own PostgreSQL database (no shared tables!), and services talk over HTTP,
gRPC, and NATS JetStream events.

```mermaid
flowchart TD
    Client["📱 Client / curl / browser app"] --> GW["🚪 Gateway :8080<br/>JWT check · rate limits · CORS · timeouts"]

    GW -->|HTTP| Auth["🔐 Auth :8082<br/>register · login · tokens"]
    GW -->|gRPC| Wallet["👛 Wallet :8081 / gRPC :9081<br/>double-entry ledger · holds · FX"]
    GW -->|HTTP| Transfer["🔀 Transfer :8083<br/>transfer sagas · risk checks"]
    GW -->|HTTP| Webhook["🪝 Webhook :8085<br/>signed deliveries · replay"]

    Transfer -->|gRPC: hold / capture / release| Wallet
    Transfer -->|events via outbox| NATS["📨 NATS JetStream :4222"]
    Wallet -->|events via outbox| NATS
    NATS --> Notify["✉️ Notification :8084<br/>emails · DLQ"]
    NATS --> Webhook
    Notify --> Mailpit["📬 Mailpit :8025 (dev inbox)"]
    Webhook --> Receiver["🌐 Your server<br/>(webhook receiver)"]

    Auth --- AuthDB[("🐘 auth DB")]
    Wallet --- WalletDB[("🐘 wallet DB")]
    Transfer --- TransferDB[("🐘 transfer DB")]
    Notify --- NotifyDB[("🐘 notification DB")]
    Webhook --- WebhookDB[("🐘 webhook DB")]

    GW -.->|rate-limit buckets| Redis["⚡ Redis :6379"]
    Wallet -.->|idempotency fast path| Redis
    Transfer -.->|fraud velocity counters| Redis
```

**Why one database per service?** So each service can scale, deploy, and even
fail independently — and so nobody can "just join" across services and quietly
couple them together. The price is that multi-service operations (like a
transfer) can't use one big SQL transaction. That's what **sagas** are for
([concept 5](#5-sagas-transfers-across-services)).

---

## 🧩 The Services

| Service | Port(s) | What it does |
|---|---|---|
| 🚪 **gateway** | `8080` (internal `9080`, ops `9088`) | The only public entry point: verifies JWTs, rate-limits per IP and per user, CORS, request timeouts, routing |
| 👛 **wallet** | `8081`, gRPC `9081`, internal `9091` | The double-entry ledger, balances, deposits, holds, idempotency, FX quotes & conversions, statements |
| 🔐 **auth** | `8082` | Registration, login, argon2id password hashing, EdDSA-signed JWT access tokens, rotating refresh tokens |
| 🔀 **transfer** | `8083`, internal `9083` | Runs each transfer as a saga: risk checks → hold → capture/release, with retries and compensation |
| ✉️ **notification** | `8084` | Consumes events from NATS and sends emails; idempotent consumers, retries with backoff, dead-letter queue |
| 🪝 **webhook** | `8085` | Lets users register webhook endpoints; signs and delivers events with retries, a delivery log, and replay |

**Infrastructure** (Docker Compose): PostgreSQL 17, Redis, NATS JetStream,
Mailpit (a fake inbox for dev emails), Jaeger (traces), Prometheus (metrics)
and Grafana (dashboards).

---

## 🎓 Concepts, Zero to Hero

### 1. Money is an integer, never a float

Floats can't represent most decimal fractions exactly (`0.1 + 0.2 ≠ 0.3` in
binary floating point). In payments, that tiny error is real money appearing
or disappearing.

So every amount here is an **`int64` count of minor units**:

| You mean | API amount | Currency |
|---|---|---|
| $50.00 | `5000` | `USD` |
| $15.00 | `1500` | `USD` |
| ₹500.00 | `50000` | `INR` |
| ¥1,000 (no minor unit) | `1000` | `JPY` |

Amounts must be positive, and one transfer can move at most `100_000_000`
minor units (a million dollars). Currencies are three-letter ISO 4217 codes
like `USD`, `EUR`, `INR`, `JPY`.

> 🎤 **Interview line:** "Money is an integer of minor units plus a currency
> code — floats are banned anywhere near a balance."

---

### 2. The double-entry ledger

**The problem.** If a wallet is just a row with `balance = 500`, then a bug, a
crash, or a double-spend silently corrupts it — and you have no history to
audit or repair from.

**The idea (500 years old, from bookkeeping).** Never store a balance.
Instead, record every movement as **entries** in a ledger, and always write
**two sides**: money leaves one account (a **debit**) and arrives in another
(a **credit**). The entries of every transaction sum to **zero** — money is
never created or destroyed, only moved.

**Example: Alice deposits $50, then pays Bob $15.**

| Transaction | Account | Direction | Amount |
|---|---|---|---|
| Deposit | `external` (the outside world) | debit | −5000 |
| Deposit | Alice's wallet | credit | +5000 |
| Transfer | Alice's wallet | debit | −1500 |
| Transfer | Bob's wallet | credit | +1500 |

Each transaction sums to zero: `−5000 + 5000 = 0` and `−1500 + 1500 = 0`. ✅

**Balance is derived, never stored:**

```text
balance(account) = total credits − total debits
Alice: 5000 − 1500 = 3500   ($35.00)
Bob:   1500 − 0    = 1500   ($15.00)
```

Why this is beautiful:

- 🕵️ **Auditable** — every cent has a paper trail; you can replay history.
- 🧮 **Self-checking** — if all entries don't sum to zero, something is wrong,
  and the nightly **reconciliation** job will catch it.
- 🔒 **Concurrency-safe** — transfers lock wallet rows in a consistent order
  (lock ordering) with retries, so two simultaneous payments can't overdraw
  or deadlock.

> 🎤 **Interview line:** "Balances are derived from an append-only
> double-entry ledger; every transaction's entries sum to zero per currency,
> so the books always balance and are fully auditable."

---

### 3. Holds: hold → capture / release

**The problem.** A transfer spans services and takes time (risk checks, maybe
a human review). During that time, Alice's money must be *reserved* — she
shouldn't spend it elsewhere — but not yet *given* to Bob, in case the
transfer is rejected.

**The idea.** Move the money into a special **holds** account first:

```mermaid
sequenceDiagram
    participant A as Alice's wallet
    participant H as Holds account
    participant B as Bob's wallet

    Note over A,B: Alice has $50, pays Bob $15
    A->>H: HOLD $15 (debit Alice, credit Holds)
    Note over A,H: Alice: $35 available · Holds: $15 · Bob: $0
    alt Transfer approved ✅
        H->>B: CAPTURE $15 (debit Holds, credit Bob)
        Note over A,B: Alice: $35 · Holds: $0 · Bob: $15
    else Transfer rejected / failed ❌
        H->>A: RELEASE $15 (debit Holds, credit Alice)
        Note over A,B: Alice: $50 · Holds: $0 · Bob: $0
    end
```

Every step is still a balanced pair of ledger entries, so the books balance
at *every* moment — even mid-transfer. This is exactly how card payments work
(authorize → capture), and how the transfer saga below stays safe.

> 🎤 **Interview line:** "We hold funds first, then capture on success or
> release on failure — like a card authorization — so money is reserved but
> never lost in between."

---

### 4. Idempotency keys: safe retries

**The problem.** Alice taps Pay, the network times out, and her app retries.
Did the first request land? If we just process the retry, Bob gets paid twice.

**The idea.** The client sends a unique **`Idempotency-Key`** header (a UUID
is perfect) with every money-moving request:

- First request with key `K` → process it, store the result against `K`.
- Retry with the same key `K` and the same body → return the **stored
  result**, don't move money again. (The response even carries an
  `Idempotency-Replayed: true` header.)
- Same key `K` but a *different* body → reject it: the key was reused wrongly.
- Same key `K` while the first request is still running → "retry later".

Here, deposits, transfers and FX conversions all require an
`Idempotency-Key` (1–255 characters), scoped to the caller. Redis provides a
fast path; PostgreSQL is the source of truth.

> 🎤 **Interview line:** "Clients send an idempotency key per operation; we
> store the first result and replay it on retries, so at-least-once delivery
> never means double payment."

---

### 5. Sagas: transfers across services

**The problem.** A transfer touches the transfer service (the request), the
wallet service (the money), and later notification/webhook services. There's
no single database transaction across all of them — and any step can fail.

**The idea.** A **saga** is a sequence of small local transactions, each with
a **compensating action** that undoes it if a later step fails. Here the
transfer service is the **orchestrator** — it drives the steps and remembers
where each transfer is, so a crash just means "resume from the last step".

```text
1. Create transfer            → status: pending        (undo: mark failed)
2. Fraud / risk checks        → approve, review, or reject
3. Hold funds in wallet       → Alice's money reserved (undo: release hold)
4. Capture the hold           → Bob gets the money
5. Emit transfer.completed.v1 → emails + webhooks fire
        │
        └─ any failure after the hold → RELEASE the hold (compensation)
           and emit transfer.failed.v1
```

Transfers are **asynchronous**: `POST /v1/transfers` returns
`202 Accepted` immediately with a `Location` header; you poll
`GET /v1/transfers/{id}` to follow it to completion. Retries use backoff, and
every wallet operation inside the saga is itself idempotent, so re-running a
step is safe.

> 🎤 **Interview line:** "Cross-service transfers are orchestrated sagas:
> hold, then capture, with release as the compensating action — no distributed
> transaction needed, and every step is idempotent and resumable."

---

### 6. Events: transactional outbox + NATS JetStream

**The problem.** After a transfer completes, we must email Alice and Bob and
fire webhooks. If we update the database and *then* publish an event, a crash
in between loses the event forever. If we publish first, we might announce a
transfer that never committed.

**The idea — the transactional outbox.** Write the event into an `outbox`
table **in the same database transaction** as the business change. A relay
process then publishes outbox rows to **NATS JetStream** and marks them sent.
Either both the change and the event exist, or neither does. 🎯

```text
┌──────────────────────────── one DB transaction ───────────────────────────┐
│  UPDATE transfer SET status='completed'                                   │
│  INSERT INTO outbox (type='transfer.completed.v1', payload=...)           │
└───────────────────────────────────────────────────────────────────────────┘
                │ relay publishes
                ▼
        📨 NATS JetStream ──► ✉️ notification (emails)
                          └─► 🪝 webhook (signed deliveries)
```

Consumers are **idempotent** too (they remember processed event IDs), because
event delivery is *at-least-once*: duplicates can happen, double emails must
not. Events that keep failing after retries with backoff land in a
**dead-letter queue (DLQ)** for a human to inspect and replay
(`make dead-letters`, `make replay-dead-letters`).

Event types you'll see: `transfer.completed.v1` and `transfer.failed.v1`
(the `.v1` suffix is versioning — payloads can evolve without breaking
consumers).

> 🎤 **Interview line:** "Events go through a transactional outbox so the
> database change and the event commit atomically; consumers are idempotent
> and poison messages end up in a DLQ."

---

### 7. Auth: passwords, JWTs and refresh tokens

- **Passwords** are hashed with **argon2id** (slow and memory-hard on purpose,
  so brute-forcing a leaked database is expensive). Plain passwords are never
  stored or logged.
- **Access tokens** are short-lived **JWTs** signed with **EdDSA** (Ed25519).
  The gateway verifies the signature on every private route — no database
  lookup needed — and passes the user ID downstream.
- **Refresh tokens** are long-lived, stored hashed, and **rotate** on every
  use: `POST /v1/auth/refresh` returns a fresh access *and* refresh token,
  and the old refresh token stops working. If a stolen old token is replayed,
  that's a theft signal.
- **Ownership checks everywhere:** Alice's token asking for Bob's wallet gets
  a `404` — other people's resources simply "don't exist", so IDs can't be
  probed.
- Internal service-to-service routes live under `/internal/` on separate
  ports, protected by **mTLS** (mutual TLS certificates); the gateway never
  routes them.

> 🎤 **Interview line:** "Argon2id for passwords, short-lived EdDSA JWTs
> verified at the gateway, rotating refresh tokens, and ownership checks that
> return 404 for other users' resources."

---

### 8. gRPC between services

The gateway and transfer service talk to the wallet over **gRPC** (defined in
`proto/wallet/v1`), not REST:

- 📜 **Typed contracts** — the `.proto` file is the API; code is generated
  with `buf`, so client and server can't drift apart.
- ⏱️ **Deadlines** — every call carries a timeout, so a slow wallet can't pile
  up requests forever.
- 🛡️ **Interceptors** — cross-cutting concerns (auth context, logging,
  tracing, error-code mapping) live in one place.
- 🚀 Binary protobuf payloads are smaller and faster than JSON for
  service-to-service traffic.

REST is still used where it fits better: the public API, FX quotes, and
streaming CSV statements (files, not messages).

> 🎤 **Interview line:** "Public traffic is REST at the gateway; internal
> wallet calls are gRPC with typed contracts, deadlines and interceptors."

---

### 9. Rate limiting, fraud checks and FX

**Rate limiting (gateway + Redis).** Public routes (register/login/refresh)
are limited **per IP**; private routes **per user**. Buckets live in Redis so
all gateway instances share one count. This blunts credential stuffing and
abuse before it reaches the services.

**Fraud / risk checks (transfer service).** Before money moves:

- ⚡ **Velocity limits** in Redis catch bursts ("Bob pays Alice $1, again and
  again…") — too many transfers too fast gets flagged.
- 📏 **Rules engine** — e.g. a very large transfer (try $1,500 in
  `api/risk.http`) is parked for **manual review** instead of completing.
- 🧑‍⚖️ A reviewer approves or rejects via the internal API
  (`POST /internal/transfers/{id}/approve` / `reject`, with a required note).
  Approval captures the hold; rejection releases it. The reviewer's identity
  comes from their sign-in, never from the request body.

**FX — multi-currency conversion (wallet service).**

1. Ask for a **quote**: "sell $100 for euros" (`sell_amount`) or "buy exactly
   €50" (`buy_amount`). The quote locks a rate, shows the fee, and **expires**
   soon (`expires_at`).
2. **Convert** with the `quote_id` (idempotency key required). The ledger
   writes a **four-entry posting** across the two currencies plus the fee, so
   each currency still sums to zero.
3. Rates and rounding are exact integer arithmetic — no float ever touches
   the conversion. Reusing a spent quote is rejected (`quote_used`).

> 🎤 **Interview line:** "Redis-backed rate limits at the edge, velocity and
> rules-based fraud checks with manual review for big transfers, and expiring
> FX quotes settled as balanced four-entry postings."

---

### 10. Webhooks, reconciliation and observability

**Webhooks.** Users register an endpoint URL plus the event types they want
(`transfer.completed.v1`, `transfer.failed.v1`). Each delivery is **signed**
(headers `Webhook-Id`, `Webhook-Timestamp`, `Webhook-Signature: v1,...`) so
receivers can verify it really came from us and isn't a replay. Deliveries
retry with backoff, every attempt is in a **delivery log**, and you can
**replay** a delivery from the API. SSRF protection blocks URLs pointing at
cloud metadata services (`169.254.169.254` is rejected — try it in
`api/webhooks.http`). A verifying receiver lives in `cmd/webhook-receiver`.

**Reconciliation & reporting.** A scheduled job (with **leader election**, so
only one instance runs it) re-checks the ledger nightly: every transaction
balanced, every balance derivable. Users can download a CSV **statement** for
a date range; finance gets an internal **trial balance** CSV. If the books
ever don't balance, this is where it screams.

**Observability.** You can't fix what you can't see:

- 🔍 **OpenTelemetry traces** across HTTP, gRPC and NATS → Jaeger
  (`http://localhost:16686`). One transfer, one trace, every hop.
- 📊 **Prometheus metrics** on every service (`/metrics`) → Grafana
  dashboards (`http://localhost:3000`).
- 📝 Structured logs (`slog`) with request IDs (`X-Request-ID`) on every line.
- ❤️ **Health probes**: `/healthz` (process is up) and `/readyz` (dependencies
  reachable, not draining) — the difference matters during deploys.

There's also a **chaos harness** (`make chaos-up`) that injects network faults
with Toxiproxy and proves the books still balance, a **k6 load test**
(`make loadtest`), and a **Kubernetes** setup (kind + one Helm chart for all
six services, `make deploy`).

> 🎤 **Interview line:** "Signed, retryable webhooks with a delivery log and
> replay; nightly reconciliation over the ledger; and traces, metrics and
> structured logs wired through every service."

---

## 🔁 A Transfer, Step by Step

Alice pays Bob $15. Here's every hop:

```mermaid
sequenceDiagram
    autonumber
    participant C as 📱 Client
    participant G as 🚪 Gateway
    participant T as 🔀 Transfer svc
    participant W as 👛 Wallet svc (gRPC)
    participant N as 📨 NATS JetStream
    participant E as ✉️ Notification
    participant H as 🪝 Webhook svc

    C->>G: POST /v1/transfers<br/>Bearer token + Idempotency-Key<br/>{from, to, amount: 1500, currency: "USD"}
    G->>G: verify JWT · rate limit · timeout
    G->>T: forward request
    T->>T: validate + fraud/risk checks<br/>create transfer (pending)
    T-->>C: 202 Accepted + Location: /v1/transfers/{id}
    T->>W: HOLD $15 (Alice → Holds)
    W-->>T: hold placed (ledger entries written)
    alt approved ✅
        T->>W: CAPTURE $15 (Holds → Bob)
        T->>T: status = completed<br/>+ outbox: transfer.completed.v1
    else rejected / failed ❌
        T->>W: RELEASE $15 (Holds → Alice)
        T->>T: status = failed<br/>+ outbox: transfer.failed.v1
    end
    T->>N: relay publishes event from outbox
    N->>E: transfer.completed.v1 → emails to Alice & Bob
    N->>H: transfer.completed.v1 → signed webhook POST
    C->>G: GET /v1/transfers/{id} (poll)
    G-->>C: 200 {status: "completed", ...}
```

Notice the client gets its answer (`202`) **before** the money finishes
moving — the saga runs asynchronously and the client polls the transfer URL.
That's how real payment systems stay responsive under load.

---

## 📡 API Reference

Everything goes through the gateway at **`http://localhost:8080`** unless
noted. Amounts are always integer minor units (see
[concept 1](#1-money-is-an-integer-never-a-float)).

**Headers you'll use:**

| Header | When |
|---|---|
| `Authorization: Bearer <access_token>` | Every 🔒 private route |
| `Idempotency-Key: <unique-id>` | Every money-moving POST (deposits, transfers, FX conversions) |
| `Content-Type: application/json` | Requests with a JSON body |
| `X-Request-ID: <anything>` | Optional; echoed into logs/traces for debugging |

### 🔐 Auth

| Method & path | Auth | Body | What it does |
|---|---|---|---|
| `POST /v1/auth/register` | 🌐 public | `{"email", "password"}` | Create an account |
| `POST /v1/auth/login` | 🌐 public | `{"email", "password"}` | Log in → `{access_token, token_type, expires_in, refresh_token}` |
| `POST /v1/auth/refresh` | 🌐 public | `{"refresh_token"}` | Rotate tokens → fresh access + refresh token |
| `POST /v1/auth/logout` | 🔒 Bearer | `{"refresh_token"}` | Revoke the refresh token |
| `GET /v1/auth/me` | 🔒 Bearer | — | Who am I? → `{id, email, created_at}` |

### 👛 Wallets

| Method & path | Auth | Body / params | What it does |
|---|---|---|---|
| `POST /v1/wallets` | 🔒 Bearer | `{"currency": "USD"}` | Open a wallet in one currency → `{id, owner_id, currency, created_at}` |
| `GET /v1/wallets/{id}` | 🔒 Bearer | — | Get one of your wallets |
| `GET /v1/wallets/{id}/balance` | 🔒 Bearer | — | Derived balance → `{wallet_id, balance: {amount, currency}}` |
| `POST /v1/wallets/{id}/deposits` | 🔒 Bearer + 🔁 Idempotency-Key | `{"amount": 5000, "currency": "USD"}` | Deposit money (balanced against the external account) |
| `GET /v1/wallets/{id}/statement.csv?from=YYYY-MM-DD&to=YYYY-MM-DD` | 🔒 Bearer | UTC dates, both included | Download a CSV statement |
| `GET /v1/wallets/{id}/entries?limit=&cursor=` | 🔒 Bearer | Keyset pagination | List ledger entries — *wallet service directly (`:8081`), not routed by the gateway* |

### 🔀 Transfers

| Method & path | Auth | Body | What it does |
|---|---|---|---|
| `POST /v1/transfers` | 🔒 Bearer + 🔁 Idempotency-Key | `{"from": "<wallet-id>", "to": "<wallet-id>", "amount": 1500, "currency": "USD"}` | Start a transfer saga → `202 Accepted` + `Location: /v1/transfers/{id}` |
| `GET /v1/transfers/{id}` | 🔒 Bearer | — | Follow a transfer's status (only your own; others 404) |

### 💱 FX (currency conversion)

| Method & path | Auth | Body | What it does |
|---|---|---|---|
| `POST /v1/fx/quotes` | 🔒 Bearer | `{"from": "USD", "to": "EUR", "sell_amount": 10000}` **or** `{"from": "USD", "to": "EUR", "buy_amount": 5000}` | Get an expiring quote → `{id, sell, buy, fee, rate, expires_at}` |
| `POST /v1/fx/conversions` | 🔒 Bearer + 🔁 Idempotency-Key | `{"quote_id": "<quote-id>"}` | Execute the quote (four-entry ledger posting) |

### 🪝 Webhooks

| Method & path | Auth | Body / params | What it does |
|---|---|---|---|
| `POST /v1/webhooks/endpoints` | 🔒 Bearer | `{"url": "https://…", "event_types": ["transfer.completed.v1", "transfer.failed.v1"]}` | Register a webhook endpoint |
| `GET /v1/webhooks/endpoints` | 🔒 Bearer | — | List your endpoints |
| `DELETE /v1/webhooks/endpoints/{id}` | 🔒 Bearer | — | Delete an endpoint |
| `GET /v1/webhooks/deliveries?endpoint={id}` | 🔒 Bearer | — | The delivery log for an endpoint |
| `POST /v1/webhooks/deliveries/{id}/replay` | 🔒 Bearer | — | Re-send a past delivery |

### 🩺 Ops (every service)

| Method & path | What it does |
|---|---|
| `GET /healthz` | Liveness: the process is up (`{"status": "ok"}`) |
| `GET /readyz` | Readiness: dependencies reachable and not draining |
| `GET /metrics` | Prometheus metrics |

### 🔧 Internal (never routed by the gateway; mTLS / private network only)

| Method & path | Service | What it does |
|---|---|---|
| `POST /internal/transfers/{id}/approve` | transfer `:9083` | Reviewer approves a flagged transfer, body `{"note": "…"}` (note required) |
| `POST /internal/transfers/{id}/reject` | transfer `:9083` | Reviewer rejects it → hold is released |
| `GET /internal/trial-balance.csv` | wallet internal | Finance's trial balance across all accounts |
| `GET /internal/users/{id}` | auth | Look up a user for another service |
| `POST /v1/transfers` | wallet `:8081` | Direct wallet-to-wallet transfer (the public path is the transfer saga above) |

> 💡 Ready-made request collections live in [`api/`](api) — `gateway.http`,
> `transfers.http`, `fx.http`, `risk.http`, `reports.http`, `webhooks.http`.
> Open them with the VS Code REST Client extension and send requests in order.

---

## ▶️ Run It Locally

**You need:** Go 1.26, Docker, and `make`. (The `golang-migrate`, `sqlc` and
`buf` CLIs are only needed to create migrations or regenerate code.)

```bash
git clone https://github.com/vishalgupta-28/payments-backend.git
cd payments-backend

make keys                                          # throwaway local signing keys, in secrets/
docker compose --profile app up -d --build --wait  # infra + migrations + all six services
```

The gateway is now at **http://localhost:8080**. Handy UIs:

| UI | URL | What you'll see |
|---|---|---|
| 📬 Mailpit | http://localhost:8025 | Emails the notification service "sent" |
| 🔍 Jaeger | http://localhost:16686 | Traces across services |
| 📊 Prometheus | http://localhost:9090 | Raw metrics |
| 📈 Grafana | http://localhost:3000 | Dashboards |

**Working on one service?** Start only the infrastructure, then run that
service from source:

```bash
docker compose up -d     # PostgreSQL, Redis, NATS, Mailpit, Jaeger, Prometheus, Grafana
make run-wallet          # or run-auth, run-transfer, run-notification, run-gateway, run-webhook
```

Other useful targets: `make migrate-up`, `make dead-letters`,
`make replay-dead-letters`, `make reconciliation`, `make slow-queries`,
`make cover`, `make chaos-up`, `make deploy` (Kubernetes via kind + Helm).

---

## 🧪 Walkthrough: Alice Pays Bob with curl

With the stack running, this is the whole story in eight requests
(needs `curl` and [`jq`](https://jqlang.github.io/jq/)):

```bash
BASE=http://localhost:8080
PASS='correct horse battery staple'

# 1️⃣ Register Alice and Bob
curl -s -X POST $BASE/v1/auth/register -H 'Content-Type: application/json' \
  -d "{\"email\":\"alice@example.com\",\"password\":\"$PASS\"}"
curl -s -X POST $BASE/v1/auth/register -H 'Content-Type: application/json' \
  -d "{\"email\":\"bob@example.com\",\"password\":\"$PASS\"}"

# 2️⃣ Log both in, keep their tokens
ALICE=$(curl -s -X POST $BASE/v1/auth/login -H 'Content-Type: application/json' \
  -d "{\"email\":\"alice@example.com\",\"password\":\"$PASS\"}" | jq -r .access_token)
BOB=$(curl -s -X POST $BASE/v1/auth/login -H 'Content-Type: application/json' \
  -d "{\"email\":\"bob@example.com\",\"password\":\"$PASS\"}" | jq -r .access_token)

# 3️⃣ Open a USD wallet for each of them
ALICE_WALLET=$(curl -s -X POST $BASE/v1/wallets \
  -H "Authorization: Bearer $ALICE" -H 'Content-Type: application/json' \
  -d '{"currency":"USD"}' | jq -r .id)
BOB_WALLET=$(curl -s -X POST $BASE/v1/wallets \
  -H "Authorization: Bearer $BOB" -H 'Content-Type: application/json' \
  -d '{"currency":"USD"}' | jq -r .id)

# 4️⃣ Alice deposits $50.00 (5000 minor units) — note the Idempotency-Key
curl -s -X POST $BASE/v1/wallets/$ALICE_WALLET/deposits \
  -H "Authorization: Bearer $ALICE" -H "Idempotency-Key: $(uuidgen)" \
  -H 'Content-Type: application/json' \
  -d '{"amount":5000,"currency":"USD"}'

# 5️⃣ Alice pays Bob $15.00 — a saga starts, answer is 202 Accepted
TRANSFER=$(curl -s -X POST $BASE/v1/transfers \
  -H "Authorization: Bearer $ALICE" -H "Idempotency-Key: $(uuidgen)" \
  -H 'Content-Type: application/json' \
  -d "{\"from\":\"$ALICE_WALLET\",\"to\":\"$BOB_WALLET\",\"amount\":1500,\"currency\":\"USD\"}" | jq -r .id)

# 6️⃣ Follow the transfer until it completes
curl -s $BASE/v1/transfers/$TRANSFER -H "Authorization: Bearer $ALICE"

# 7️⃣ Check the balances: Alice $35.00, Bob $15.00
curl -s $BASE/v1/wallets/$ALICE_WALLET/balance -H "Authorization: Bearer $ALICE"
curl -s $BASE/v1/wallets/$BOB_WALLET/balance   -H "Authorization: Bearer $BOB"

# 8️⃣ Peek at the notification emails
open http://localhost:8025   # Mailpit — or just paste it in your browser
```

Try sending step 5 twice with the **same** `Idempotency-Key`: the second
response is a replay of the first, and Bob is still paid exactly once. 🔁

---

## ✅ Tests

```bash
make test             # unit tests only, fast
make test-integration # real PostgreSQL, Redis and NATS in throwaway containers (needs Docker)
make test-race        # the same, with Go's race detector
make loadtest         # k6 load test of transfers through the gateway (app profile must be running)
make cover            # coverage report
```

The suite includes integration tests on testcontainers, table tests, ledger
invariant checks (entries always sum to zero), and fuzz fixes — the kind of
testing a system that moves money deserves.

---

## 🗂️ Project Structure

```text
payments-backend/
├── api/                  # .http request collections (gateway, transfers, fx, risk, reports, webhooks)
├── chaos/                # chaos harness: Toxiproxy faults, "the books still balance"
├── cmd/                  # one main() per binary
│   ├── gateway/  auth/  wallet/  transfer/  notification/  webhook/
│   ├── webhook-receiver/ # a verifying receiver to test webhooks against
│   ├── chaos/  devca/  eventlog/
├── db/                   # per-service migrations + sqlc queries
│   ├── auth/  wallet/  transfer/  notification/  webhook/
├── deploy/               # Kubernetes / Helm deployment
├── internal/
│   ├── gateway/          # routing, JWT checks, rate limits, CORS
│   ├── auth/             # users, argon2id, EdDSA JWTs, rotating refresh tokens
│   ├── wallet/           # double-entry ledger, holds, deposits, FX, statements
│   ├── transfer/         # sagas, risk checks (internal/transfer/risk)
│   ├── notification/     # event consumers, emails, DLQ
│   ├── webhook/          # endpoints, signed deliveries, replay
│   ├── fx/               # rates, quotes, exact conversion math
│   └── platform/         # shared building blocks:
│       ├── authn/        #   token verification
│       ├── events/       #   event types
│       ├── health/       #   /healthz + /readyz probes
│       ├── httpx/        #   HTTP helpers, observability middleware
│       ├── idempotency/  #   Idempotency-Key handling
│       ├── jobs/         #   scheduled jobs with leader election
│       ├── mtls/         #   mutual TLS between services
│       ├── natsx/        #   NATS JetStream wiring
│       ├── outbox/       #   transactional outbox + relay
│       ├── postgres/     #   pools, migrations, metrics
│       ├── redis/        #   Redis wiring
│       └── telemetry/    #   OpenTelemetry traces/metrics/logs
├── loadtest/             # k6 load test
├── proto/wallet/v1/      # gRPC contract for the wallet service
├── scripts/              # helper scripts
├── docker-compose.yml    # the whole system, locally
└── Makefile              # run / test / migrate / deploy targets
```

---

## 🎤 Interview Cheat Sheet

One line per concept — say the line, then tell the story from this README.

| Concept | The one-liner |
|---|---|
| 💰 Money | "Integer minor units + currency code; floats never touch a balance." |
| 📒 Double-entry ledger | "Balances are derived from append-only entries; every transaction sums to zero per currency." |
| ✋ Holds | "Hold first, then capture or release — like a card authorization." |
| 🔁 Idempotency | "Client sends an Idempotency-Key; retries replay the stored result instead of double-paying." |
| 🔀 Sagas | "Orchestrated steps with compensating actions replace distributed transactions." |
| 📤 Outbox | "Event and DB change commit in one transaction; a relay publishes to NATS." |
| 📨 Events | "At-least-once delivery + idempotent consumers + a DLQ for poison messages." |
| 🔐 Auth | "Argon2id passwords, short-lived EdDSA JWTs at the gateway, rotating refresh tokens." |
| ⚡ gRPC | "Typed proto contracts, deadlines and interceptors for internal calls." |
| 🚦 Rate limits | "Redis buckets: per-IP on public routes, per-user on private ones." |
| 🕵️ Fraud | "Velocity limits + rules engine + manual review for large transfers." |
| 💱 FX | "Expiring quotes, exact integer math, balanced four-entry postings." |
| 🪝 Webhooks | "Signed deliveries with retries, a delivery log, replay, and SSRF protection." |
| 🧾 Reconciliation | "Nightly job proves the ledger balances; statements and trial balance for humans." |
| 🔭 Observability | "OTel traces, Prometheus metrics, structured logs with request IDs, health probes." |
| 🗄️ DB per service | "Each service owns its PostgreSQL database; sagas and events connect them." |

**The 30-second pitch:** *"It's a Go microservices payments backend — gateway,
auth, wallet, transfer, notification and webhook services, each with its own
PostgreSQL database. Money lives in a double-entry ledger with derived
balances, transfers run as sagas with hold/capture/release, every money-moving
write is idempotent, and events flow through a transactional outbox onto NATS
JetStream for emails and signed webhooks."*

---

## 📜 License & Credits

Licensed under the [MIT License](LICENSE) — read it, run it, build on it.

This code is from the course
**[Build a Production-Grade Payments Backend with Go Microservices](https://www.fiston.dev/courses/build-a-production-grade-payments-backend-in-go)**
at [fiston.dev](https://www.fiston.dev), where every line was typed on camera
and every decision explained across 24 episodes. Full credit for the original
code and design goes to the course author.

This repository is kept as a **learning and interview-preparation project**:
a place to study the patterns, run the system, and explain it end to end.
Treat it as a starting point for learning rather than a drop-in system for
moving real money.

---

*Built with Go 🐹 · PostgreSQL 🐘 · Redis ⚡ · NATS JetStream 📨 · gRPC 🔌*
