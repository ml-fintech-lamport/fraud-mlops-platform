#!/usr/bin/env bash
# review-pr.sh - read-only review of ONE pull request of the organisation.
# It never approves, comments or merges. It only reads and reports.
#
# Usage:
#   export ORG=ml-fintech-lamport
#   tools/review-pr.sh <repo> <pr-number>
#
# Needs: gh (authenticated), git, jq, python3. Optional: PyYAML, gitleaks, promtool, docker.
set -euo pipefail

: "${ORG:?ORG is not exported - run: export ORG=ml-fintech-lamport}"
REPO="${1:?usage: review-pr.sh <repo> <pr-number>}"
PR="${2:?usage: review-pr.sh <repo> <pr-number>}"

WORK="/tmp/pr-${REPO}-${PR}"          # throw-away clone
OUT="/tmp/pr-${REPO}-${PR}-report"    # intermediate files
rm -rf "$WORK" "$OUT"
mkdir -p "$OUT"

hr() { printf '\n==== %s ====\n' "$1"; }

for bin in gh git jq python3; do
  command -v "$bin" >/dev/null || { echo "missing tool: $bin" >&2; exit 1; }
done

# ---------------------------------------------------------------- 1. Overview
hr "1. Overview"
gh pr view "$PR" -R "$ORG/$REPO" \
  --json title,author,baseRefName,headRefName,isDraft,changedFiles,additions,deletions,mergeStateStatus,reviewDecision,createdAt,updatedAt,commits \
  --jq '{title, author: .author.login, base: .baseRefName, head: .headRefName, draft: .isDraft,
         files: .changedFiles, add: .additions, del: .deletions, merge: .mergeStateStatus,
         review: .reviewDecision, created: .createdAt, updated: .updatedAt, commits: (.commits | length)}'
echo "--- PR description (first 60 lines)"
gh pr view "$PR" -R "$ORG/$REPO" --json body --jq '.body' | head -60 || true

# ------------------------------------------------- 2. Author and team membership
hr "2. Author and team membership (active = member, none = not a member)"
AUTHOR="$(gh pr view "$PR" -R "$ORG/$REPO" --json author --jq .author.login)"
for t in team-backend team-ml-engineer team-mlops team-devops team-frontend; do
  s="$(gh api "orgs/$ORG/teams/$t/memberships/$AUTHOR" --jq .state 2>/dev/null || echo none)"
  printf '%-18s %s\n' "$t" "$s"
done

# ------------------------------------------------------------- 3. Files changed
hr "3. Files changed, classified by zone"
gh api --paginate "repos/$ORG/$REPO/pulls/$PR/files" \
  --jq '.[] | [.status, .additions, .deletions, .filename] | @tsv' > "$OUT/files.tsv"
cut -f4 "$OUT/files.tsv" > "$OUT/names.txt"

classify() {
  local f="$1"
  case "$f" in
    *.example|*.sample|*.template) echo "ACCEPT (template)"; return;;
    .env|.env.*|*/.env|*/.env.*|.secrets/*|*/.secrets/*|*.pem|*.key|*.p12|*.jks)
      echo "REFUSE (secret material)"; return;;
  esac
  if [ "$REPO" = "fraud-mlops-platform" ]; then
    case "$f" in
      modules/backend) echo "ACCEPT (submodule pointer)";;
      modules/*)       echo "DISCUSS (other module)";;
      docs/*)          echo "ACCEPT (docs, read it)";;
      monitoring/*)    echo "DISCUSS (frontend + devops zone)";;
      compose/*|k8s/*|Makefile|tools/*|.github/*|.gitmodules|.gitignore|CODEOWNERS)
                       echo "DEVOPS ONLY";;
      *)               echo "DISCUSS (unknown zone)";;
    esac
  else
    case "$f" in
      *Dockerfile*|compose*.y*ml|*/compose*.y*ml|infra/*|.github/*|scripts/*|*.sql|*application*.y*ml|*application*.properties)
                       echo "CONTRACT (compare with k8s)";;
      docs/*|*.md)     echo "DOCS (read it)";;
      services/*)      echo "BACKEND CODE (not my scope)";;
      *)               echo "DISCUSS (unknown zone)";;
    esac
  fi
}

while IFS=$'\t' read -r st add del f; do
  printf '%-9s +%s/-%s\t%-34s %s\n' "$st" "$add" "$del" "$(classify "$f")" "$f"
done < "$OUT/files.tsv"

# ------------------------------------------------ 4. Clone and scan added lines
hr "4. Throw-away clone, commits, secret scan"
BASE="$(gh pr view "$PR" -R "$ORG/$REPO" --json baseRefName --jq .baseRefName)"
gh repo clone "$ORG/$REPO" "$WORK" -- --quiet
cd "$WORK"
git fetch --quiet origin "pull/$PR/head:pr-$PR"
git checkout --quiet "pr-$PR"

echo "--- commits not in $BASE"
git log --format='%h %an  %s' "origin/$BASE..pr-$PR"

git diff "origin/$BASE...pr-$PR" | grep -E '^\+' | grep -vE '^\+\+\+' > "$OUT/added.txt" || true

echo "--- suspicious added lines (manual triage, false positives expected)"
HITS="$(grep -inE '(password|passwd|secret|token|api[_-]?key|private[_-]?key|BEGIN (RSA|EC|OPENSSH|PRIVATE)|AKIA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{20,}|xox[bp]-)' "$OUT/added.txt" \
  | grep -vE '\$\{|<[^>]*>|CHANGE_ME|changeme|example|secretKeyRef|secretName|kind: Secret' | head -40 || true)"
if [ -z "$HITS" ]; then echo "none"; else echo "$HITS"; fi

echo "--- gitleaks"
if command -v gitleaks >/dev/null; then
  gitleaks detect --source . --log-opts "origin/$BASE..pr-$PR" --no-banner \
    || echo "gitleaks reported findings above (command syntax may differ by version [a verifier])"
else
  echo "gitleaks not installed (optional)"
fi

echo "--- large added or modified files (> 1 MiB)"
git diff --name-only --diff-filter=AM "origin/$BASE...pr-$PR" | while IFS= read -r f; do
  [ -f "$f" ] || continue
  sz="$(stat -c %s "$f")"
  if [ "$sz" -gt 1048576 ]; then echo "LARGE: $f ($sz bytes)"; fi
done || true

# ------------------------------------------------------------ 5. Documentation
if grep -qE '\.md$' "$OUT/names.txt"; then
  hr "5. Documentation diffs (compare with HANDOFF sections 4 and 7)"
  grep -E '\.md$' "$OUT/names.txt" | while IFS= read -r f; do
    echo "--- $f"
    git diff "origin/$BASE...pr-$PR" -- "$f" | head -150 || true
  done
fi

# ------------------------------------------------------------------ 6. Monitoring
RULE_FILES="$(grep -E '^monitoring/.*\.ya?ml$' "$OUT/names.txt" || true)"
DASH_FILES="$(grep -E '^monitoring/.*\.json$' "$OUT/names.txt" || true)"

promtool_check() {
  if command -v promtool >/dev/null; then
    promtool check rules "$1"
  else
    # Fallback: promtool shipped in the Prometheus image (pick the tag you trust)
    docker run --rm -v "$(dirname "$(realpath "$1")"):/r:ro" --entrypoint promtool \
      prom/prometheus check rules "/r/$(basename "$1")"
  fi
}

if [ -n "$RULE_FILES" ]; then
  hr "6a. Prometheus rule files"
  python3 -c 'import yaml' 2>/dev/null || echo "PyYAML missing: sudo apt-get install -y python3-yaml (only if missing)"
  for f in $RULE_FILES; do
    echo "--- $f"
    if grep -qE '^kind:[[:space:]]*PrometheusRule' "$f"; then
      echo "format: PrometheusRule CRD"
      python3 - "$f" "$OUT/rules-plain.yml" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
yaml.safe_dump({"groups": doc["spec"]["groups"]}, open(sys.argv[2], "w"))
PY
      TARGET="$OUT/rules-plain.yml"
    else
      echo "format: plain Prometheus rules (needs wrapping to be loaded by kube-prometheus-stack)"
      TARGET="$f"
    fi
    promtool_check "$TARGET" || echo "promtool: FAILED"
    python3 - "$TARGET" <<'PY'
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
for g in doc.get("groups", []):
    for r in g.get("rules", []):
        if "alert" in r:
            sev = r.get("labels", {}).get("severity", "-")
            print(f'{sev:10} {r["alert"]:42} for={r.get("for", "0s")}')
PY
  done
fi

if [ -n "$DASH_FILES" ]; then
  hr "6b. Grafana dashboards"
  for f in $DASH_FILES; do
    echo "--- $f"
    jq -e . "$f" >/dev/null && echo "valid JSON"
    jq -r '"title=\(.title) uid=\(.uid) schemaVersion=\(.schemaVersion) refresh=\(.refresh) panels-with-queries=\([.. | objects | select(has("targets"))] | length)"' "$f"
    jq -r 'if has("__inputs") then "WARNING: __inputs present (UI export, breaks file/ConfigMap provisioning)" else "no __inputs (good)" end' "$f"
    echo "datasource references (hard-coded uid = fragile, DS_xxx or variable = good):"
    jq -r '[.. | objects | .datasource? | select(. != null) | (if type == "object" then (.uid // .type) else . end)] | unique | .[]' "$f" | sed 's/^/  /'
  done
fi

if [ -n "$RULE_FILES$DASH_FILES" ]; then
  hr "6c. Metric names referenced (approximate: to compare with real exporters in the monitoring phase)"
  cat > "$OUT/extract.py" <<'PY'
import json, re, sys
import yaml

FUNCS = {
    "histogram_quantile", "label_replace", "label_join", "sum_over_time", "avg_over_time",
    "max_over_time", "min_over_time", "count_over_time", "quantile_over_time",
    "stddev_over_time", "last_over_time", "present_over_time", "absent_over_time",
    "clamp_min", "clamp_max", "predict_linear", "holt_winters", "sort_desc",
    "days_in_month", "day_of_week", "day_of_month", "day_of_year", "histogram_count",
    "histogram_sum", "histogram_fraction", "label_values", "label_names", "query_result",
}
KEYWORDS = {"by", "without", "on", "ignoring", "group_left", "group_right", "bool", "offset"}

def metrics_of(expr):
    e = re.sub(r'"[^"]*"|\'[^\']*\'', '', expr)                         # drop string literals
    found = set(re.findall(r'([A-Za-z_:][A-Za-z0-9_:]*)\s*\{', e))       # selectors like up{job="x"}
    e = re.sub(r'\{[^}]*\}', '', e)                                       # drop label matchers
    e = re.sub(r'\b(?:by|without|on|ignoring|group_left|group_right)\s*\([^)]*\)', '', e)
    e = re.sub(r'\[[^\]]*\]', '', e)                                      # drop range selectors
    e = re.sub(r'\$\{?[A-Za-z_]+\}?', '', e)                              # drop Grafana variables
    for tok in re.findall(r'[A-Za-z_:][A-Za-z0-9_:]*', e):
        if '_' in tok:
            found.add(tok)
    return {m for m in found if m not in FUNCS and m not in KEYWORDS}

def walk(o, acc):
    if isinstance(o, dict):
        for k, v in o.items():
            if k in ("expr", "query") and isinstance(v, str):
                acc.append(v)
            else:
                walk(v, acc)
    elif isinstance(o, list):
        for i in o:
            walk(i, acc)

seen = {}
for path in sys.argv[1:]:
    with open(path) as fh:
        doc = json.load(fh) if path.endswith(".json") else yaml.safe_load(fh)
    exprs = []
    walk(doc, exprs)
    for expr in exprs:
        for m in metrics_of(expr):
            seen.setdefault(m, set()).add(path.split("/")[-1])
for m in sorted(seen):
    print(f"{m}\t{','.join(sorted(seen[m]))}")
PY
  mapfile -t metric_files < <(printf '%s\n%s\n' "$RULE_FILES" "$DASH_FILES" | sed '/^$/d')
  python3 "$OUT/extract.py" "${metric_files[@]}" | tee "$OUT/metrics-used.tsv"
  cp "$OUT/metrics-used.tsv" "$HOME/work/review/${REPO}-pr${PR}-metrics.tsv"
  echo "(saved to ~/work/review/${REPO}-pr${PR}-metrics.tsv)"
fi

# --------------------------------------------------------- 7. Compose / Dockerfiles
if grep -qE '(^|/)compose[^/]*\.ya?ml$' "$OUT/names.txt" && [ -f compose.yaml ] && [ -f compose.console.yaml ]; then
  hr "7a. Compose syntax"
  docker compose -f compose.yaml -f compose.console.yaml config --quiet \
    && echo "compose config OK" \
    || echo "compose config FAILED (a missing .env in this throw-away clone is a likely cause, not necessarily a PR defect)"
fi

DOCKERFILES="$(grep -E '(^|/)Dockerfile[^/]*$' "$OUT/names.txt" || true)"
if [ -n "$DOCKERFILES" ]; then
  hr "7b. Dockerfiles touched (expect non-root USER 10001 and an unchanged EXPOSE)"
  for f in $DOCKERFILES; do
    echo "--- $f"
    grep -nE '^(FROM|USER|EXPOSE|HEALTHCHECK)' "$f" || true
  done
fi

# --------------------------------------------------------------------- 8. Decision
hr "Done - nothing was changed. Decision commands (run by hand)"
cat <<EOF
Approve : gh pr review $PR -R $ORG/$REPO --approve -b "..."
Changes : gh pr review $PR -R $ORG/$REPO --request-changes -b "..."
Comment : gh pr comment $PR -R $ORG/$REPO -b "..."
Merge   : gh pr merge $PR -R $ORG/$REPO --squash --delete-branch
Cleanup : rm -rf $WORK $OUT
EOF
