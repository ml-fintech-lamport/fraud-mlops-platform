#!/usr/bin/env bash
# bootstrap-org.sh
# Creates repositories, teams, memberships and permissions for the project.
# Safe to re-run: every step checks for existence first.
set -euo pipefail

# ----------------------------- CONFIGURATION -----------------------------
ORG="${ORG:-ml-fintech-lamport}"           # chosen organization name
OWNER_LOGIN="${OWNER_LOGIN:-ouhaddousara}"  # you (P4), the org owner
GH_P1="${GH_P1:-CHANGE_ME_P1}"              # backend
GH_P2="${GH_P2:-Alaa-Korchi}"              # ML engineer (training, statistics, MLflow)
GH_P3="${GH_P3:-abdo-maski04}"              # MLOps engineer (deployment)
GH_P4="${GH_P4:-$OWNER_LOGIN}"              # devops (you)
GH_P5="${GH_P5:-CHANGE_ME_P5}"              # frontend
VISIBILITY="${VISIBILITY:-public}"          # public: free branch protection

# role -> repository name
declare -A REPO=(
  [p1]="fraud-backend"
  [p2]="fraud-ml-research"
  [p3]="fraud-ml-serving"
  [p4]="fraud-mlops-platform"   # integration repository (deliverable)
  [p5]="fraud-frontend"
)
# role -> team slug
declare -A TEAM=(
  [p1]="team-backend"
  [p2]="team-ml-engineer"
  [p3]="team-mlops"
  [p4]="team-devops"
  [p5]="team-frontend"
)
# role -> GitHub login
declare -A USER_OF=(
  [p1]="$GH_P1" [p2]="$GH_P2" [p3]="$GH_P3" [p4]="$GH_P4" [p5]="$GH_P5"
)
# Cross-review matrix (backend design v6, section 13).
# "<team role>:<repo role>" = that team gets WRITE on that repo, so its review
# counts for branch protection. Owner teams get "maintain" separately.
REVIEWERS=(
  "p3:p1"   # P3 reviews the ML contract in the backend
  "p4:p1"   # P4 reviews deployment and security of the backend
  "p3:p2"   # P3 reviews P2
  "p2:p3"   # P2 reviews P3
  "p1:p4"   # P1 reviews P4
  "p5:p4"   # P5 writes monitoring/ inside the integration repo
  "p1:p5"   # P1 reviews P5
)

# ------------------------------- CHECKS ----------------------------------
for v in GH_P1 GH_P2 GH_P3 GH_P5; do
  if [[ "${!v}" == CHANGE_ME_* ]]; then
    echo "ERROR: set $v to the real GitHub login before running." >&2
    exit 1
  fi
done
gh auth status >/dev/null
if ! gh api "orgs/$ORG" >/dev/null 2>&1; then
  echo "ERROR: organization '$ORG' not found. Create it in the browser first" >&2
  echo "       (https://github.com/account/organizations/new)." >&2
  exit 1
fi

# ---------------------- 1. ORGANIZATION SETTINGS -------------------------
echo ">> Organization settings"
# Members read everything by default; nobody can create repositories.
gh api -X PATCH "orgs/$ORG" \
  -f default_repository_permission=read \
  -F members_can_create_repositories=false >/dev/null

# ---------------------------- 2. REPOSITORIES ----------------------------
echo ">> Repositories"
for r in p1 p2 p3 p4 p5; do
  name="${REPO[$r]}"
  if gh api "repos/$ORG/$name" >/dev/null 2>&1; then
    echo "   exists: $name"
  else
    gh api -X POST "orgs/$ORG/repos" \
      -f name="$name" \
      -f description="Fraud MLOps platform - role $r" \
      -f visibility="$VISIBILITY" \
      -F auto_init=true \
      -F has_wiki=false >/dev/null
    echo "   created: $name"
  fi
done

# ------------------------------- 3. TEAMS --------------------------------
echo ">> Teams"
for r in p1 p2 p3 p4 p5; do
  slug="${TEAM[$r]}"
  if gh api "orgs/$ORG/teams/$slug" >/dev/null 2>&1; then
    echo "   exists: $slug"
  else
    gh api -X POST "orgs/$ORG/teams" \
      -f name="$slug" \
      -f description="Role $r" \
      -f privacy=closed >/dev/null
    echo "   created: $slug"
  fi
done

# ------------------------- 4. MEMBERSHIPS (1 PER TEAM) -------------------
echo ">> Memberships"
for r in p1 p2 p3 p4 p5; do
  slug="${TEAM[$r]}"
  login="${USER_OF[$r]}"
  # Sends an organization invitation if the user is not yet a member.
  gh api -X PUT "orgs/$ORG/teams/$slug/memberships/$login" \
    -f role=maintainer >/dev/null
  echo "   $login -> $slug"
  # The team creator (you) is auto-added as maintainer: remove yourself
  # from every team that is not yours, so each team has exactly one member.
  if [[ "$login" != "$OWNER_LOGIN" ]]; then
    gh api -X DELETE "orgs/$ORG/teams/$slug/memberships/$OWNER_LOGIN" \
      >/dev/null 2>&1 || true
  fi
done

# --------------------------- 5. REPOSITORY ACCESS ------------------------
echo ">> Repository permissions"
# Owner team of each repository: maintain
for r in p1 p2 p3 p4 p5; do
  gh api -X PUT "orgs/$ORG/teams/${TEAM[$r]}/repos/$ORG/${REPO[$r]}" \
    -f permission=maintain >/dev/null
  echo "   ${TEAM[$r]} -> ${REPO[$r]}: maintain"
done
# Reviewer teams: push (write)
for pair in "${REVIEWERS[@]}"; do
  team_role="${pair%%:*}"
  repo_role="${pair##*:}"
  gh api -X PUT "orgs/$ORG/teams/${TEAM[$team_role]}/repos/$ORG/${REPO[$repo_role]}" \
    -f permission=push >/dev/null
  echo "   ${TEAM[$team_role]} -> ${REPO[$repo_role]}: push"
done

# ------------------------------ 6. SUMMARY -------------------------------
echo ">> Membership states (pending = invitation not accepted yet)"
for r in p1 p2 p3 p4 p5; do
  state=$(gh api "orgs/$ORG/teams/${TEAM[$r]}/memberships/${USER_OF[$r]}" \
            --jq '.state' 2>/dev/null || echo "unknown")
  echo "   ${USER_OF[$r]} @ ${TEAM[$r]}: $state"
done
echo ">> Done."
