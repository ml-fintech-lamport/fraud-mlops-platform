#!/usr/bin/env bash
# merge-prs.sh [--execute] [--method squash|merge|rebase] [repo ...]
# Lists open pull requests and merges only the ones that are approved and clean.
# Default is a dry run: nothing is merged unless --execute is given.
set -euo pipefail

ORG="${ORG:-ml-fintech-lamport}"
METHOD="squash"
EXECUTE=0
REPOS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --execute) EXECUTE=1 ;;
    --method)  METHOD="$2"; shift ;;
    *)         REPOS+=("$1") ;;
  esac
  shift
done
[[ ${#REPOS[@]} -gt 0 ]] || REPOS=(fraud-backend fraud-ml-research fraud-ml-serving fraud-mlops-platform fraud-frontend)
[[ "$METHOD" =~ ^(squash|merge|rebase)$ ]] || { echo "ERROR: invalid --method '$METHOD'"; exit 1; }

[[ "$EXECUTE" -eq 1 ]] && echo "MODE: execute ($METHOD)" || echo "MODE: dry run (add --execute to merge)"

for repo in "${REPOS[@]}"; do
  echo
  echo "== $repo"
  # Empty values are replaced by a placeholder so that "read" does not shift columns
  rows="$(gh pr list -R "$ORG/$repo" --state open --limit 50 \
    --json number,isDraft,reviewDecision,mergeStateStatus,baseRefName,author,title \
    --jq '.[] | [.number, .isDraft, (.reviewDecision // "NONE"), (.mergeStateStatus // "UNKNOWN"), .baseRefName, .author.login, .title] | @tsv')"

  if [[ -z "$rows" ]]; then echo "   no open pull request"; continue; fi

  while IFS=$'\t' read -r num draft decision state base author title; do
    if [[ "$draft" == "false" && "$base" == "main" && "$decision" == "APPROVED" && "$state" == "CLEAN" ]]; then
      if [[ "$EXECUTE" -eq 1 ]]; then
        if gh pr merge "$num" -R "$ORG/$repo" "--$METHOD" --delete-branch >/dev/null; then
          echo "   MERGED  #$num ($author) $title"
        else
          echo "   FAILED  #$num ($author) $title"
        fi
      else
        echo "   READY   #$num ($author) $title"
      fi
    else
      echo "   SKIP    #$num ($author) review=$decision state=$state draft=$draft base=$base  $title"
    fi
  done <<<"$rows"
done
