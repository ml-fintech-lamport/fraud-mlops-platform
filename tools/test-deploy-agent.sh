#!/usr/bin/env bash
# Usage: tools/test-deploy-agent.sh
# Offline tests of tools/deploy-agent.sh: fake docker, k3d, kubectl and curl, a local git repository as
# the remote. Reaches neither a cluster, a registry nor GitHub. Needs git, jq and flock.
# the conditions given to eval are single-quoted on purpose, and they read RC
# shellcheck disable=SC2016,SC2034
set -euo pipefail
AGENT="$(cd "$(dirname "$0")" && pwd)/deploy-agent.sh"
WORK="$(mktemp -d)"
trap 'rm -rf -- "${WORK:?}"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
OLD=1111111111111111111111111111111111111111
NEW=2222222222222222222222222222222222222222
SERVICES="audit-service auth-service customer-service notification-service ml-service
risk-management-service transaction-service api-gateway simulator-control"
FAILED=0

# $FAKE/images/SERVICE holds one line "container=image" for each container of the deployment
mkdir -p "$WORK/bin"
cat >"$WORK/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >>"$FAKE/calls"
[ "$1" = -n ] && shift 2
case "$1 $2" in
  "get deploy") cat "$FAKE/images/$3" ;;
  "set image")
    file="$FAKE/images/${3#deployment/}"
    for pair in "${@:4}"; do
      grep -q "^${pair%%=*}=" "$file" || { echo "error: unable to find container named \"${pair%%=*}\"" >&2; exit 1; }
      sed -i "s|^${pair%%=*}=.*|$pair|" "$file"
    done ;;
  "rollout status")
    name="${3#deployment/}"; images="$(cat "$FAKE/images/$name")"
    # NO_WAY_BACK: this service never becomes ready again once it has been changed
    if [[ "$name" == "${NO_WAY_BACK:-none}" ]] && grep -q "set image deployment/$name " "$FAKE/calls"; then
      [[ "$images" != *:1111111* ]] || exit 1
    fi
    [[ "$images" != *=localhost:1/* ]] && [[ "$images" != *"=${BROKEN:-none}"* ]] ;;
  "apply -f") cat >/dev/null ;;
  *) : ;;
esac
EOF
cat >"$WORK/bin/docker" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  ps) printf 'node-0 server\nnode-1 agent\nlb loadbalancer\n' ;;
  exec) for f in "$FAKE"/images/*; do s="${f##*/}"; echo "docker.io/fraud/$s ${NODE_TAG:-2222222}"; done ;;
  *) : ;;
esac
EOF
cat >"$WORK/bin/k3d" <<'EOF'
#!/usr/bin/env bash
[ "$1" != kubeconfig ] || echo "fake kubeconfig"
EOF
cat >"$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="${!#}"; for a in "$@"; do [[ "$a" != https://* ]] || url="$a"; done
echo "curl $url" >>"$FAKE/calls"
case "$url" in
  */compare/main...*) echo "{\"status\":\"${BACKEND_STATUS:-identical}\"}" ;;
  */compare/*) echo "{\"status\":\"${PIN_STATUS:-ahead}\",\"files\":[{\"filename\":\"${CHANGED_FILE:-services/a.java}\"}]}" ;;
  *) : ;;
esac
EOF
chmod +x "$WORK"/bin/*

setup() { # name
  FAKE="$WORK/$1"
  export FAKE DEPLOY_STATE="$WORK/$1/state" DEPLOY_REMOTE="file://$WORK/$1/origin.git"
  mkdir -p "$FAKE/images" "$FAKE/seed/tools" "$FAKE/seed/k8s/apps" "$FAKE/seed/k8s/scripts"
  : >"$FAKE/calls"
  for s in $SERVICES; do echo "$s=fraud/$s:1111111" >"$FAKE/images/$s"; done
  # two containers on the same image
  echo "metrics=fraud/ml-service:1111111" >>"$FAKE/images/ml-service"
  cp "$AGENT" "$FAKE/seed/tools/"
  echo 'image: fraud/audit-service:__BACKEND_TAG__' >"$FAKE/seed/k8s/apps/audit-migrate.yaml"
  printf '#!/bin/sh\nexit 0\n' >"$FAKE/seed/k8s/scripts/verify-apps.sh"
  printf '#!/bin/sh\necho "tests $BACKEND_TAG" >>"$FAKE/calls"\nexit ${TESTS_EXIT:-0}\n' \
    >"$FAKE/seed/k8s/scripts/integration-tests.sh"
  chmod +x "$FAKE"/seed/k8s/scripts/*
  git -C "$FAKE/seed" init -q -b main
  git -C "$FAKE/seed" add -A
  git -C "$FAKE/seed" update-index --add --cacheinfo "160000,$OLD,modules/backend"
  git -C "$FAKE/seed" commit -qm seed
  git clone -q --bare "$FAKE/seed" "$FAKE/origin.git"
  git clone -q "$FAKE/origin.git" "$FAKE/agent"
  git -C "$FAKE/seed" remote add origin "$FAKE/origin.git"
}
push() { git -C "$FAKE/seed" commit -qm change && git -C "$FAKE/seed" push -q origin HEAD:"${1:-main}"; }
bump() { git -C "$FAKE/seed" update-index --cacheinfo "160000,$NEW,modules/backend"; push "${1:-main}"; }
run() { OUT="$(PATH="$WORK/bin:$PATH" "$FAKE/agent/tools/deploy-agent.sh" "$@" 2>&1)" && RC=0 || RC=$?; }
check() { # label condition...
  local label="$1"; shift
  if "$@"; then echo "OK    $label"; else echo "FAIL  $label"; echo "$OUT"; FAILED=1; fi
}
all_on() { # tag: every container, and ml-service still has its two
  local s
  for s in $SERVICES; do ! grep -qv "=fraud/$s:$1\$" "$FAKE/images/$s" || return 1; done
  [ "$(wc -l <"$FAKE/images/ml-service")" -eq 2 ]
}
said() { grep -q -- "$1" <<<"$OUT"; }
untouched() { all_on 1111111 && ! grep -q 'set image' "$FAKE/calls"; }

setup same; run
check "same backend: nothing changes" untouched

setup good; bump; run
check "new backend: every service updated" all_on 2222222
check "new backend: tested with the new tag, exit 0" eval 'grep -q "tests 2222222" "$FAKE/calls" && [ $RC -eq 0 ]'

check "two containers on one image: changed in one call" \
  [ "$(grep -c 'set image deployment/ml-service ' "$FAKE/calls")" -eq 1 ]

setup half; bump; run; sed -i 's/^metrics=.*/metrics=fraud\/ml-service:1111111/' "$FAKE/images/ml-service"; run
check "only the second container is behind: updated" eval 'all_on 2222222 && ! said "already deployed"'

setup foreign; bump; echo "proxy=docker.io/library/proxy:1" >>"$FAKE/images/api-gateway"; run
check "container with another image: left alone" eval \
  '[ "$(paste -sd" " "$FAKE/images/api-gateway")" = "api-gateway=fraud/api-gateway:2222222 proxy=docker.io/library/proxy:1" ] && [ $RC -eq 0 ]'

setup unreadable; bump; echo "auth-service=elsewhere/auth:1" >"$FAKE/images/auth-service"; run
check "a service without its image: nothing changes" eval \
  'said "no container of auth-service" && ! grep -q "set image" "$FAKE/calls"'

setup dry; bump; run --check
check "--check: says it, changes nothing" eval 'said "would deploy backend 2222222" && untouched'

setup rollout; bump; BROKEN=fraud/ml-service:2222222 run
check "rollout failure: previous images back, exit 1" eval 'all_on 1111111 && [ $RC -eq 1 ]'
run
check "failed backend is not retried" said "already failed"

setup tests; bump; TESTS_EXIT=1 run
check "test failure: previous images back" eval 'all_on 1111111 && said "previous images restored"'

setup stuck; bump; NO_WAY_BACK=auth-service TESTS_EXIT=1 run
check "rollback failure is reported and kept" eval 'said "rollback failed" && [ -f "$DEPLOY_STATE/in-progress" ]'

setup crashed; mkdir -p "$DEPLOY_STATE"; 
echo "ml-service ml-service=fraud/ml-service:1111111 metrics=fraud/ml-service:1111111" >"$DEPLOY_STATE/in-progress"
sed -i 's/1111111/2222222/' "$FAKE/images/ml-service"; run
check "interrupted run: restored at the next start" all_on 1111111

setup code; echo 'echo owned' >"$FAKE/seed/k8s/scripts/verify-apps.sh"; git -C "$FAKE/seed" add k8s; bump; run
check "k8s/ changed on main: waits for a review" eval 'said "waiting for review" && said "apply by hand" && untouched'

setup pr; bump refs/pull/7/head; run
check "a pull request is never deployed" eval 'said "1111111 already deployed" && untouched'

setup fork; bump; BACKEND_STATUS=diverged run
check "backend commit not on its main: refused" eval 'said REFUSED && untouched'

setup fixtures; bump; CHANGED_FILE=scripts/fixtures/x.py run
check "fixtures changed: left to a manual deployment" eval 'said MANUAL && untouched'

setup migration; bump; CHANGED_FILE=services/x/src/main/resources/db/migration/V9__x.sql run
check "new migration: left to a manual deployment" eval 'said MANUAL && untouched'

setup outbox; bump; CHANGED_FILE=libraries/fraud-outbox/src/main/resources/outbox/schema.sql run
check "outbox schema changed: left to a manual deployment" eval 'said MANUAL && untouched'

setup databases; bump; CHANGED_FILE=infra/postgres/03-event-services.sql run
check "database init SQL changed: left to a manual deployment" eval 'said MANUAL && untouched'

setup broker; bump; CHANGED_FILE=infra/rabbitmq/rabbitmq.conf run
check "RabbitMQ settings changed: left to a manual deployment" eval 'said MANUAL && untouched'

setup secrets; bump; CHANGED_FILE=scripts/init_local_env.py run
check "Secret generator changed: left to a manual deployment" eval 'said MANUAL && untouched'

notified() { grep -c '/statuses/' "$FAKE/calls"; }
setup pending; bump; mkdir -p "$DEPLOY_STATE"; echo fake >"$DEPLOY_STATE/status-token"; export CHANGED_FILE=infra/x
run --check
check "manual deployment, --check: no notification" eval 'said MANUAL && [[ $(notified) -eq 0 ]]'
run; first="$OUT"; run
check "manual deployment: notified once, logged every time" eval \
  'grep -q "NOTIFY pending: backend 2222222 needs a manual" <<<"$first" && ! said NOTIFY && said MANUAL && [[ $(notified) -eq 1 ]]'
NEW=3333333333333333333333333333333333333333 bump; run
check "next backend to deploy by hand: notified again" eval 'said "NOTIFY pending: backend 3333333" && [[ $(notified) -eq 2 ]] && untouched'
unset CHANGED_FILE

setup outboxcode; bump; CHANGED_FILE=libraries/fraud-outbox/src/main/java/outbox/Relay.java run
check "outbox code without a schema change: deployed" all_on 2222222

setup backwards; bump; PIN_STATUS=behind run
check "pin moved backwards: left to a manual deployment" eval 'said MANUAL && untouched'

setup paused; bump; mkdir -p "$DEPLOY_STATE"; touch "$DEPLOY_STATE/pause"; run
check "paused: nothing changes" eval 'said "paused:" && untouched'
rm "$DEPLOY_STATE/pause"; run
check "pause removed: deployed" all_on 2222222

setup often; run --watch 299
check "--watch under 300 s: refused" eval 'said "at least 300" && [ $RC -eq 2 ]'

setup stops; git -C "$FAKE/agent" commit -q --allow-empty -m local; run --watch 300
check "a watching agent that stops says so" eval 'said "agent stopped" && [ $RC -eq 1 ]'

setup missing; bump; NODE_TAG=9999999 run
check "image missing on a node: nothing changes" untouched

setup dirty; echo '# edit' >>"$FAKE/agent/tools/deploy-agent.sh"; run
check "modified clone: refused" eval 'said "modified files" && [ $RC -eq 1 ]'

setup drill; run --drill
check "drill: broken image rolled back" eval 'said "drill passed" && all_on 1111111'

setup drillboth; run --drill ml-service
check "drill on two containers: both rolled back" eval \
  'said "drill passed" && all_on 1111111 && grep -q "ml-service=localhost:1/.* metrics=localhost:1/" "$FAKE/calls"'

if [ "$FAILED" -eq 0 ]; then echo "RESULT: all tests passed"; else echo "RESULT: FAILED"; exit 1; fi
