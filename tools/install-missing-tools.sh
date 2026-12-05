#!/usr/bin/env bash
# install-missing-tools.sh
# Installs k3d, helm, k6 and promtool only if they are missing. Safe to re-run.
set -euo pipefail

ARCH=$(dpkg --print-architecture)
have() { command -v "$1" >/dev/null 2>&1; }

# download_release <repo> <name pattern>: downloads and unpacks a GitHub release
# into a fresh temporary directory, then prints that directory.
download_release() {
  local repo="$1" pattern="$2" dir
  dir=$(mktemp -d)
  ( cd "$dir" && gh release download -R "$repo" -p "$pattern" >/dev/null && tar xzf ./*.tar.gz )
  echo "$dir"
}

if have k3d; then echo "k3d: already installed"; else
  echo ">> Installing k3d"
  curl -fsSL https://raw.githubusercontent.com/k3d-io/k3d/main/install.sh | bash
fi

if have helm; then echo "helm: already installed"; else
  echo ">> Installing helm (v3 script)"
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
fi

if have k6; then echo "k6: already installed"; else
  echo ">> Installing k6"
  dir=$(download_release grafana/k6 "*linux-${ARCH}.tar.gz")
  sudo install -m 0755 "$dir"/k6-*/k6 /usr/local/bin/k6
  rm -rf "$dir"
fi

if have promtool; then echo "promtool: already installed"; else
  echo ">> Installing promtool"
  dir=$(download_release prometheus/prometheus "*linux-${ARCH}.tar.gz")
  sudo install -m 0755 "$dir"/prometheus-*/promtool /usr/local/bin/promtool
  rm -rf "$dir"
fi
echo ">> Done."
