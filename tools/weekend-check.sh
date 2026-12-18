#!/usr/bin/env bash
# weekend-check.sh - read-only status of the items marked "to confirm" in HANDOFF v4.
# Usage: export ORG=ml-fintech-lamport; tools/weekend-check.sh 2>&1 | tee ~/work/logs/weekend-check.log
set -uo pipefail
: "${ORG:?ORG is not exported - run: export ORG=ml-fintech-lamport}"

REPOS=(fraud-backend fraud-ml-research fraud-ml-serving fraud-mlops-platform fraud-frontend)
hr() { printf '\n==== %s ====\n' "$1"; }

hr "1. Teams (team-datascience must be gone, team-ml-engineer must exist)"
gh api --paginate "orgs/$ORG/teams" --jq '.[].slug' | sort

hr "2. Memberships (expected: Alaa and Abdo = active)"
for pair in team-ml-engineer:Alaa-Korchi team-mlops:abdo-maski04; do
  team="${pair%%:*}"; user="${pair##*:}"
  state="$(gh api "orgs/$ORG/teams/$team/memberships/$user" --jq .state 2>/dev/null || echo "not-a-member-or-invitation-expired")"
  printf '%-18s %-14s %s\n' "$team" "$user" "$state"
done

hr "3. Pending organisation invitations"
gh api "orgs/$ORG/invitations" \
  --jq '.[] | "\(.login // .email)\tcreated=\(.created_at)\tfailed=\(.failed_at // "-")"' 2>&1 || true

hr "4. CODEOWNERS: file present? errors count (0 errors does NOT prove the file exists)"
for r in "${REPOS[@]}"; do
  found="none"
  for p in CODEOWNERS .github/CODEOWNERS docs/CODEOWNERS; do
    if gh api "repos/$ORG/$r/contents/$p" --jq .path >/dev/null 2>&1; then found="$p"; break; fi
  done
  errs="$(gh api "repos/$ORG/$r/codeowners/errors" --jq '.errors | length' 2>/dev/null || echo "n/a")"
  printf '%-24s file=%-20s errors=%s\n' "$r" "$found" "$errs"
done

hr "5. Repos: last commit, branch protection, PRs"
for r in "${REPOS[@]}"; do
  echo "--- $r"
  gh api "repos/$ORG/$r/commits?per_page=1" \
    --jq '.[0] | "last commit \(.commit.committer.date) by \(.author.login // .commit.author.name): \(.commit.message | split("\n")[0])"' \
    2>/dev/null || echo "NO COMMITS (empty repo: protect-branches.sh would fail on it)"
  prot="$(gh api "repos/$ORG/$r/branches/main/protection" \
    --jq '.required_pull_request_reviews.required_approving_review_count // "no PR-review rule"' 2>/dev/null || echo "NOT PROTECTED")"
  echo "main protection: $prot"
  gh pr list -R "$ORG/$r" --state all --limit 10 --json number,state,title,author \
    --jq '.[] | "#\(.number)\t\(.state)\t\(.author.login)\t\(.title)"'
done

hr "6. Local integration repo"
cd ~/work/fraud-mlops-platform || exit 1
git status --short; echo "(nothing above = clean)"
git log --oneline -5
git submodule status
git -C modules/backend status --short; echo "(nothing above = clean)"

hr "7. Windows PostgreSQL service (read-only)"
powershell.exe -NoProfile -Command "Get-Service -Name 'postgresql-x64-18' | Format-Table Name,Status,StartType -AutoSize" 2>&1 | tr -d '\r'
