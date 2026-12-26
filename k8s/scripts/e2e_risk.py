"""In-cluster end-to-end probe of the risk flow. Prints no password and no token."""
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.request

AUTH = "http://auth-service:8084"
CUSTOMER = "http://customer-service:8083"
RISK = "http://risk-management-service:8082"
CUSTOMER_ID = "C-900001"
THRESHOLDS = {"probabilityThreshold": 0.8, "uncertaintyThreshold": 0.25}
# transaction id, V1 (selects the demo scenario), expected decision, expected reason
CASES = [
    ("e2e-risk-approve", -1.0, "APPROVE", "LOW_RISK"),
    ("e2e-risk-block", 1.0, "BLOCK", "HIGH_PROBABILITY"),
    ("e2e-risk-review", 0.0, "REVIEW", "HIGH_UNCERTAINTY"),
]


def call(method, url, body=None, token=None, expected=(200,)):
    request = urllib.request.Request(url, method=method, data=None if body is None else json.dumps(body).encode())
    request.add_header("Content-Type", "application/json")
    if token:
        request.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            status, raw = response.status, response.read()
    except urllib.error.HTTPError as error:
        status, raw = error.code, error.read()
    if status not in expected:
        sys.exit("FAIL  %s %s returned HTTP %s (expected %s)" % (method, url, status, expected))
    return status, json.loads(raw) if status < 300 and raw else None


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
    for url in (AUTH, CUSTOMER, RISK):
        host, port = url.split("//")[1].split(":")
        wait_for(host, int(port))
    _, admin = call("POST", AUTH + "/api/v1/auth/login",
                    {"email": "admin@bank.internal", "password": os.environ["ADMIN_PASSWORD"]})
    _, service = call("POST", AUTH + "/internal/auth/service-token",
                      {"clientId": "transaction-service@service.internal",
                       "clientSecret": os.environ["SERVICE_SECRET"]})
    admin, service = admin["accessToken"], service["accessToken"]
    print("OK    admin and service tokens obtained")

    # The customer must exist first: an evaluation for an unknown one is dead-lettered by customer-service.
    status, _ = call("GET", CUSTOMER + "/api/v1/customers/" + CUSTOMER_ID, token=admin, expected=(200, 404))
    if status == 404:
        call("POST", CUSTOMER + "/api/v1/customers",
             {"customerId": CUSTOMER_ID, "fullName": "E2E Test Customer", "country": "MA", "segment": "RETAIL"},
             token=admin, expected=(201,))
    print("OK    customer %s present" % CUSTOMER_ID)

    _, rules = call("GET", RISK + "/api/v1/decision-rules", token=admin)
    active = rules.get("active")
    if active is None:
        call("PUT", RISK + "/api/v1/decision-rules", THRESHOLDS, token=admin)
        print("OK    decision rules created")
    elif any(active[key] != value for key, value in THRESHOLDS.items()):
        sys.exit("FAIL  other decision rules are already active: not overwriting them")
    else:
        print("OK    decision rules already active")

    for transaction_id, v1, decision, reason in CASES:
        features = {"V%d" % i: 0.0 for i in range(1, 29)}
        features.update({"V1": v1, "Amount": 1.0})
        body = {"transactionId": transaction_id, "customerId": CUSTOMER_ID, "features": features}
        _, first = call("POST", RISK + "/internal/risk/assess", body, token=service)
        _, replay = call("POST", RISK + "/internal/risk/assess", body, token=service)
        if (first["decision"], first["reason"]) != (decision, reason):
            sys.exit("FAIL  %s: %s/%s (expected %s/%s)" % (transaction_id, first["decision"], first["reason"], decision, reason))
        if replay != first:
            sys.exit("FAIL  %s: replay returned a different answer" % transaction_id)
        print("OK    %s -> %s/%s, replay identical" % (transaction_id, decision, reason))


if __name__ == "__main__":
    # An exception message or traceback can quote a request header or body: print its type only.
    try:
        main()
    except Exception as error:
        sys.exit("FAIL  unexpected %s" % type(error).__name__)
