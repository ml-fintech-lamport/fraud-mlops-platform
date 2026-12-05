#!/usr/bin/env bash
# repo-files.sh
# Writes .github/CODEOWNERS and a pull request template into each repository,
# and enables secret scanning + push protection. Safe to re-run.
# Commits go straight to main: run this BEFORE branch protection is enabled.
set -euo pipefail

ORG="${ORG:?set ORG, e.g. export ORG=ml-fintech-lamport}"

# repository -> owning team
declare -A OWNER_TEAM=(
  [fraud-backend]="team-backend"
  [fraud-ml-research]="team-datascience"
  [fraud-ml-serving]="team-mlops"
  [fraud-mlops-platform]="team-devops"
  [fraud-frontend]="team-frontend"
)
# repository -> reviewer teams (cross-review matrix, backend design v6 section 13)
declare -A REVIEW_TEAMS=(
  [fraud-backend]="team-mlops team-devops"
  [fraud-ml-research]="team-mlops"
  [fraud-ml-serving]="team-datascience"
  [fraud-mlops-platform]="team-backend"
  [fraud-frontend]="team-backend"
)

# put_file <repo> <path> <content> <commit message>
# Creates or updates a file through the contents API; skips if identical.
put_file() {
  local repo="$1" path="$2" content="$3" msg="$4" sha current
  sha=$(gh api "repos/$ORG/$repo/contents/$path" --jq .sha 2>/dev/null || true)
  if [[ -n "$sha" ]]; then
    current=$(gh api "repos/$ORG/$repo/contents/$path" --jq .content | base64 -d 2>/dev/null || true)
    if [[ "$current" == "$content" ]]; then
      echo "   unchanged: $repo/$path"; return 0
    fi
  fi
  local args=(-X PUT "repos/$ORG/$repo/contents/$path"
              -f message="$msg"
              -f content="$(printf '%s\n' "$content" | base64 -w0)")
  [[ -n "$sha" ]] && args+=(-f sha="$sha")
  gh api "${args[@]}" >/dev/null
  echo "   written:   $repo/$path"
}

PR_TEMPLATE='## Quoi et pourquoi
<!-- Decrivez le changement et la raison. -->

## Comment tester
<!-- Commandes ou etapes pour verifier. -->

## Checklist
- [ ] Aucun secret, token ou mot de passe dans le diff
- [ ] Les ports, variables d environnement et sondes documentes dans la conception restent inchanges (sinon, precise ici)
- [ ] Les tests passent en local
- [ ] Une personne d un autre role a ete demandee en relecture'

for repo in "${!OWNER_TEAM[@]}"; do
  echo ">> $repo"
  owners="@$ORG/${OWNER_TEAM[$repo]}"
  for t in ${REVIEW_TEAMS[$repo]}; do owners+=" @$ORG/$t"; done

  codeowners="# Every change needs one approval from an owner other than its author.
* $owners"
  # In the integration repository, monitoring files are written by the frontend/observability role.
  if [[ "$repo" == "fraud-mlops-platform" ]]; then
    codeowners+="
/monitoring/ @$ORG/team-frontend @$ORG/team-devops"
  fi

  put_file "$repo" ".github/CODEOWNERS" "$codeowners" "chore: add CODEOWNERS"
  put_file "$repo" ".github/pull_request_template.md" "$PR_TEMPLATE" "chore: add pull request template"

  # Repository settings: tidy merged branches, secret scanning (free on public repos)
  gh api -X PATCH "repos/$ORG/$repo" -F delete_branch_on_merge=true >/dev/null
  gh api -X PATCH "repos/$ORG/$repo" --input - >/dev/null 2>&1 <<'JSON' \
    && echo "   secret scanning + push protection: enabled" \
    || echo "   WARNING: could not enable secret scanning (check repository Settings > Code security)"
{
  "security_and_analysis": {
    "secret_scanning": { "status": "enabled" },
    "secret_scanning_push_protection": { "status": "enabled" }
  }
}
JSON
done
echo ">> Done."
