# Creates one MLflow user. Runs inside the mlflow pod: the admin credentials come from the pod
# environment, the new user's password is read from stdin. Nothing secret is printed.
import base64
import json
import os
import sys
import urllib.error
import urllib.request

user = sys.argv[1]
password = sys.stdin.read().strip()
admin = "{}:{}".format(os.environ["MLFLOW_AUTH_ADMIN_USERNAME"], os.environ["MLFLOW_AUTH_ADMIN_PASSWORD"])
req = urllib.request.Request(
    "http://localhost:5000/api/2.0/mlflow/users/create",
    method="POST",
    data=json.dumps({"username": user, "password": password}).encode(),
)
req.add_header("Content-Type", "application/json")
req.add_header("Authorization", "Basic " + base64.b64encode(admin.encode()).decode())
try:
    with urllib.request.urlopen(req, timeout=30):
        print("created")
except urllib.error.HTTPError as e:
    print("error %s: %s" % (e.code, e.read().decode()[:200]))
    sys.exit(1)
