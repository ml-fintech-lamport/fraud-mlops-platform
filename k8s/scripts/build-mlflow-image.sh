#!/usr/bin/env bash
# Builds the MLflow server image locally and imports it into the k3d cluster (no registry needed yet).
set -euo pipefail
cd "$(dirname "$0")/../.."
IMG="mlflow-server:3.18.0"
CLUSTER="${K3D_CLUSTER:-fraud}"

command -v docker >/dev/null || { echo "docker not found"; exit 1; }
command -v k3d >/dev/null || { echo "k3d not found"; exit 1; }
docker info >/dev/null 2>&1 || { echo "docker daemon not reachable (start Docker Desktop)"; exit 1; }

echo "== docker build $IMG"
docker build -t "$IMG" k8s/images/mlflow
echo "== image user (must be uid 10001)"
docker run --rm --entrypoint id "$IMG" -u
echo "== k3d image import (all nodes of cluster $CLUSTER)"
k3d image import "$IMG" -c "$CLUSTER"
echo "BUILD OK: $IMG"
