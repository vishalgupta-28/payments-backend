#!/bin/sh
# Free-tier single-container entrypoint: everything on 127.0.0.1.
#
# Required env: DATABASE_URL  (admin/owner URL of the external Postgres,
#                              e.g. Neon free DIRECT connection string;
#                              the role must be able to CREATE ROLE and
#                              CREATE DATABASE - Neon's default role can)
# Optional env: PORT (Render sets it), AUTH_ED25519_PRIVATE_KEY_PEM
#               (persist the token-signing key across restarts; without
#               it a fresh key is generated each boot and old access
#               tokens stop verifying), GATEWAY_CORS_ORIGINS.
set -eu
echo "entrypoint: starting"

: "${DATABASE_URL:?DATABASE_URL is required (Neon free direct connection string)}"
PORT="${PORT:-10000}"
BIN=/app/bin
SECRETS=/tmp/secrets
mkdir -p "$SECRETS/tls" /tmp/nats /tmp/redis
umask 077

# ---------------------------------------------------------------- keys/certs
# mTLS cannot be disabled; certs carry logical names (wallet, auth, ...)
# because clients hardcode ServerName. Fresh CA every boot is fine: all
# peers live in this container and restart together.
"$BIN/devca" -dir "$SECRETS/tls" -valid 8760h \
  gateway wallet auth transfer notification ops

if [ -n "${AUTH_ED25519_PRIVATE_KEY_PEM:-}" ]; then
  printf '%s\n' "$AUTH_ED25519_PRIVATE_KEY_PEM" > "$SECRETS/auth_ed25519.pem"
else
  openssl genpkey -algorithm ed25519 -out "$SECRETS/auth_ed25519.pem" 2>/dev/null
fi
openssl pkey -in "$SECRETS/auth_ed25519.pem" -pubout \
  -out "$SECRETS/auth_ed25519.pub.pem" 2>/dev/null

# ------------------------------------------------------------ infra: redis
# Redis is cache/rate-limit only and clients fail fast, but bundling it
# keeps rate limits and velocity checks working. 32 MB cap: the whole
# container has 512 MB.
redis-server --bind 127.0.0.1 --port 6379 --daemonize yes \
  --save '' --appendonly no --maxmemory 32mb \
  --maxmemory-policy allkeys-lru --dir /tmp/redis --logfile ''
echo "entrypoint: starting redis"
i=0; until redis-cli -h 127.0.0.1 ping >/dev/null 2>&1; do i=$((i+1)); [ $i -gt 30 ] && { echo "entrypoint: redis timeout"; break; }; sleep 1; done
echo "entrypoint: redis ready"

# ------------------------------------------------------------- infra: nats
# JetStream store is on the ephemeral disk: streams/consumers are recreated
# by the services on boot; undelivered events are lost on restart/sleep.
nats-server -a 127.0.0.1 -p 4222 -m 8222 -js -sd /tmp/nats &
echo "entrypoint: starting nats"
i=0; until wget -q -O /dev/null "http://127.0.0.1:8222/healthz?js-enabled-only=true"; do i=$((i+1)); [ $i -gt 30 ] && { echo "entrypoint: nats timeout"; break; }; sleep 1; done
echo "entrypoint: nats ready"

# ---------------------------------------------------------- database setup
# Split DATABASE_URL into parts so we can build per-service URLs.
# Expected: postgres://user:pass@host[:port]/dbname?sslmode=require...
rest=${DATABASE_URL#*://}
authority=${rest%%/*}
hostport=${authority##*@}
admin_user=${authority%%:*}
pathq=${rest#*/}
query=""
case "$pathq" in *\?*) query="?${pathq#*\?}" ;; esac

# url_for <user> <password> <database>
url_for() { printf 'postgres://%s:%s@%s/%s%s' "$1" "$2" "$hostport" "$3" "$query"; }
admin_url_for() { # same credentials as DATABASE_URL, different database
  printf '%s://%s/%s%s' "${DATABASE_URL%%://*}" "$authority" "$1" "$query"
}

SERVICES="wallet auth transfer notification webhook"

# Fresh app-role passwords each boot (hex = URL-safe). Roles/databases are
# created if missing; passwords are rotated to match this boot.
for s in $SERVICES; do
  eval "pw_$s=$(openssl rand -hex 16)"
done

echo "entrypoint: bootstrapping roles and databases"
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -q \
  -v pw_wallet="$pw_wallet" -v pw_auth="$pw_auth" \
  -v pw_transfer="$pw_transfer" -v pw_notification="$pw_notification" \
  -v pw_webhook="$pw_webhook" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', r, p)
FROM (VALUES ('wallet_app', :'pw_wallet'), ('auth_app', :'pw_auth'),
             ('transfer_app', :'pw_transfer'),
             ('notification_app', :'pw_notification'),
             ('webhook_app', :'pw_webhook')) AS t(r, p)
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = r) \gexec
ALTER ROLE wallet_app       PASSWORD :'pw_wallet';
ALTER ROLE auth_app         PASSWORD :'pw_auth';
ALTER ROLE transfer_app     PASSWORD :'pw_transfer';
ALTER ROLE notification_app PASSWORD :'pw_notification';
ALTER ROLE webhook_app      PASSWORD :'pw_webhook';
SELECT format('CREATE DATABASE %I', d)
FROM (VALUES ('wallet'), ('auth'), ('transfer'),
             ('notification'), ('webhook')) AS t(d)
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = d) \gexec
SQL

for s in $SERVICES; do
  psql "$(admin_url_for "$s")" -v ON_ERROR_STOP=1 -q \
    -v app="${s}_app" -v admin="$admin_user" -v db="$s" <<'SQL'
REVOKE CONNECT ON DATABASE :"db" FROM PUBLIC;
GRANT CONNECT ON DATABASE :"db" TO :"app";
GRANT USAGE ON SCHEMA public TO :"app";
ALTER DEFAULT PRIVILEGES FOR ROLE :"admin" IN SCHEMA public
  GRANT SELECT, INSERT, UPDATE, DELETE ON TABLES TO :"app";
ALTER DEFAULT PRIVILEGES FOR ROLE :"admin" IN SCHEMA public
  GRANT USAGE, SELECT ON SEQUENCES TO :"app";
SQL
done

# ------------------------------------------------------------- environment
# APP_ENV must stay development on this free demo: wallet refuses the
# built-in dev FX rates in production and exits (fx.DevRates), which
# killed the first Render deploy. Real money needs a real FX provider.
export APP_ENV=development LOG_FORMAT=json
# 512 MB total: keep Go heaps and DB pools small.
export GOMEMLIMIT=64MiB GOGC=50
export AUTH_PRIVATE_KEY_FILE="$SECRETS/auth_ed25519.pem"
for v in WALLET TRANSFER WEBHOOK GATEWAY; do
  export "${v}_AUTH_PUBLIC_KEY_FILE=$SECRETS/auth_ed25519.pub.pem"
done
for s in gateway wallet auth transfer notification; do
  upper=$(printf '%s' "$s" | tr 'a-z' 'A-Z')
  export "${upper}_TLS_DIR=$SECRETS/tls/$s"
done
# Discovery: defaults already point at localhost ports; be explicit.
export GATEWAY_HTTP_ADDR=":$PORT"
export GATEWAY_WALLET_ADDR="dns:///127.0.0.1:9081"
export GATEWAY_AUTH_URL="http://127.0.0.1:8082"
export GATEWAY_TRANSFER_URL="http://127.0.0.1:8083"
export GATEWAY_WEBHOOK_URL="http://127.0.0.1:8085"
export GATEWAY_WALLET_URL="http://127.0.0.1:8081"
export GATEWAY_REDIS_URL="redis://127.0.0.1:6379/0"
export TRANSFER_WALLET_ADDR="dns:///127.0.0.1:9081"
export TRANSFER_REDIS_URL="redis://127.0.0.1:6379/0"
export WALLET_REDIS_URL="redis://127.0.0.1:6379/0"
export WALLET_NATS_URL="nats://127.0.0.1:4222"
export TRANSFER_NATS_URL="nats://127.0.0.1:4222"
# Demo limits: default risk velocity is 5 transfers/10min, too low for demos.
export TRANSFER_RISK_MAX_COUNT="${TRANSFER_RISK_MAX_COUNT:-1000}"
export TRANSFER_RISK_MAX_AMOUNT="${TRANSFER_RISK_MAX_AMOUNT:-100000000}"
export TRANSFER_RISK_REVIEW_ABOVE="${TRANSFER_RISK_REVIEW_ABOVE:-100000000}"
export TRANSFER_RISK_FIRST_TIME_ABOVE="${TRANSFER_RISK_FIRST_TIME_ABOVE:-100000000}"
export NOTIFICATION_NATS_URL="nats://127.0.0.1:4222"
export WEBHOOK_NATS_URL="nats://127.0.0.1:4222"
export NOTIFICATION_AUTH_URL="https://127.0.0.1:9082"
# No SMTP on free tier (outbound mail ports are blocked anyway);
# notification retries/DLQs, payments are unaffected.
export NOTIFICATION_SMTP_ADDR="${NOTIFICATION_SMTP_ADDR:-127.0.0.1:1025}"
for s in $SERVICES; do
  upper=$(printf '%s' "$s" | tr 'a-z' 'A-Z')
  export "${upper}_DB_MAX_CONNS=3"
done
export WALLET_DB_REPORT_CONNS=1

# -------------------------------------------------------------- migrations
# Run as the admin/owner (tables owned by admin; *_app gets DML via the
# default privileges above). Migrations REVOKE from *_app, so the roles
# must exist first - the bootstrap above guarantees that.
for s in $SERVICES; do
  upper=$(printf '%s' "$s" | tr 'a-z' 'A-Z')
  echo "entrypoint: migrating $s"
  env "${upper}_DATABASE_URL=$(admin_url_for "$s")" "$BIN/$s" -migrate
done

# Tables from earlier boots predate this boot's default privileges: grant
# DML on everything, then re-apply the append-only revokes the migrations
# enforce (db/wallet 000009, db/auth 000003, db/transfer 000005).
for s in $SERVICES; do
  psql "$(admin_url_for "$s")" -v ON_ERROR_STOP=1 -q -v app="${s}_app" <<'SQL'
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO :"app";
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO :"app";
SQL
done
psql "$(admin_url_for wallet)" -v ON_ERROR_STOP=1 -q \
  -c "REVOKE UPDATE, DELETE ON transactions, entries FROM wallet_app"
psql "$(admin_url_for auth)" -v ON_ERROR_STOP=1 -q \
  -c "REVOKE UPDATE ON users FROM auth_app"
psql "$(admin_url_for transfer)" -v ON_ERROR_STOP=1 -q \
  -c "REVOKE ALL ON audit_log FROM transfer_app" \
  -c "GRANT INSERT ON audit_log TO transfer_app" \
  -c "REVOKE UPDATE, DELETE ON transfer_steps, risk_decisions FROM transfer_app"

# ------------------------------------------------------------------- start
# Services run as their *_app role. Order matters for NATS consumers:
# wallet + transfer create the streams notification/webhook consume.
start() { # start <service>
  s=$1; upper=$(printf '%s' "$s" | tr 'a-z' 'A-Z')
  eval "pw=\$pw_$s"
  env "${upper}_DATABASE_URL=$(url_for "${s}_app" "$pw" "$s")" "$BIN/$s" &
  echo "entrypoint: started $s (pid $!)"
}
wait_ready() { # wait_ready <service>: binary probes its own /readyz
  s=$1; upper=$(printf '%s' "$s" | tr 'a-z' 'A-Z')
  eval "pw=\$pw_$s"
  i=0
  until env "${upper}_DATABASE_URL=$(url_for "${s}_app" "$pw" "$s")" \
        "$BIN/$s" -healthcheck 2>/dev/null; do
    i=$((i + 1)); [ "$i" -gt 60 ] && { echo "entrypoint: $s never became ready" >&2; exit 1; }
    sleep 2
  done
  echo "entrypoint: $s ready"
}

start wallet;   wait_ready wallet
start auth;     wait_ready auth
start transfer; wait_ready transfer
start notification
start webhook

# Gateway last, in the foreground: it is the public $PORT listener, and
# if it dies the container (and Render's restart) should too.
echo "entrypoint: starting gateway on :$PORT"
exec "$BIN/gateway"
