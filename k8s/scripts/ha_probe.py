"""In-cluster availability probe used while a pod is deleted. Reads only. Prints no password and no token."""
import json
import os
import socket
import sys
import threading
import time
import urllib.error
import urllib.request

GATEWAY = "http://api-gateway:8080"
# service -> (port, health path, read-only route through the gateway)
TARGETS = {
    "api-gateway": (9090, "/actuator/health/readiness", "/api/v1/customers"),
    "auth-service": (8084, "/actuator/health/readiness", None),
    "customer-service": (8083, "/actuator/health/readiness", "/api/v1/customers"),
    "transaction-service": (8081, "/actuator/health/readiness", "/api/v1/transactions"),
    "risk-management-service": (8082, "/actuator/health/readiness", "/api/v1/decision-rules"),
    "audit-service": (8085, "/actuator/health/readiness", "/api/v1/audit"),
    "notification-service": (8086, "/actuator/health/readiness", "/api/v1/notifications"),
    "ml-service": (8000, "/ready", None),
    "frontend": (8088, "/", None),
}
LIMIT_SECONDS = 30.0


def get(url, token=None, timeout=2):
    request = urllib.request.Request(url)
    if token:
        request.add_header("Authorization", "Bearer " + token)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status
    except urllib.error.HTTPError as error:
        return error.code
    except Exception:
        return 0


def probe(name, url, token, interval, timeout, until, results):
    samples = []
    while time.monotonic() < until:
        started = time.monotonic()
        status = get(url, token, timeout)
        samples.append((started, time.monotonic(), status))
        time.sleep(max(0, interval - (time.monotonic() - started)))
    results[name] = samples


def longest_outage(samples):
    """From the first failed request of a streak to the next success (or the last sample)."""
    worst, since = 0.0, None
    for started, ended, status in samples:
        if status == 200:
            if since is not None:
                worst, since = max(worst, ended - since), None
        elif since is None:
            since = started
    if since is not None:
        worst = max(worst, samples[-1][1] - since)
    return worst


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
    target, seconds = sys.argv[1], int(sys.argv[2])
    port, path, route = TARGETS[target]
    wait_for(target, port)
    if route:
        wait_for("api-gateway", 8080)
    token = None
    if route:
        body = json.dumps({"email": "admin@bank.internal", "password": os.environ["ADMIN_PASSWORD"]}).encode()
        request = urllib.request.Request(GATEWAY + "/api/v1/auth/login", data=body,
                                         headers={"Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=20) as response:
            token = json.load(response)["accessToken"]
    until, results = time.monotonic() + seconds, {}
    probes = [("service", "http://%s:%d%s" % (target, port, path), None, 0.2, 2)]
    if route:
        # one request per second stays under the gateway limit of 120 per minute
        probes.append(("gateway route", GATEWAY + route, token, 1.0, 15))
    threads = [threading.Thread(target=probe, args=(n, u, t, i, o, until, results)) for n, u, t, i, o in probes]
    for thread in threads:
        thread.start()
    print("PROBING %s" % target, flush=True)
    for thread in threads:
        thread.join()
    failed = False
    for name, samples in results.items():
        bad = [s for s in samples if s[2] != 200]
        outage = longest_outage(samples)
        ok = len(bad) < len(samples) and outage < LIMIT_SECONDS
        failed |= not ok
        print("%s  %s: %d requests, %d failed, codes %s, longest outage %.1fs"
              % ("OK  " if ok else "FAIL", name, len(samples), len(bad), sorted({s[2] for s in bad}), outage))
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    # An exception message or traceback can quote a request header or body: print its type only.
    try:
        main()
    except Exception as error:
        sys.exit("FAIL  unexpected %s" % type(error).__name__)
