#!/usr/bin/env bash
# check-tools.sh - verifies that every tool needed for the DevOps work is installed.
# Prints OK / MISSING per tool and exits with a non-zero code if something is missing.
set -u
missing=0

# check <binary> <command to print its version...>
check() {
  local name="$1"; shift
  if command -v "$name" >/dev/null 2>&1; then
    printf "OK       %-10s %s\n" "$name" "$("$@" 2>&1 | head -n1)"
  else
    printf "MISSING  %-10s\n" "$name"
    missing=$((missing + 1))
  fi
}

echo "== Environment"
if grep -qi microsoft /proc/version; then echo "OK       WSL detected"; else echo "WARNING  not running inside WSL"; fi
printf "INFO     systemd as PID 1: %s\n" "$(ps -p 1 -o comm= 2>/dev/null)"
printf "INFO     CPUs: %s | memory: %s MB\n" "$(nproc)" "$(free -m | awk '/Mem:/ {print $2}')"
echo
echo "== Tools"
check git       git --version
check jq        jq --version
check curl      curl --version
check wget      wget --version
check make      make --version
check gh        gh --version
check docker    docker --version
check kubectl   kubectl version --client
check k3d       k3d version
check helm      helm version --short
check k6        k6 version
check promtool  promtool --version
echo
echo "== Docker runtime"
if command -v docker >/dev/null 2>&1; then
  if docker compose version >/dev/null 2>&1; then
    echo "OK       docker compose: $(docker compose version --short 2>/dev/null)"
  else
    echo "MISSING  docker compose plugin"; missing=$((missing + 1))
  fi
  if docker info >/dev/null 2>&1; then
    echo "OK       docker daemon reachable"
  else
    echo "FAIL     docker daemon NOT reachable (start Docker Desktop, or check group membership)"
    missing=$((missing + 1))
  fi
fi
echo
if [[ "$missing" -eq 0 ]]; then echo "RESULT: all tools ready"; else echo "RESULT: $missing problem(s) to fix"; fi
exit "$missing"
