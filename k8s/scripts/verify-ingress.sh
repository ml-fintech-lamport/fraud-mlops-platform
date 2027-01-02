#!/usr/bin/env bash
# Usage: k8s/scripts/verify-ingress.sh
# Read-only: the console and the API answer through the Ingress, and nothing internal does. No login is tried.
set -euo pipefail
HTTP_URL="http://localhost:${HTTP_PORT:-9080}"
HTTPS_URL="https://localhost:${HTTPS_PORT:-9443}"
FAILED=0
BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT
get() { curl -sk --max-time 10 -o "$BODY" -w '%{http_code}' "$@" || true; } # -> status, body in $BODY
check() { # name, expected status, text expected in the body (or ""), curl arguments
  local name="$1" want="$2" text="$3" got; shift 3
  got="$(get "$@")"
  # grep finds nothing in an empty body, not even an empty text
  if [[ "$got" == "$want" ]] && { [[ -z "$text" ]] || grep -qi -- "$text" "$BODY"; }; then echo "OK    $name $got"
  else echo "FAIL  $name $got (expected $want${text:+ with \"$text\"})"; FAILED=1; fi
}

for _ in $(seq 15); do [[ "$(get "$HTTP_URL/")" == 200 ]] && break; sleep 1; done # Traefik needs a moment
for url in "$HTTP_URL" "$HTTPS_URL"; do
  echo "== $url"
  check "console" 200 "<html" "$url/"
  check "console settings" 200 apiBase "$url/config.json"
  check "API without a token" 401 "" "$url/api/v1/customers"
  check "another host name" 404 "" -H "Host: example.org" "$url/"
done
echo "== nothing internal"
# the console answers its home page for a path it does not know
for path in /actuator/prometheus /actuator/health /internal/alerts /metrics; do
  check "$path is the console" 200 "<html" "$HTTP_URL$path"
done
check "/api/actuator/prometheus" 401 "" "$HTTP_URL/api/actuator/prometheus"

if [[ "$FAILED" -eq 0 ]]; then echo "RESULT: entry point as expected"; else echo "RESULT: FAILED"; exit 1; fi
