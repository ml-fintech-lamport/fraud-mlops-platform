#!/usr/bin/env bash
# Usage: tools/ci-checks.sh [shellcheck|bash-syntax|python-syntax|manifests|secrets]...
# Static checks of the tracked files of this repository (submodules excluded); all of them by default.
# Needs shellcheck, kubeconform and gitleaks on PATH (see tools/ci-install-tools.sh).
set -euo pipefail
cd "$(dirname "$0")/.."
KUBERNETES_VERSION=1.35.5 # the k3s version of the k3d cluster

list() { git ls-files -z -- "$@"; }

check_shellcheck() { list '*.sh' | xargs -0 -r shellcheck --; }

check_bash_syntax() {
  local file status=0
  while IFS= read -r -d '' file; do bash -n "$file" || status=1; done < <(list '*.sh')
  return "$status"
}

check_python_syntax() {
  list '*.py' | xargs -0 -r python3 -I -c '
import ast, sys
failed = 0
for path in sys.argv[1:]:
    try:
        with open(path, "rb") as source:
            ast.parse(source.read(), path)
    except SyntaxError as error:
        print(f"{path}:{error.lineno}: {error.msg}")
        failed = 1
sys.exit(failed)
'
}

# k3d-fraud.yaml is a k3d configuration, not a Kubernetes object.
# apply-data-layer.sh writes the image uid/gid into __PG_*__ and __RMQ_*__ before applying: a number
# stands in for them here, otherwise the schema rejects the placeholder strings.
check_manifests() (
  rendered="$(mktemp -d)"
  trap 'rm -rf "$rendered"' EXIT
  while IFS= read -r -d '' file; do
    mkdir -p "$rendered/$(dirname "$file")"
    sed -E 's/__(PG|RMQ)_(UID|GID)__/999/g' "$file" >"$rendered/$file"
  done < <(list 'k8s/*.yaml' ':!k8s/cluster/k3d-fraud.yaml')
  cd "$rendered"
  run_kubeconform
)

# The schemas are downloaded from GitHub. A failed download is tried again, the cache keeping those
# already fetched; any other failure is final. Nothing is skipped: a schema still missing fails.
run_kubeconform() {
  local cache="${KUBECONFORM_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/kubeconform}" output attempt
  mkdir -p "$cache"
  for attempt in 1 2 3 4; do
    if output="$(kubeconform -strict -summary -cache "$cache" -kubernetes-version "$KUBERNETES_VERSION" k8s 2>&1)"; then
      echo "$output"
      return 0
    fi
    echo "$output"
    grep -q 'failed downloading schema' <<<"$output" || return 1
    [ "$attempt" -eq 4 ] || { echo "schema download failed (attempt $attempt of 4)"; sleep $((attempt * ${KUBECONFORM_RETRY_DELAY:-15})); }
  done
  return 1
}

# whole history; values are redacted because the log of a public repository is public
check_secrets() { gitleaks git --no-banner --redact=100 --verbose .; }

checks=("$@")
[ "${#checks[@]}" -gt 0 ] || checks=(shellcheck bash-syntax python-syntax manifests secrets)
failed=()
for check in "${checks[@]}"; do
  function="check_${check//-/_}"
  declare -F "$function" >/dev/null || { echo "unknown check: $check" >&2; exit 2; }
  echo "=== $check"
  if "$function"; then echo "OK    $check"; else echo "FAIL  $check"; failed+=("$check"); fi
done
if [ "${#failed[@]}" -gt 0 ]; then echo "RESULT: failed: ${failed[*]}"; exit 1; fi
echo "RESULT: all checks passed"
