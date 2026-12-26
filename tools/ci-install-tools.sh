#!/usr/bin/env bash
# Usage: tools/ci-install-tools.sh <target-directory>
# Downloads the pinned CI tools (linux x86_64) and checks each archive against its sha256.
set -euo pipefail
dest="${1:?usage: tools/ci-install-tools.sh <target-directory>}"
mkdir -p "$dest"
dest="$(cd "$dest" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

fetch() { # url sha256 path-in-archive
  local archive="$tmp/${1##*/}"
  curl -fsSL --retry 3 -o "$archive" "$1"
  echo "$2  $archive" | sha256sum --check --quiet
  tar -xzf "$archive" -C "$tmp" "$3"
  install -m 755 "$tmp/$3" "$dest/${3##*/}"
}

fetch https://github.com/koalaman/shellcheck/releases/download/v0.12.0/shellcheck-v0.12.0.linux.x86_64.tar.gz \
  11b3672390576d2dc9d7172d52d51a90f917100b07e0f840a1a96bcc6bc9294e shellcheck-v0.12.0/shellcheck
fetch https://github.com/yannh/kubeconform/releases/download/v0.8.0/kubeconform-linux-amd64.tar.gz \
  9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883 kubeconform
fetch https://github.com/gitleaks/gitleaks/releases/download/v8.30.1/gitleaks_8.30.1_linux_x64.tar.gz \
  551f6fc83ea457d62a0d98237cbad105af8d557003051f41f3e7ca7b3f2470eb gitleaks
fetch https://github.com/aquasecurity/trivy/releases/download/v0.77.0/trivy_0.77.0_Linux-64bit.tar.gz \
  c9504e6ff8184b91e8e7266c84ad8538f76347f1e5488e07cb083855883cd9a6 trivy
echo "installed in $dest"
