#!/usr/bin/env bash
# protect-branches.sh
# Enables protection on main for every repository: pull request + one approval
# from a code owner, stale approvals dismissed, conversations resolved,
# no force-push, no deletion. Safe to re-run.
# Required status checks (CI) are added in Phase 10.
set -euo pipefail

ORG="${ORG:?set ORG, e.g. export ORG=ml-fintech-lamport}"
REPOS=(fraud-backend fraud-ml-research fraud-ml-serving fraud-mlops-platform fraud-frontend)

for repo in "${REPOS[@]}"; do
  echo ">> $repo"
  gh api -X PUT "repos/$ORG/$repo/branches/main/protection" --input - >/dev/null <<'JSON'
{
  "required_status_checks": null,
  "enforce_admins": false,
  "required_pull_request_reviews": {
    "required_approving_review_count": 1,
    "require_code_owner_reviews": true,
    "dismiss_stale_reviews": true
  },
  "restrictions": null,
  "required_conversation_resolution": true,
  "allow_force_pushes": false,
  "allow_deletions": false
}
JSON
  echo "   protected: main"
done
echo ">> Done."

