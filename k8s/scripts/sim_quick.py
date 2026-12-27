"""Post-deployment traffic: a 30 s simulator run at 5 requests/s. Prints no password and no token.

Writes durable data (transactions and audit rows), like the e2e tests.
"""
import os
import sys
import time
import urllib.error

# python -I leaves the script directory out of sys.path
sys.path.append(os.path.dirname(os.path.abspath(__file__)))
from probe_common import send, wait_for  # noqa: E402

GATEWAY = "http://api-gateway:8080"
CUSTOMERS = 20


def call(method, path, token=None, body=None):
    try:
        return send(method, GATEWAY + path, body, token)
    except urllib.error.HTTPError as error:
        return error.code, None


def main():
    wait_for("api-gateway", 8080)
    status, session = call("POST", "/api/v1/auth/login",
                           body={"email": "admin@bank.internal", "password": os.environ["ADMIN_PASSWORD"]})
    if status != 200:
        sys.exit("FAIL  admin login: HTTP %d" % status)
    token = session["accessToken"]

    for index in range(1, CUSTOMERS + 1):
        customer = "C-%04d" % index
        status, _ = call("GET", "/api/v1/customers/" + customer, token)
        if status == 404:
            status, _ = call("POST", "/api/v1/customers", token,
                             {"customerId": customer, "fullName": "Simulation customer %d" % index,
                              "country": "MA", "segment": "RETAIL"})
        if status not in (200, 201, 409):
            sys.exit("FAIL  customer %s: HTTP %d" % (customer, status))
    print("OK    %d simulation customers present" % CUSTOMERS)

    status, run = call("POST", "/api/v1/simulator/runs", token,
                       {"scenario": "custom", "rate": 5, "duration": 30, "customerCount": CUSTOMERS})
    if status != 202:
        sys.exit("FAIL  simulator run refused: HTTP %d" % status)
    deadline = time.monotonic() + 120
    while run["status"] == "RUNNING":
        if time.monotonic() > deadline:
            sys.exit("FAIL  simulator run still running after 120 s")
        time.sleep(2)
        status, run = call("GET", "/api/v1/simulator/runs/" + run["runId"], token)
        if status != 200:
            sys.exit("FAIL  simulator run status: HTTP %d" % status)

    statuses = run.get("httpStatuses", {})
    fallback = run.get("fallbackRate")
    print("INFO  status=%s requests=%s httpStatuses=%s fallbackRate=%s" % (run["status"], run["requests"], statuses, fallback))
    bad = {code: count for code, count in statuses.items() if str(code) != "200"}
    if run["status"] != "COMPLETED" or run.get("failure") or not run["requests"] or bad:
        sys.exit("FAIL  simulator run: expected a completed run with only HTTP 200")
    # risk answers 200 REVIEW/FALLBACK when the model is unreachable: HTTP statuses alone do not show it
    if fallback != 0:
        sys.exit("FAIL  simulator run: fallbackRate is %s, the model did not answer every request" % fallback)
    print("RESULT: simulator quick run healthy")


if __name__ == "__main__":
    # An exception message can quote a request body: print its type only.
    try:
        main()
    except Exception as error:
        sys.exit("FAIL  unexpected " + type(error).__name__)
