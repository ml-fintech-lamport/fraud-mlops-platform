#!/usr/bin/env bash
# Local deployment agent with rollback (pull model: no CI runner and no inbound access on this machine).
#
# Usage: tools/deploy-agent.sh                    deploy the backend pinned by main, if it changed
#        tools/deploy-agent.sh --check            read-only: say what a run would do
#        tools/deploy-agent.sh --watch SECONDS    repeat every SECONDS (at least 300)
#        tools/deploy-agent.sh --drill [service]  deploy a broken image on purpose and roll it back
#
# Nothing in the repository starts this script. Run it from a DEDICATED clone, never a working copy.
#
# Trust: the checked-out commit of that clone is what you reviewed, and it is the only code that runs.
# The agent fetches main but never checks it out; from it, it reads one value, the commit of the
# backend submodule. When main changes k8s/, tools/, Makefile or .gitmodules, it deploys nothing until
# you have read the change and checked it out yourself. Pull request refs are never fetched.
#
# A deployment changes container images only (kubectl set image), after the audit migration Job. Every
# container that runs the image of the service changes with it; a container with another image is left alone.
# On any failure the previous images are restored. Only audit-service migrates in a Job: the other services
# with a database migrate when their new pod starts, so a rollback cannot undo a migration. A backend that
# changes a migration, or any file that is applied by hand, is therefore left to a manual deployment.
#
# Each deployment runs the integration tests, which WRITE DURABLE DATA (transactions, audit rows).
# To deploy nothing for a while (before a demo): touch $STATE/pause, and remove it to resume.
# STATE is ~/.local/state/fraud-deploy unless DEPLOY_STATE is set.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"

NS=fraud
CLUSTER=fraud
REMOTE="${DEPLOY_REMOTE:-https://github.com/ml-fintech-lamport/fraud-mlops-platform.git}"
API="https://api.github.com/repos/ml-fintech-lamport"
REGISTRY=ghcr.io/ml-fintech-lamport
STATE="${DEPLOY_STATE:-$HOME/.local/state/fraud-deploy}"
TIMEOUT="${DEPLOY_TIMEOUT:-180s}"
# in rollout order: audit first, the gateway after the services it routes to
SERVICES=(audit-service auth-service customer-service notification-service ml-service
  risk-management-service transaction-service api-gateway simulator-control)

MODE=deploy
WATCH=0
DRILL=customer-service
while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=check ;;
    --watch)
      # GitHub allows 60 anonymous API calls an hour and a round makes up to 2
      [[ "${2:-}" =~ ^[0-9]+$ ]] && [ "$2" -ge 300 ] || { echo "--watch needs a number of seconds, at least 300" >&2; exit 2; }
      WATCH="$2"; shift ;;
    --drill) MODE=drill; if [ -n "${2:-}" ]; then DRILL="$2"; shift; fi ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done
grep -qxF -- "$DRILL" < <(printf '%s\n' "${SERVICES[@]}") || { echo "unknown service: $DRILL" >&2; exit 2; }

fail() { echo "FAIL  $*" >&2; exit 1; }
log() { echo "$(date -u +%FT%TZ) $*"; }
k() { kubectl -n "$NS" "$@"; }

for tool in git docker k3d kubectl curl jq flock; do
  command -v "$tool" >/dev/null || fail "$tool not found"
done
[ -z "$(git status --porcelain --untracked-files=no)" ] || fail "modified files: use a dedicated clone, left untouched"

umask 077
mkdir -p "$STATE"
exec 9>"$STATE/lock"
flock -n 9 || { echo "another deployment is running"; exit 0; }

# A kubeconfig holding this cluster only: the agent cannot reach any other context of the user.
k3d kubeconfig get "$CLUSTER" >"$STATE/kubeconfig" || fail "cluster $CLUSTER not found"
export KUBECONFIG="$STATE/kubeconfig"

# Commit status "deploy/k3d", only if you created a token file for it. The agent never uses your gh login.
notify() { # state description [sha]
  log "NOTIFY $1: $2"
  [ -n "${3:-}" ] && [ -f "$STATE/status-token" ] || return 0
  printf 'Authorization: Bearer %s\n' "$(<"$STATE/status-token")" \
    | curl -fsS -m 20 -H @- -o /dev/null "$API/fraud-mlops-platform/statuses/$3" \
      -d "$(jq -n --arg s "$1" --arg d "$2" '{state:$s, description:$d, context:"deploy/k3d"}')" \
    || log "WARN  could not write the commit status"
}

# One line "container=image" for each container of the deployment that runs the image of the service.
images_of() { # service
  local all
  all="$(k get deploy "$1" -o jsonpath='{range .spec.template.spec.containers[*]}{.name}={.image}{"\n"}{end}')" || return 1
  grep -E "^[^=]+=fraud/$1:" <<<"$all" || { log "no container of $1 runs fraud/$1" >&2; return 1; }
}

all_ready() {
  local s
  for s in "${SERVICES[@]}"; do
    k rollout status "deployment/$s" --timeout=10s >/dev/null 2>&1 || { log "$s is not ready"; return 1; }
  done
}

set_images() { # service image, for the containers listed in "previous" by the caller
  local entry targets=()
  for entry in "${previous[@]}"; do targets+=("${entry%%=*}=$2"); done
  # one call, so one rollout: the containers of a pod never run two versions
  k set image "deployment/$1" "${targets[@]}" >/dev/null && k rollout status "deployment/$1" --timeout="$TIMEOUT"
}

# $STATE/in-progress lists "service container=previous-image ..."; it exists only while a change is not yet
# proven good.
ROLLBACK_TRIED=0
rollback() {
  local s images status=0
  [ -f "$STATE/in-progress" ] || return 0
  ROLLBACK_TRIED=1
  # first put every previous image back, then wait: one stuck service must not delay the others
  while read -r s images; do
    log "ROLLBACK $s -> $images"
    # shellcheck disable=SC2086 # one argument for each container
    k set image "deployment/$s" $images >/dev/null || status=1
  done <"$STATE/in-progress"
  while read -r s images; do
    k rollout status "deployment/$s" --timeout="$TIMEOUT" || status=1
  done <"$STATE/in-progress"
  [ "$status" -ne 0 ] || { rm -f "$STATE/in-progress"; ROLLBACK_TRIED=0; }
  return "$status"
}

# shellcheck disable=SC2329 # called by the trap below
on_exit() {
  local code=$?
  if [ -f "$STATE/in-progress" ] && [ "$ROLLBACK_TRIED" -eq 0 ]; then
    log "interrupted during a change"
    rollback || log "ROLLBACK FAILED: act by hand, see $STATE/in-progress"
  fi
  # a watching agent that dies must say so (130: stopped by you)
  if [ "$WATCH" -gt 0 ] && [ "$code" -ne 0 ] && [ "$code" -ne 130 ]; then
    notify error "the deployment agent stopped (exit $code): nothing is watched any more" "${LAST_MAIN:-}"
  fi
}
trap on_exit EXIT
trap 'exit 130' INT TERM

migrate() { # tag
  k delete job audit-migrate --ignore-not-found --wait=true >/dev/null || return 1
  sed "s/__BACKEND_TAG__/$1/g" "$ROOT/k8s/apps/audit-migrate.yaml" | kubectl apply -f - >/dev/null || return 1
  k wait --for=condition=complete job/audit-migrate --timeout=240s
}

load_images() { # tag
  local s node listed nodes images=()
  for s in "${SERVICES[@]}"; do
    docker pull -q "$REGISTRY/fraud/$s:$1" >/dev/null || return 1
    docker tag "$REGISTRY/fraud/$s:$1" "fraud/$s:$1" || return 1
    images+=("fraud/$s:$1")
  done
  k3d image import "${images[@]}" -c "$CLUSTER" >"$STATE/import.log" 2>&1 || log "WARN  k3d image import failed"
  # the import can report success and still miss a node: ask every node
  nodes="$(docker ps --filter "label=k3d.cluster=$CLUSTER" --format '{{.Names}} {{.Label "k3d.role"}}' \
    | awk '$2=="server" || $2=="agent" {print $1}')"
  [ -n "$nodes" ] || return 1
  for node in $nodes; do
    listed="$(docker exec "$node" crictl images | awk '{print $1 ":" $2}')" || return 1
    for s in "${SERVICES[@]}"; do
      grep -qxF "docker.io/fraud/$s:$1" <<<"$listed" || { log "$node lacks fraud/$s:$1"; return 1; }
    done
  done
}

checks() { # tag
  "$ROOT/k8s/scripts/verify-apps.sh" "${SERVICES[@]}" frontend \
    && BACKEND_TAG="$1" "$ROOT/k8s/scripts/integration-tests.sh" --confirm
}

apply_release() { # tag
  local s list previous
  migrate "$1" || return 1
  for s in "${SERVICES[@]}"; do
    list="$(images_of "$s")" || return 1
    mapfile -t previous <<<"$list"
    echo "$s ${previous[*]}" >>"$STATE/in-progress" || return 1 # recorded before the change
    set_images "$s" "fraud/$s:$1" || return 1
  done
  checks "$1"
}

drill() {
  all_ready || fail "the cluster is not healthy: no drill"
  local list previous
  list="$(images_of "$DRILL")" || fail "cannot read the images of $DRILL"
  mapfile -t previous <<<"$list"
  echo "$DRILL ${previous[*]}" >"$STATE/in-progress"
  log "drill: $DRILL gets an image that cannot be pulled (the old pods keep serving)"
  # a registry that does not exist, so that nothing foreign can ever be pulled
  if TIMEOUT=60s set_images "$DRILL" "localhost:1/drill:missing"; then
    fail "the broken image was reported ready"
  fi
  rollback || fail "ROLLBACK FAILED: act by hand"
  [ "$(images_of "$DRILL")" = "$list" ] || fail "$DRILL does not run ${previous[*]}"
  "$ROOT/k8s/scripts/verify-apps.sh" "$DRILL" || fail "$DRILL unhealthy after the drill"
  log "RESULT: drill passed, $DRILL is back on ${previous[*]}"
}

deploy_once() {
  local main sha tag deployed status compare direction files s list changed=0

  if [ -f "$STATE/in-progress" ]; then
    log "a previous run stopped during a change"
    rollback || fail "ROLLBACK FAILED: act by hand, see $STATE/in-progress"
  fi

  git -c protocol.allow=never -c protocol.https.allow=always -c protocol.file.allow=always \
    fetch -q --no-tags --no-recurse-submodules "$REMOTE" +refs/heads/main:refs/remotes/agent/main \
    || { log "cannot fetch main"; return 0; }
  main="$(git rev-parse refs/remotes/agent/main)"
  LAST_MAIN="$main"
  git merge-base --is-ancestor HEAD "$main" || fail "the reviewed commit is not on main"
  if ! git diff --quiet HEAD "$main" -- k8s tools Makefile .gitmodules; then
    [ "$MODE" = check ] || [ "$(cat "$STATE/waiting" 2>/dev/null)" = "$main" ] \
      || { notify pending "waiting for review: k8s/ or tools/ changed on main" "$main"; echo "$main" >"$STATE/waiting"; }
    log "review it, apply by hand what changed in k8s/, then check it out: git diff HEAD $main -- k8s tools Makefile .gitmodules"
    return 0
  fi

  sha="$(git ls-tree "$main" modules/backend | awk '$2=="commit" {print $3}')"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || fail "no backend commit on main"
  tag="${sha:0:7}"
  for s in "${SERVICES[@]}"; do
    list="$(images_of "$s")" || { log "cannot read the images of $s: nothing changed"; return 0; }
    ! grep -qv "=fraud/$s:$tag\$" <<<"$list" || changed=1
  done
  [ "$changed" -eq 1 ] || { log "backend $tag already deployed"; return 0; }
  [ "$MODE" = check ] || [ ! -f "$STATE/pause" ] \
    || { log "paused: backend $tag waits until $STATE/pause is removed"; return 0; }
  [ "$(cat "$STATE/failed" 2>/dev/null)" != "$tag" ] \
    || { log "backend $tag already failed: fix it on main, or remove $STATE/failed to retry"; return 0; }

  # the pinned commit must have been merged into the backend, not merely exist on a branch or a fork
  status="$(curl -fsS -m 30 "$API/fraud-backend/compare/main...$sha" | jq -r .status)" \
    || { log "cannot ask GitHub about $tag"; return 0; }
  case "$status" in
    identical | behind) ;;
    *) log "REFUSED: backend $tag is not on the main branch of fraud-backend ($status)"; return 0 ;;
  esac
  # Left to a manual deployment:
  # - scripts/fixtures: ConfigMaps are built from them and are not updated here
  # - db/migration: a migration runs at the start of the new pod (audit: in its Job), so a rollback cannot undo it
  # - outbox/schema.sql: reference only, each producer copies it into its own migration (caught as a precaution)
  # - infra/: databases, roles and RabbitMQ settings, applied by apply-data-layer.sh and never here
  # - scripts/init_local_env.py: generates what make-secrets.sh puts in the Secrets (RabbitMQ rights, JWT)
  # - a pin that moves backwards: the list of changed files then says nothing about any of them
  deployed="$(images_of api-gateway)" || { log "cannot read the images of api-gateway"; return 0; }
  deployed="${deployed##*:}"
  compare="$(curl -fsS -m 30 "$API/fraud-backend/compare/$deployed...$sha")" \
    && direction="$(jq -r .status <<<"$compare")" && files="$(jq -r '.files[].filename' <<<"$compare")" \
    || { log "cannot list what $tag changes"; return 0; }
  if [[ "$direction" != ahead && "$direction" != identical ]] || [ "$(grep -c . <<<"$files")" -ge 300 ] \
    || grep -qE '^scripts/(fixtures/|init_local_env\.py$)|^infra/|/db/migration/|/outbox/schema\.sql$' <<<"$files"; then
    log "MANUAL: backend $tag changes a migration or files applied by hand, goes backwards, or is too large to tell: deploy by hand (README.md)"
    # once per tag: the log line comes back at every round, the notification must not
    [[ "$MODE" == check || "$(cat "$STATE/manual" 2>/dev/null)" == "$tag" ]] \
      || { notify pending "backend $tag needs a manual deployment, see README.md" "$main"; echo "$tag" >"$STATE/manual"; }
    return 0
  fi

  [ "$MODE" != check ] || { log "would deploy backend $tag (now $deployed)"; return 0; }
  all_ready || { log "the cluster is not healthy: nothing changed"; return 0; }
  load_images "$tag" || { log "images $tag not available on every node: nothing changed"; return 0; }

  notify pending "deploying backend $tag" "$main"
  : >"$STATE/in-progress"
  if apply_release "$tag"; then
    rm -f "$STATE/in-progress"
    notify success "backend $tag deployed and tested" "$main"
    return 0
  fi
  echo "$tag" >"$STATE/failed"
  if rollback; then
    notify failure "deployment of $tag failed, previous images restored" "$main"
  else
    notify error "deployment of $tag failed AND rollback failed: act by hand" "$main"
  fi
  return 1
}

if [ "$MODE" = drill ]; then
  drill
  exit 0
fi
result=0
deploy_once || result=1
while [ "$WATCH" -gt 0 ]; do
  sleep "$WATCH"
  deploy_once || result=1
done
exit "$result"
