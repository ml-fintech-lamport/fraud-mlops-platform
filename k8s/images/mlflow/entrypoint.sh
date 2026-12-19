#!/bin/sh
# MLflow tracking server entrypoint.
#  - builds the PostgreSQL URI from the environment (the password is URL-encoded, never printed);
#  - writes the basic-auth config to a private temp file (admin credentials come from the environment);
#  - starts the server in artifact-proxy mode.
# Setting MLFLOW_BACKEND_STORE_URI beforehand skips the PostgreSQL URI step (used for local tests).
set -eu

: "${MLFLOW_LISTEN_PORT:=5000}"
: "${MLFLOW_WORKERS:=2}"
: "${MLFLOW_ARTIFACTS_DESTINATION:=/mlartifacts}"

if [ -z "${MLFLOW_BACKEND_STORE_URI:-}" ]; then
  : "${MLFLOW_DB_PASSWORD:?MLFLOW_DB_PASSWORD is required}"
  MLFLOW_BACKEND_STORE_URI="$(python - <<'PY'
import os
from urllib.parse import quote

e = os.environ
print("postgresql+psycopg2://%s:%s@%s:%s/%s" % (
    quote(e.get("MLFLOW_DB_USER", "mlflow"), safe=""),
    quote(e["MLFLOW_DB_PASSWORD"], safe=""),
    e.get("MLFLOW_DB_HOST", "postgres"),
    e.get("MLFLOW_DB_PORT", "5432"),
    e.get("MLFLOW_DB_NAME", "mlflow"),
))
PY
)"
fi
# The CLI reads the URI from the environment: it never appears in the process arguments.
export MLFLOW_BACKEND_STORE_URI

AUTH_DIR="$(mktemp -d)"
export MLFLOW_AUTH_CONFIG_PATH="$AUTH_DIR/basic_auth.ini"
python - <<'PY'
import os

# configparser uses % for interpolation: escape the percent signs of a URL-encoded password.
uri = os.environ["MLFLOW_BACKEND_STORE_URI"].replace("%", "%%")
path = os.environ["MLFLOW_AUTH_CONFIG_PATH"]
with open(path, "w") as f:
    f.write("[mlflow]\n")
    f.write("default_permission = %s\n" % os.environ.get("MLFLOW_AUTH_DEFAULT_PERMISSION", "EDIT"))
    f.write("database_uri = %s\n" % uri)
    f.write("authorization_function = mlflow.server.auth:authenticate_request_basic_auth\n")
os.chmod(path, 0o600)
PY

exec mlflow server \
  --host 0.0.0.0 --port "$MLFLOW_LISTEN_PORT" --workers "$MLFLOW_WORKERS" \
  --serve-artifacts --artifacts-destination "$MLFLOW_ARTIFACTS_DESTINATION" \
  --app-name basic-auth
