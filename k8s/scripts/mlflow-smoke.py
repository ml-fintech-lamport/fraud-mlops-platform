"""Smoke test of the shared MLflow server (plain HTTP, no MLflow client import).

Runs INSIDE the mlflow pod (python - < this file): the admin credentials come from the pod
environment and are never printed. It deliberately avoids importing the MLflow client library:
that import loads pandas/scikit-learn/matplotlib and would double the memory of the container.
The REST calls below are exactly what the MLflow client sends.
"""
import argparse
import base64
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

p = argparse.ArgumentParser()
p.add_argument("--base", default="http://mlflow:5000")
p.add_argument("--expect-version", default="3.18.0")
p.add_argument("--experiment", default="FinTech-Fraud-Classification")
p.add_argument("--keep", action="store_true", help="keep the smoke run and print its ids")
p.add_argument("--recheck-run", default=None)
p.add_argument("--recheck-token", default=None)
p.add_argument("--expect-experiment-id", default=None)
a = p.parse_args()

USER = os.environ["MLFLOW_AUTH_ADMIN_USERNAME"]
PASSWORD = os.environ["MLFLOW_AUTH_ADMIN_PASSWORD"]
SCRATCH_EXPERIMENT = "devops-smoke-test"


def call(path, auth, method="GET", payload=None, raw=None):
    """Return (status, body bytes). `payload` is sent as JSON, `raw` as an opaque body."""
    data = json.dumps(payload).encode() if payload is not None else raw
    req = urllib.request.Request(a.base + path, method=method, data=data)
    if payload is not None:
        req.add_header("Content-Type", "application/json")
    elif raw is not None:
        req.add_header("Content-Type", "application/octet-stream")
    if auth:
        token = base64.b64encode(f"{USER}:{PASSWORD}".encode()).decode()
        req.add_header("Authorization", "Basic " + token)
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def api(path, payload=None, method="POST"):
    status, body = call("/api/2.0/mlflow/" + path, True, method, payload)
    if status >= 400:
        print(f"FAIL  {method} {path} -> {status} [{body[:120].decode(errors='replace')}]")
        sys.exit(1)
    return json.loads(body or b"{}")


def check(label, cond, detail=""):
    print(("OK    " if cond else "FAIL  ") + label + (f"  [{detail}]" if not cond and detail else ""))
    if not cond:
        sys.exit(1)


def get_experiment(name):
    status, body = call("/api/2.0/mlflow/experiments/get-by-name?" + urllib.parse.urlencode(
        {"experiment_name": name}), True)
    if status == 404:
        return None
    if status != 200:
        print(f"FAIL  get experiment '{name}' -> {status} [{body[:120].decode(errors='replace')}]")
        sys.exit(1)
    return json.loads(body)["experiment"]


def ensure_experiment(name):
    exp = get_experiment(name)
    if exp is None:
        api("experiments/create", {"name": name})
        exp = get_experiment(name)
    return exp


def artifact_path(exp_id, run_id):
    return f"/api/2.0/mlflow-artifacts/artifacts/{exp_id}/{run_id}/artifacts/smoke.txt"


status, _ = call("/health", False)
check("GET /health through the Service name (Host header accepted)", status == 200, status)

status, _ = call("/api/2.0/mlflow/experiments/search", False, "POST", {"max_results": 1})
check("unauthenticated API call is refused (401)", status == 401, status)

status, _ = call("/api/2.0/mlflow/experiments/search", True, "POST", {"max_results": 1})
check("authenticated API call works (200)", status == 200, status)

status, body = call("/version", True)
check(f"server version is {a.expect_version}", status == 200 and body.decode().strip() == a.expect_version,
      body[:40].decode(errors="replace"))

exp = ensure_experiment(a.experiment)
check(f"experiment '{a.experiment}' exists", exp is not None)
check("its artifact location goes through the server (mlflow-artifacts:)",
      exp["artifact_location"].startswith("mlflow-artifacts:"), exp["artifact_location"])
if a.expect_experiment_id is not None:
    check("experiment id is unchanged after the restart", exp["experiment_id"] == a.expect_experiment_id,
          f"{exp['experiment_id']} != {a.expect_experiment_id}")

if a.recheck_run:
    scratch = get_experiment(SCRATCH_EXPERIMENT)
    check(f"scratch experiment '{SCRATCH_EXPERIMENT}' survived the restart", scratch is not None)
    status, body = call(artifact_path(scratch["experiment_id"], a.recheck_run), True)
    check("artifact written before the restart is still there",
          status == 200 and body.decode() == a.recheck_token, status)
    api("runs/delete", {"run_id": a.recheck_run})
else:
    scratch = ensure_experiment(SCRATCH_EXPERIMENT)
    scratch_id = scratch["experiment_id"]
    run = api("runs/create", {"experiment_id": scratch_id, "start_time": 0})["run"]["info"]
    run_id = run["run_id"]
    token = os.urandom(8).hex()
    status, body = call(artifact_path(scratch_id, run_id), True, "PUT", raw=token.encode())
    check("artifact upload through the server", status == 200, f"{status} {body[:80]!r}")
    status, body = call(artifact_path(scratch_id, run_id), True)
    check("artifact download through the server", status == 200 and body.decode() == token, status)
    if a.keep:
        print(f"SMOKE_RUN={run_id}")
        print(f"SMOKE_TOKEN={token}")
    else:
        api("runs/delete", {"run_id": run_id})

print(f"EXPERIMENT_ID={exp['experiment_id']}")
