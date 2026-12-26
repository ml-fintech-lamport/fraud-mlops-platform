"""In-cluster end-to-end probe: gateway -> transaction -> risk -> events. Prints no password and no token."""
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.request

GATEWAY = "http://api-gateway:8080"
# Its own customer: e2e-risk expects exact counters on C-900001.
CUSTOMER_ID = "C-900002"
# Fixed so that a rerun is the same request, hence an idempotent replay.
TIMESTAMP = "2026-01-01T00:00:00Z"
# transaction id, V1 (selects the demo scenario), expected decision, expected reason
CASES = [
    ("e2e-tx-approve", -1.0, "APPROVE", "LOW_RISK"),
    ("e2e-tx-block", 1.0, "BLOCK", "HIGH_PROBABILITY"),
    ("e2e-tx-review", 0.0, "REVIEW", "HIGH_UNCERTAINTY"),
]


def call(method, path, body=None, token=None, key=None, expected=(200,)):
    request = urllib.request.Request(GATEWAY + path, method=method,
                                     data=None if body is None else json.dumps(body).encode())
    request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", "Bearer " + token)
    if key:
        request.add_header("Idempotency-Key", key)
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, raw = error.code, b""
    if status not in expected:
        sys.exit("FAIL  %s %s returned HTTP %s (expected %s)" % (method, path, status, expected))
    return status, json.loads(raw) if status < 300 and raw else None


def login(email, variable):
    # one request per account, never retried: a wrong password counts towards the account lock
    _, session = call("POST", "/api/v1/auth/login", {"email": email, "password": os.environ[variable]})
    return session["accessToken"]


def wait_for(host, port, seconds=60):
    """A new pod is refused until the NetworkPolicies know its address: wait for the TCP port.

    Nothing is sent, so no HTTP request (and no login attempt) is ever repeated.
    """
    deadline = time.monotonic() + seconds
    while True:
        try:
            socket.create_connection((host, port), timeout=2).close()
            return
        except OSError:
            if time.monotonic() >= deadline:
                sys.exit("FAIL  %s:%d not reachable after %ds" % (host, port, seconds))
            time.sleep(0.5)


def main():
    wait_for("api-gateway", 8080)
    admin = login("admin@bank.internal", "ADMIN_PASSWORD")
    system = login("system@bank.internal", "SYSTEM_PASSWORD")
    print("OK    admin and system tokens obtained through the gateway")

    status, _ = call("GET", "/api/v1/customers/" + CUSTOMER_ID, token=admin, expected=(200, 404))
    if status == 404:
        call("POST", "/api/v1/customers",
             {"customerId": CUSTOMER_ID, "fullName": "E2E Transaction Customer", "country": "MA", "segment": "RETAIL"},
             token=admin, expected=(201,))
    print("OK    customer %s present" % CUSTOMER_ID)

    for transaction_id, v1, decision, reason in CASES:
        features = {"V%d" % i: 0.0 for i in range(1, 29)}
        features.update({"V1": v1, "Amount": 1.0})
        body = {"transactionId": transaction_id, "customerId": CUSTOMER_ID, "amount": 1.0,
                "currency": "EUR", "timestamp": TIMESTAMP, "features": features}
        if transaction_id == CASES[0][0]:
            call("POST", "/api/v1/transactions/evaluate", body, token=admin, key=transaction_id, expected=(403,))
            print("OK    evaluation refused to a non SYSTEM role (403)")
        _, first = call("POST", "/api/v1/transactions/evaluate", body, token=system, key=transaction_id)
        _, replay = call("POST", "/api/v1/transactions/evaluate", body, token=system, key=transaction_id)
        if (first["decision"], first["reason"]) != (decision, reason):
            sys.exit("FAIL  %s: %s/%s (expected %s/%s)"
                     % (transaction_id, first["decision"], first["reason"], decision, reason))
        if replay != first:
            sys.exit("FAIL  %s: replay returned a different answer" % transaction_id)
        print("OK    %s -> %s/%s, replay identical" % (transaction_id, decision, reason))


if __name__ == "__main__":
    # An exception message or traceback can quote a request header or body: print its type only.
    try:
        main()
    except Exception as error:
        sys.exit("FAIL  unexpected %s" % type(error).__name__)
