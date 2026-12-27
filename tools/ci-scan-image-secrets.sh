#!/usr/bin/env bash
# Usage: tools/ci-scan-image-secrets.sh <tools-directory> <image> ...
# Fails when an image holds a secret. Values are never printed.
#   trivy     the files of every layer, the image configuration (environment) and its history
#   gitleaks  the application directory /app, with the application jar and the project libraries opened
# <tools-directory> holds trivy and gitleaks (tools/ci-install-tools.sh).
set -euo pipefail
bin="${1:?usage: tools/ci-scan-image-secrets.sh <tools-directory> <image> ...}"
shift
[ $# -gt 0 ] || { echo "no image to scan" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
failed=0
for image in "$@"; do
  echo "== $image"
  # --offline-scan: without it trivy asks Maven about the jars and can be rate limited
  "$bin/trivy" image --scanners secret --image-config-scanners secret --offline-scan \
    --exit-code 1 --timeout 20m "$image" || failed=1

  dir="$(mktemp -d -p "$tmp")"
  id="$(docker create "$image")"
  docker cp "$id:/app/." "$dir"
  docker rm "$id" > /dev/null
  while IFS= read -r -d '' jar; do
    unzip -q "$jar" -d "$jar.d"
    while IFS= read -r -d '' library; do
      unzip -q "$library" -d "$library.d"
    done < <(find "$jar.d" -path '*/BOOT-INF/lib/fraud-*.jar' -print0)
  done < <(find "$dir" -maxdepth 1 -name '*.jar' -print0)
  "$bin/gitleaks" dir "$dir" --redact=100 --no-banner --verbose || failed=1
done
[ "$failed" -eq 0 ] || { echo "FAIL  a secret was found (or a scan failed), see above" >&2; exit 1; }
echo "OK    no secret found in $# image(s)"
