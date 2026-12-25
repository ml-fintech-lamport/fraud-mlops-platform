#!/usr/bin/env bash
# Build the backend application images from the pinned backend submodule (modules/backend).
#
# Usage: k8s/scripts/build-backend-images.sh [--import] [--force] [service ...]
#        k8s/scripts/build-backend-images.sh --verify
#   --import   also load the images (then, separately, the frontend image) into the k3d cluster
#   --verify   read-only: check the images on every k3d node, build and import nothing
#   --force    rebuild even when the image already exists locally
#   service    build only these services (default: all)
#
# Images are tagged fraud/<service>:<backend commit>, never :latest.
# Builds run one after the other (each one is a Maven build) and are logged to
# $LOG_DIR/build-<service>.log. Nothing secret is printed.
#
# "k3d image import" can report success while ctr failed on the nodes, so its output and
# exit code are never used as a verdict: every node is asked with crictl. The script exits
# non-zero unless every node holds all the backend images (and the frontend image).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKEND="$ROOT/modules/backend"
LOG_DIR="${LOG_DIR:-$HOME/work/logs}"
K3D_CLUSTER="${K3D_CLUSTER:-fraud}"
FRONTEND_IMAGE="${FRONTEND_IMAGE:-ghcr.io/ml-fintech-lamport/fraud-frontend:0.1.0}"

DO_IMPORT=0
DO_VERIFY=0
FORCE=0
WANTED=()
for arg in "$@"; do
  case "$arg" in
    --import) DO_IMPORT=1 ;;
    --verify) DO_VERIFY=1 ;;
    --force) FORCE=1 ;;
    -*) echo "unknown option: $arg"; exit 2 ;;
    *) WANTED+=("$arg") ;;
  esac
done

fail() { echo "FAIL  $*" >&2; exit 1; }

if [ ! -d "$BACKEND/backend_FinTech" ]; then
  fail "backend submodule not found at $BACKEND (run: git submodule update --init)"
fi
SHA="$(git -C "$BACKEND" rev-parse --short HEAD)"
mkdir -p "$LOG_DIR"

# name | build context (relative to the backend) | Dockerfile (relative to the backend)
# These are the contexts and Dockerfiles used by the backend's own compose.yaml.
SERVICES=(
  "transaction-service|.|services/transaction-service/Dockerfile"
  "risk-management-service|.|services/risk-management-service/Dockerfile"
  "auth-service|.|backend_FinTech/auth-service/Dockerfile"
  "customer-service|.|backend_FinTech/customer-service/Dockerfile"
  "audit-service|.|backend_FinTech/audit-service/Dockerfile"
  "notification-service|.|backend_FinTech/notification-service/Dockerfile"
  "api-gateway|backend_FinTech/api-gateway|backend_FinTech/api-gateway/Dockerfile"
  "ml-service|.|services/ml-service/Dockerfile"
  "simulator-control|.|services/simulator-control/Dockerfile"
)

# Server and agent containers of the cluster (the load balancer runs no kubelet).
cluster_nodes() {
  local role
  for role in server agent; do
    docker ps --filter "label=k3d.cluster=$K3D_CLUSTER" --filter "label=k3d.role=$role" --format '{{.Names}}'
  done
}

# Prints "repository:tag" for every image known to the node's container runtime.
node_images() {
  docker exec "$1" crictl images | awk 'NR>1 {print $1 ":" $2}'
}

# Name under which containerd lists an image: Docker Hub names get the docker.io/ prefix.
node_ref() {
  case "${1%%/*}" in
    *.*) echo "$1" ;;
    *) echo "docker.io/$1" ;;
  esac
}

# check_nodes <image> ...: every node must hold every listed image.
check_nodes() {
  local nodes node listed image found missing status=0
  nodes="$(cluster_nodes)" || fail "cannot list the nodes of cluster $K3D_CLUSTER"
  [ -n "$nodes" ] || fail "no running node found for cluster $K3D_CLUSTER"
  for node in $nodes; do
    if ! listed="$(node_images "$node")"; then
      echo "FAIL  $node: crictl images failed" >&2
      status=1
      continue
    fi
    found=0
    missing=()
    for image in "$@"; do
      if grep -qxF "$(node_ref "$image")" <<<"$listed"; then
        found=$((found + 1))
      else
        missing+=("$image")
      fi
    done
    if [ "$found" -eq "$#" ]; then
      echo "OK    $node: $found/$# image(s)"
    else
      echo "FAIL  $node: $found/$# image(s), missing: ${missing[*]}" >&2
      status=1
    fi
  done
  return "$status"
}

ALL_IMAGES=()
for entry in "${SERVICES[@]}"; do
  ALL_IMAGES+=("fraud/${entry%%|*}:$SHA")
done

if [ "$DO_VERIFY" -eq 1 ]; then
  rc=0
  echo "== backend images (expected on each node: ${#ALL_IMAGES[@]}, tag $SHA)"
  check_nodes "${ALL_IMAGES[@]}" || rc=1
  echo "== frontend image"
  check_nodes "$FRONTEND_IMAGE" || rc=1
  if [ "$rc" -eq 0 ]; then echo "RESULT: images present"; else echo "RESULT: FAILED"; fi
  exit "$rc"
fi

wanted() {
  [ "${#WANTED[@]}" -eq 0 ] && return 0
  local w
  for w in "${WANTED[@]}"; do [ "$w" = "$1" ] && return 0; done
  return 1
}

# Refuse a mistyped service name instead of silently doing nothing.
for w in "${WANTED[@]}"; do
  printf '%s\n' "${SERVICES[@]}" | grep "^$w|" >/dev/null || fail "unknown service: $w"
done

# A build context of "." sends the whole backend folder to Docker, including .secrets and .env.
if ! grep -qs '\.secrets' "$BACKEND/.dockerignore"; then
  echo "WARN  $BACKEND/.dockerignore does not exclude .secrets: the build context contains private keys."
  echo "      They stay on this machine (only the build stage can see them), but tell the backend team."
fi

BUILT=()
for entry in "${SERVICES[@]}"; do
  IFS='|' read -r name ctx dockerfile <<<"$entry"
  wanted "$name" || continue
  image="fraud/$name:$SHA"
  log="$LOG_DIR/build-$name.log"

  if [ "$FORCE" -eq 0 ] && docker image inspect "$image" >/dev/null 2>&1; then
    echo "SKIP  $image (already built, use --force to rebuild)"
  else
    echo "BUILD $image  (log: $log)"
    start=$(date +%s)
    if ! docker build --progress=plain -f "$BACKEND/$dockerfile" -t "$image" "$BACKEND/$ctx" >"$log" 2>&1; then
      echo "FAIL  build of $name failed, last lines of the log:"
      tail -25 "$log"
      exit 1
    fi
    echo "OK    $image built in $(( $(date +%s) - start ))s"
  fi

  # Kubernetes needs a numeric uid to enforce runAsNonRoot: resolve the image's real user.
  uid="$(docker run --rm --entrypoint id "$image" -u 2>/dev/null || true)"
  if [ -z "$uid" ]; then
    echo "WARN  $name: could not resolve the uid of the image user"
  elif [ "$uid" = "0" ]; then
    fail "$name runs as root (uid 0)"
  else
    echo "      $name runs as uid $uid"
  fi
  BUILT+=("$image")
done

if [ "$DO_IMPORT" -eq 0 ]; then
  echo
  echo "BUILD DONE: ${#BUILT[@]} image(s), tag $SHA (local Docker only, nothing imported)"
  exit 0
fi

# Backend first, on its own: a broken frontend tarball must not take the other images with it.
import_log="$LOG_DIR/import-backend.log"
echo "== k3d image import of ${#BUILT[@]} backend image(s) into $K3D_CLUSTER  (log: $import_log)"
k3d image import "${BUILT[@]}" -c "$K3D_CLUSTER" >"$import_log" 2>&1 \
  || echo "WARN  k3d image import returned an error, see $import_log"
check_nodes "${ALL_IMAGES[@]}" || fail "backend images missing on at least one node (log: $import_log)"

frontend_log="$LOG_DIR/import-frontend.log"
echo "== k3d image import of $FRONTEND_IMAGE  (log: $frontend_log)"
if ! docker image inspect "$FRONTEND_IMAGE" >/dev/null 2>&1; then
  docker pull "$FRONTEND_IMAGE" >"$frontend_log" 2>&1 \
    || fail "cannot pull $FRONTEND_IMAGE (backend images are in place; log: $frontend_log)"
fi
# The pulled image keeps its multi-platform index, but only the local platform has content:
# importing by name fails on the missing manifest. Export that one platform and import the file.
platform="$(docker version --format '{{.Server.Os}}/{{.Server.Arch}}')"
archive_dir="$(mktemp -d)"
trap 'rm -rf "$archive_dir"' EXIT
docker save --platform "$platform" -o "$archive_dir/frontend.tar" "$FRONTEND_IMAGE" >"$frontend_log" 2>&1 \
  || fail "cannot export $FRONTEND_IMAGE for $platform (log: $frontend_log)"
k3d image import "$archive_dir/frontend.tar" -c "$K3D_CLUSTER" >>"$frontend_log" 2>&1 \
  || echo "WARN  k3d image import returned an error, see $frontend_log"
check_nodes "$FRONTEND_IMAGE" \
  || fail "frontend image missing on at least one node (backend images are in place; log: $frontend_log)"

echo
echo "IMAGES OK: ${#ALL_IMAGES[@]} backend image(s) tag $SHA and the frontend image on every node"
