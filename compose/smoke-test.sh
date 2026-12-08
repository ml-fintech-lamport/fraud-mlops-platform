#!/usr/bin/env bash
# smoke-test.sh [backend-dir]
# Checks that the local stack answers on every published port.
# Exits with the number of failed checks (0 = everything OK).
set -u
DIR="${1:-modules/backend}"
GW_PORT="$(grep -E '^GATEWAY_PORT=' "$DIR/.env" 2>/dev/null | cut -d= -f2)"
GW_PORT="${GW_PORT:-8089}"
fail=0

# check <name> <url> <accepted HTTP codes, space separated>
check() {
  local name="$1" url="$2" expected="$3" code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$url" || true)
  if [[ " $expected " == *" $code "* ]]; then
    printf "OK    %-24s HTTP %s  %s\n" "$name" "$code" "$url"
  else
    printf "FAIL  %-24s HTTP %s (expected: %s)  %s\n" "$name" "$code" "$expected" "$url"
    fail=$((fail + 1))
  fi
}

# dc <args...>: docker compose in the backend directory (explicit files, independent of the environment)
dc() { ( cd "$DIR" && docker compose -f compose.yaml -f compose.console.yaml --profile apps --profile console "$@" ); }

check frontend              "http://localhost:5173/"                            "200"
check gateway-api           "http://localhost:${GW_PORT}/"                      "200 401 403 404"
check gateway-readiness     "http://localhost:9090/actuator/health/readiness"   "200"
check transaction-service   "http://localhost:8081/actuator/health/readiness"   "200"
check risk-service          "http://localhost:8082/actuator/health/readiness"   "200"
check customer-service      "http://localhost:8083/actuator/health/readiness"   "200"
check auth-service          "http://localhost:8084/actuator/health/readiness"   "200"
check audit-service         "http://localhost:8085/actuator/health/readiness"   "200"
check notification-service  "http://localhost:8086/actuator/health/readiness"   "200"
check ml-liveness           "http://localhost:8000/health"                      "200"
# 503 is accepted until the model artifacts are delivered (known missing piece)
check ml-readiness          "http://localhost:8000/ready"                       "200 503"

if dc exec -T postgres pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1; then
  echo "OK    postgres                 accepting connections"
else
  echo "FAIL  postgres                 not ready"; fail=$((fail + 1))
fi

if dc exec -T --user rabbitmq rabbitmq rabbitmq-diagnostics -q ping >/dev/null 2>&1; then
  echo "OK    rabbitmq                 ping succeeded"
else
  echo "FAIL  rabbitmq                 ping failed"; fail=$((fail + 1))
fi

# The one-shot audit migration must have finished with exit code 0
code=$(docker inspect -f '{{.State.ExitCode}}' antifraud-local-audit-migrate-1 2>/dev/null || echo "missing")
if [[ "$code" == "0" ]]; then echo "OK    audit-migrate            exit code 0"
else echo "FAIL  audit-migrate            exit code: $code"; fail=$((fail + 1)); fi

# No container may be reported unhealthy
unhealthy=$(docker ps --filter health=unhealthy --format '{{.Names}}')
if [[ -z "$unhealthy" ]]; then echo "OK    health status            no unhealthy container"
else echo "FAIL  health status            unhealthy: $unhealthy"; fail=$((fail + 1)); fi

echo
if [[ "$fail" -eq 0 ]]; then echo "RESULT: stack healthy"; else echo "RESULT: $fail check(s) failed"; fi
exit "$fail"
