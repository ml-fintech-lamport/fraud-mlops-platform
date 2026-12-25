#!/usr/bin/env bash
# make-secrets.sh - create or update the Secrets of namespace "fraud" from the local backend environment.
# Values are read from <backend-dir>/.env and <backend-dir>/.secrets and piped straight to kubectl:
# they are never printed and never written inside the repository (only to a private temp dir).
# Usage: k8s/scripts/make-secrets.sh [backend-dir]
set -euo pipefail
cd "$(dirname "$0")/../.."
BACKEND_DIR="${1:-${BACKEND_DIR:-modules/backend}}"
ENV_FILE="$BACKEND_DIR/.env"
NS=fraud
[ -f "$ENV_FILE" ] || { echo "ERROR: $ENV_FILE not found (run: make compose-up once)" >&2; exit 1; }

umask 077
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

kubectl apply -f k8s/base/00-namespace.yaml >/dev/null

# Print the value of variable $1 from the .env file (surrounding quotes stripped); fail if missing or empty.
get_var() {
  local line v
  line="$(grep -E "^[[:space:]]*(export[[:space:]]+)?$1=" "$ENV_FILE" | tail -n1 || true)"
  [ -n "$line" ] || return 1
  v="${line#*=}"; v="${v%$'\r'}"
  case "$v" in
    \"*\") v="${v#\"}"; v="${v%\"}" ;;
    \'*\') v="${v#\'}"; v="${v%\'}" ;;
  esac
  [ -n "$v" ] || return 1
  printf '%s' "$v"
}

# apply_secret NAME KEY[=SOURCE_VAR] ...  (SOURCE_VAR defaults to KEY)
apply_secret() {
  local name="$1"; shift
  local dir spec key src
  dir="$(mktemp -d "$TMP/s.XXXXXX")"
  for spec in "$@"; do
    key="${spec%%=*}"; src="${spec#*=}"
    get_var "$src" > "$dir/$key" || { echo "ERROR: $src is missing or empty in $ENV_FILE" >&2; exit 1; }
  done
  kubectl -n "$NS" create secret generic "$name" --from-file="$dir" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
  echo "secret/$name ($# keys)"
}

# PostgreSQL superuser, application roles and backup role (read by the init SQL through \getenv)
apply_secret postgres-env \
  POSTGRES_PASSWORD=POSTGRES_ADMIN_PASSWORD \
  AUDIT_OWNER_PASSWORD AUDIT_DB_PASSWORD AUTH_DB_PASSWORD CUSTOMER_DB_PASSWORD \
  NOTIFICATION_DB_PASSWORD RISK_DB_PASSWORD TRANSACTION_DB_PASSWORD BACKUP_DB_PASSWORD

# RabbitMQ default account
apply_secret rabbitmq-env RABBITMQ_DEFAULT_USER=RABBITMQ_USER RABBITMQ_DEFAULT_PASS=RABBITMQ_PASSWORD

# Application credentials: each pod will reference only its own keys (phase 7b)
apply_secret backend-env \
  AUDIT_DB_PASSWORD AUDIT_OWNER_PASSWORD AUDIT_RABBIT_PASSWORD \
  AUTH_DB_PASSWORD AUTH_RABBIT_PASSWORD \
  CUSTOMER_DB_PASSWORD CUSTOMER_RABBIT_PASSWORD \
  NOTIFICATION_DB_PASSWORD NOTIFICATION_RABBIT_PASSWORD \
  RISK_DB_PASSWORD RISK_RABBIT_PASSWORD \
  TRANSACTION_DB_PASSWORD TRANSACTION_RABBIT_PASSWORD \
  BOOTSTRAP_ADMIN_PASSWORD BOOTSTRAP_ANALYST_PASSWORD \
  BOOTSTRAP_SERVICE_TRANSACTION_PASSWORD BOOTSTRAP_SYSTEM_PASSWORD ALERT_WEBHOOK_TOKEN

# Credentials of the nightly pg_dump job (phase 12)
apply_secret backup-env BACKUP_DB_PASSWORD

# RabbitMQ topology (contains users and password hashes: a Secret, not a ConfigMap)
kubectl -n "$NS" create secret generic rabbitmq-definitions \
  --from-file=review-definitions.json="$BACKEND_DIR/.secrets/rabbitmq/definitions.json" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "secret/rabbitmq-definitions (1 key)"

# JWT: private key for auth-service only, public keys for everybody (public keys are not secret)
priv="$(find "$BACKEND_DIR/.secrets/jwt" -maxdepth 1 -name '*-private.pem' | sort | head -n1)"
[ -n "$priv" ] || { echo "FAIL  no JWT private key in $BACKEND_DIR/.secrets/jwt" >&2; exit 1; }
kubectl -n "$NS" create secret generic jwt-private-key --from-file="$(basename "$priv")=$priv" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "secret/jwt-private-key ($(basename "$priv"))"
kubectl -n "$NS" create configmap jwt-public-keys --from-file="$BACKEND_DIR/.secrets/jwt/public" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
echo "configmap/jwt-public-keys"

# MLflow database password: generated once, never overwritten
if kubectl -n "$NS" get secret mlflow-db >/dev/null 2>&1; then
  echo "secret/mlflow-db (kept)"
else
  openssl rand -hex 24 | tr -d '\n' > "$TMP/mlflow_pw"
  kubectl -n "$NS" create secret generic mlflow-db --from-file=MLFLOW_DB_PASSWORD="$TMP/mlflow_pw" >/dev/null
  echo "secret/mlflow-db (generated)"
fi
