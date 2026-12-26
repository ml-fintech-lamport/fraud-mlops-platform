"""In-cluster probe of authentication and roles through the gateway. Prints no password and no token."""
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.request

GATEWAY = "http://api-gateway:8080"
EMAIL = "analyst1@bank.internal"


def call(method, path, body=None, token=None, attempts=4):
    """Returns (status, json or None). Retries on 429 only, at most `attempts` requests in all."""
    for attempt in range(1, attempts + 1):
        request = urllib.request.Request(GATEWAY + path, method=method,
                                         data=None if body is None else json.dumps(body).encode())
        request.add_header("Content-Type", "application/json")
        if token:
            request.add_header("Authorization", "Bearer " + token)
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                raw = response.read()
                return response.status, json.loads(raw) if raw else None
        except urllib.error.HTTPError as error:
            if error.code != 429 or attempt == attempts:
                return error.code, None
            wait = min(int(error.headers.get("Retry-After", "30")), 60)
            print("INFO  rate limited, waiting %ds" % wait)
            time.sleep(wait)


def expect(label, got, wanted):
    if got != wanted:
        sys.exit("FAIL  %s: HTTP %s (expected %s)" % (label, got, wanted))
    print("OK    %s (%s)" % (label, got))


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
    # A single request, never retried: a wrong password counts towards the account lock.
    status, session = call("POST", "/api/v1/auth/login",
                           {"email": EMAIL, "password": os.environ["ANALYST_PASSWORD"]}, attempts=1)
    expect("analyst login through the gateway", status, 200)
    token = session["accessToken"]
    expect("analyst reads review cases", call("GET", "/api/v1/review-cases", token=token)[0], 200)
    expect("analyst is refused the audit log (ADMIN only)", call("GET", "/api/v1/audit", token=token)[0], 403)
    expect("same route without a token", call("GET", "/api/v1/audit")[0], 401)


if __name__ == "__main__":
    # An exception message or traceback can quote a request header or body: print its type only.
    try:
        main()
    except Exception as error:
        sys.exit("FAIL  unexpected %s" % type(error).__name__)
