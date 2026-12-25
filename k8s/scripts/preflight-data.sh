#!/usr/bin/env bash
# preflight-data.sh - read-only checks before deploying the data layer.
# Prints names and non-secret facts only. Usage: k8s/scripts/preflight-data.sh [backend-dir]
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
BACKEND_DIR="${1:-${BACKEND_DIR:-modules/backend}}"
ENV_FILE="$BACKEND_DIR/.env"
FAILED=0
ok()   { printf 'OK    %s\n' "$*"; }
warn() { printf 'WARN  %s\n' "$*"; }
bad()  { printf 'FAIL  %s\n' "$*"; FAILED=1; }

echo "== tools and cluster"
for t in kubectl docker jq openssl; do command -v "$t" >/dev/null && ok "tool $t" || bad "missing tool $t"; done
docker info >/dev/null 2>&1 && ok "docker daemon reachable" || bad "docker daemon not reachable (start Docker Desktop)"
kubectl cluster-info >/dev/null 2>&1 && ok "cluster reachable" || bad "cluster not reachable (k3d cluster start fraud)"
ready="$(kubectl get nodes --no-headers 2>/dev/null | grep -c ' Ready' || true)"
[ "${ready:-0}" -ge 3 ] && ok "nodes Ready: $ready" || warn "nodes Ready: ${ready:-0} (expected 3)"
sc="$(kubectl get sc -o json 2>/dev/null | jq -r '.items[] | select(.metadata.annotations["storageclass.kubernetes.io/is-default-class"]=="true") | .metadata.name')"
[ -n "$sc" ] && ok "default StorageClass: $sc" || bad "no default StorageClass"
ms="$(kubectl -n kube-system get deploy metrics-server -o jsonpath='{.status.availableReplicas}' 2>/dev/null)"
[ "${ms:-0}" = "1" ] && ok "metrics-server available" || warn "metrics-server not available yet (needed for kubectl top and the HPA)"

echo "== local environment (names only)"
[ -f "$ENV_FILE" ] && ok "$ENV_FILE present" || bad "$ENV_FILE missing (run: make compose-up once)"
for n in POSTGRES_ADMIN_PASSWORD AUDIT_OWNER_PASSWORD AUDIT_DB_PASSWORD AUTH_DB_PASSWORD CUSTOMER_DB_PASSWORD \
         NOTIFICATION_DB_PASSWORD RISK_DB_PASSWORD TRANSACTION_DB_PASSWORD BACKUP_DB_PASSWORD \
         AUDIT_RABBIT_PASSWORD AUTH_RABBIT_PASSWORD CUSTOMER_RABBIT_PASSWORD NOTIFICATION_RABBIT_PASSWORD \
         RISK_RABBIT_PASSWORD TRANSACTION_RABBIT_PASSWORD RABBITMQ_USER RABBITMQ_PASSWORD \
         BOOTSTRAP_ADMIN_PASSWORD BOOTSTRAP_ANALYST_PASSWORD BOOTSTRAP_SERVICE_TRANSACTION_PASSWORD \
         BOOTSTRAP_SYSTEM_PASSWORD ALERT_WEBHOOK_TOKEN; do
  grep -qE "^[[:space:]]*(export[[:space:]]+)?$n=." "$ENV_FILE" 2>/dev/null && ok "env $n" || bad "env $n missing or empty"
done
[ -f "$BACKEND_DIR/.secrets/rabbitmq/definitions.json" ] && ok "rabbitmq definitions" || bad "rabbitmq definitions missing"
ls "$BACKEND_DIR"/.secrets/jwt/*-private.pem >/dev/null 2>&1 && ok "jwt private key" || bad "jwt private key missing"
[ -d "$BACKEND_DIR/.secrets/jwt/public" ] && ok "jwt public keys" || bad "jwt public keys missing"
ls "$BACKEND_DIR"/infra/postgres/*.sql >/dev/null 2>&1 && ok "postgres init SQL" || bad "postgres init SQL missing"

echo "== image users (assumptions of the manifests)"
for spec in "postgres:17-alpine postgres" "rabbitmq:4-management-alpine rabbitmq"; do
  read -r image user <<<"$spec"
  u="$(docker run --rm --entrypoint id "$image" -u "$user" 2>/dev/null)"; g="$(docker run --rm --entrypoint id "$image" -g "$user" 2>/dev/null)"
  [[ "$u" =~ ^[0-9]+$ && "$g" =~ ^[0-9]+$ ]] && ok "$image runs as $user uid=$u gid=$g" || bad "cannot read the user of $image"
done

echo "== what the compose does (facts used by the manifests; values are never printed)"
if cfg="$(cd "$BACKEND_DIR" && docker compose --profile apps --profile console config --format json 2>/dev/null)" && [ -n "$cfg" ]; then
  echo "-- postgres environment names";  jq -r '.services.postgres.environment // {} | keys[]' <<<"$cfg" | sed 's/^/   /'
  echo "-- postgres volumes";            jq -r '.services.postgres.volumes[]? | "   \(.source // "-") -> \(.target)"' <<<"$cfg"
  echo "-- postgres command";            jq -c '.services.postgres.command // "-"' <<<"$cfg" | sed 's/^/   /'
  echo "-- rabbitmq environment names";  jq -r '.services.rabbitmq.environment // {} | keys[]' <<<"$cfg" | sed 's/^/   /'
  echo "-- rabbitmq default vhost";      jq -r '.services.rabbitmq.environment.RABBITMQ_DEFAULT_VHOST // "-"' <<<"$cfg" | sed 's/^/   /'
  echo "-- rabbitmq volumes";            jq -r '.services.rabbitmq.volumes[]? | "   \(.source // "-") -> \(.target)"' <<<"$cfg"
else
  warn "docker compose config failed: skipped"
fi
echo "-- infra/rabbitmq/rabbitmq.conf (no secret expected, read it before pasting)"
sed 's/^/   /' "$BACKEND_DIR/infra/rabbitmq/rabbitmq.conf" 2>/dev/null || echo "   (absent)"
echo "-- HikariCP pool size settings"
grep -rnE 'maximum-pool-size|maximumPoolSize' "$BACKEND_DIR" --include=*.yml --include=*.yaml --include=*.properties 2>/dev/null | head -5 | sed 's/^/   /'
echo
[ "$FAILED" -eq 0 ] && echo "PREFLIGHT: ready" || echo "PREFLIGHT: fix the FAIL lines first"
exit "$FAILED"
