#!/usr/bin/env bash
# Creates an MLflow user with a random password. The password is written to a private file
# (never printed): send it through a private channel, then delete the file.
set -euo pipefail
cd "$(dirname "$0")/../.."
NS=fraud
user="${1:?usage: mlflow-add-user.sh <username>}"
[[ "$user" =~ ^[a-z][a-z0-9._-]{1,30}$ ]] || { echo "invalid username (lowercase letters, digits, . _ -)"; exit 1; }

dir="$HOME/work/secrets"
file="$dir/mlflow-$user.txt"
mkdir -p "$dir"; chmod 700 "$dir"
[ ! -e "$file" ] || { echo "$file already exists: remove it first or pick another name"; exit 1; }

pw="$(openssl rand -hex 16)"
printf '%s' "$pw" | kubectl -n "$NS" exec -i deploy/mlflow -- python -c "$(cat k8s/scripts/mlflow-user.py)" "$user"
( umask 077; printf 'MLFLOW_TRACKING_USERNAME=%s\nMLFLOW_TRACKING_PASSWORD=%s\n' "$user" "$pw" > "$file" )
unset pw
echo "user '$user' created. Credentials are in $file (mode 600)."
echo "Send that file content through a private channel, then delete the file."
