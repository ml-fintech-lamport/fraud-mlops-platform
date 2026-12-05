#!/usr/bin/env bash
# inventory-backend.sh <path to a clone of the backend repository>
# Lists compose files, Dockerfiles, services and variable NAMES (never values).
set -euo pipefail
R="${1:?usage: inventory-backend.sh <path-to-repo>}"
cd "$R"

echo "== Top-level"; ls -1
echo; echo "== Compose files"
git ls-files | grep -Ei '(^|/)(docker-)?compose[^/]*\.ya?ml$' || echo "none"
echo; echo "== Dockerfiles"
git ls-files | grep -E '(^|/)Dockerfile[^/]*$' || echo "none"
echo; echo "== Services declared in each compose file"
for f in $(git ls-files | grep -Ei '(^|/)(docker-)?compose[^/]*\.ya?ml$' || true); do
  echo "-- $f"
  grep -E '^  [a-zA-Z0-9_-]+:\s*$' "$f" || true
done
echo; echo "== Variable names in .env.example files (values hidden)"
for f in $(git ls-files | grep -E '(^|/)\.env\.example$' || true); do
  echo "-- $f"; grep -Ev '^\s*(#|$)' "$f" | cut -d= -f1
done
echo; echo "== Tracked files that must NOT be in a public repository"
git ls-files | grep -Ei '(^|/)\.env$|\.pem$|\.key$' || echo "none tracked"
echo; echo "== Documentation files"
git ls-files | grep -Ei '^docs/|\.md$' | head -n 40
