#!/usr/bin/env bash
# update-pr-template.sh
# Replaces .github/pull_request_template.md on main in every repository.
# Idempotent: a repository that already has the same content is skipped.
set -euo pipefail

ORG="${ORG:-ml-fintech-lamport}"
REPOS=(fraud-backend fraud-ml-research fraud-ml-serving fraud-mlops-platform fraud-frontend)
TARGET=".github/pull_request_template.md"
TEMPLATE="$(cd "$(dirname "$0")" && pwd)/templates/pull_request_template.md"

[[ -f "$TEMPLATE" ]] || { echo "ERROR: template not found: $TEMPLATE"; exit 1; }

for repo in "${REPOS[@]}"; do
  api="repos/$ORG/$repo/contents/$TARGET"
  sha=""
  current="$(gh api "$api" 2>/dev/null || true)"

  if [[ -n "$current" ]]; then
    sha="$(jq -r .sha <<<"$current")"
    old="$(jq -r .content <<<"$current" | base64 -d)"
    if [[ "$old" == "$(cat "$TEMPLATE")" ]]; then
      echo "SKIP   $repo (already up to date)"
      continue
    fi
  fi

  # The sha of the existing file is required by the API to update it
  if jq -n \
      --arg msg "docs: pull request template in English" \
      --arg content "$(base64 -w0 "$TEMPLATE")" \
      --arg sha "$sha" \
      '{message: $msg, content: $content, branch: "main"} + (if $sha != "" then {sha: $sha} else {} end)' \
    | gh api -X PUT "$api" --input - --jq '.commit.html_url' >/dev/null; then
    echo "UPDATED $repo"
  else
    echo "FAILED  $repo"
  fi
done
