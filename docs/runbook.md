# Runbook

Operations on the local k3d cluster `fraud`, namespace `fraud`. Run every command from the root of this
repository, in the clone that holds `modules/backend/.env`. `kubectl config current-context` must print
`k3d-fraud`: the scripts use the current context.

Each procedure says what was really done with it:

- **Tested**: run on this cluster, result checked.
- **Observed**: it happened, and the cluster recovered.
- **NEVER TESTED**: written from the code. Read it as a starting point, not as a proof.

Several commands need the list of the services:

```
APPS="audit-service auth-service customer-service notification-service ml-service risk-management-service transaction-service api-gateway simulator-control frontend"
```

## The two commands that destroy everything

`make k8s-data-reset` and `make cluster-down` delete the databases **and the backups**: the volume `pg-backups` is
in the same namespace and on the same cluster as the data. `make cluster-down` asks for no confirmation. Neither is
a way to stop or repair the cluster. Until copies exist outside ([offsite-backup.md](offsite-backup.md)), nothing
can be recovered after them.

## Start

**Observed** after each restart of the computer or of Docker Desktop: everything comes back by itself, with its data.

1. Start Docker Desktop. The nodes restart with it. The API can take one or two minutes to answer: wait, rebuild
   nothing.
2. Look at the nodes and the pods. The first restarts of some pods are normal (see [Failures](#failures-already-met)).

   ```
   kubectl get nodes
   kubectl -n fraud get pods
   ```

3. Check everything:

   ```
   make k8s-data-verify
   make k8s-mlflow-verify
   make k8s-apps-verify APPS="$APPS"
   ```

   Each must end with `RESULT:` and `healthy`. `k8s-mlflow-verify` writes a small test run in MLflow; the two others
   only read.
4. Check that there is a backup of the day (see [Back up](#back-up)).

If the nodes do not come back, the scripts suggest `k3d cluster start fraud`. **NEVER TESTED** here: it was not needed.

### Build the cluster from nothing

**NEVER TESTED** from end to end: each step was run, but over several days, and never again on an empty cluster.
`modules/backend/.env` and `.secrets` must exist first (`make compose-up` creates them).

```
make init
make cluster-up
make cluster-wait
make k8s-preflight
make k8s-data-up
make k8s-mlflow-build
make k8s-mlflow-up
make k8s-apps-import
make k8s-apps-up APPS="$APPS"
make k8s-netpol-up
make k8s-backup-up
```

A new database has no decision rules, so `risk-management-service` answers 503 `RULES_UNAVAILABLE` until an
administrator creates them. `./k8s/scripts/e2e-risk.sh --confirm` creates test rules when there are none; it also
writes durable data. The MLflow accounts and models have to be created again.

## Entry point

**NEVER TESTED** on this cluster, only in a temporary one: the console is on `http://localhost:9080` and
`https://localhost:9443` (self-signed certificate), and its API under `/api`. Only the name `localhost` answers.

```
make k8s-ingress-up
make k8s-ingress-verify
make k8s-ingress-down     # closes it again
```

These commands act on the cluster `fraud`, whatever the current context is; `K3D_CLUSTER` names another one.
`k8s-ingress-up` first checks that this cluster does publish the ports 9080 and 9443.

`k8s-ingress-up` refuses while these ports listen on every network interface, because the platform would
be reachable from the local network. A cluster created from `k8s/cluster/k3d-fraud.yaml` listens on this machine only.
The ports of an older cluster do not change by themselves: see `docker port k3d-fraud-serverlb`. `ALLOW_LAN=yes` accepts
the exposure knowingly.

All the requests that enter through these ports have the same address for the gateway: they share one limit of 10
logins per minute and per gateway pod.

## Stop

The repository has no command to stop the cluster. What has been done is to shut down the computer or restart Docker
Desktop. **Observed**: the data was intact each time.

1. Check that no backup, deployment or test is running: no job may be still running in `kubectl -n fraud get job`.
2. Quit Docker Desktop, or shut the computer down normally.

At shutdown, the server node evicts its pods, PostgreSQL and RabbitMQ included, and they are created again at the next
start. What a pod keeps in an `emptyDir` is lost, for example the reports of `simulator-control`.

`k3d` has a stop command of its own: **NEVER TESTED** here. A power cut: **NEVER TESTED**.

## Back up

The CronJob `pg-backup` runs every day at 02:00 UTC. It saves the seven databases, the roles without their passwords
and the MLflow artifacts, with checksums. If the computer was off, the backup starts at the next start, **up to 12
hours late** (14:00 UTC). Later than that, the day has no backup.

Take a backup now, and prove that it restores (**tested**, last time on 2026-12-31):

```
make k8s-backup-test
```

It must end with `RESULT: backup <stamp> restores`. The running databases are only read.

To look at the last backups:

```
kubectl -n fraud get job
kubectl -n fraud logs job/<pg-backup-...>
```

Know these limits:

- Backups older than seven days are removed after each successful backup. After a week without any, the first new
  one therefore leaves only itself.
- Kubernetes Secrets, `modules/backend/.env` and RabbitMQ messages are in **no** backup.
- The backups are on the same disk as the data. The encrypted copy outside is described in
  [offsite-backup.md](offsite-backup.md); no real backup had been exported when this page was written.

After a change in `pg_backup.sh`, `pg_restore_test.sh` or `k8s/backup/`, run `make k8s-backup-up`: the CronJob uses a
copy of the scripts stored in the cluster.

## Restore

| What | Status |
|---|---|
| Restore the latest backup in a throwaway server, compare the rows of `audit_db` and `risk_db`, log in with each role: `make k8s-backup-test` | **Tested** |
| Decrypt an exported copy and restore it without the cluster: `k8s/scripts/backup-export-test.sh` | **Tested** with synthetic data only |
| Put a backup back in the running databases | **NEVER TESTED**, and no script does it |
| Rebuild the platform on another machine | **NEVER TESTED** |

So a backup is proven readable and complete, but the return to service after a loss is not. **Do not improvise it on the
running databases.** If it is needed:

1. Stop and keep what is left: no `k8s-data-reset`, no `cluster-down`, no deletion of a volume.
2. Run `make k8s-backup-test` only if PostgreSQL still works **and its data is sound**: it takes a new backup first,
   which then becomes "the latest", and it applies the seven-day retention.
3. Prepare the restore from `k8s/scripts/pg_restore_test.sh`, which shows the order that works: roles first
   (`globals.sql`), then each database, then the passwords, which are not in the backup and come from the Secrets, then
   the MLflow artifacts.
4. Rehearse it in a throwaway server before touching the real one.

## Roll back

First find out whether the new version ran a **database migration**. If it did, putting the old images back is not
enough: the old code may refuse the new schema, and no script undoes a migration. Fix it on `main` and deploy forward.

### Backend version

**NEVER TESTED** as a rollback. The commands are those of a normal deployment, which is tested.

1. Revert the pull request that moved `modules/backend`, with a new pull request, and update `main` locally.
2. Deploy the previous version. Its images are rebuilt only if they are no longer there:

   ```
   make init
   make k8s-apps-import
   make k8s-apps-up APPS="$APPS"
   make k8s-apps-verify APPS="$APPS"
   ```

### Manifest or setting

**NEVER TESTED** as a rollback either. Revert the change on `main`, then run `make k8s-apps-up APPS="<service>"` and
the same check. Never run `kubectl apply` directly on `k8s/apps`: the files hold a placeholder instead of the image tag.

### NetworkPolicies

**Observed**: the policies were removed twice while their rules were being corrected, and the traffic came back.

```
make k8s-netpol-down
```

The namespace then has no traffic restriction. Put them back with `make k8s-netpol-up`, then run `make k8s-netpol-test`.

### Deployment agent

`tools/deploy-agent.sh` can put the previous images back by itself. It is **not enabled**, and its rollback was only
tested offline (`tools/test-deploy-agent.sh`), **NEVER on the cluster**.

## Failures already met

Start with these, which change nothing:

```
kubectl -n fraud get pods
kubectl -n fraud describe pod -l app=<service>
kubectl -n fraud logs deploy/<service> --tail=40
```

### The API does not answer after a start

`the server is currently unable to handle the request`, for one or two minutes after Docker Desktop restarts. Wait.

### Pods restart a few times at start

- `frontend`: `host not found in upstream "api-gateway"`. It starts before the name of the gateway can be resolved.
- `auth-service`: restarted three times until `postgres` could be resolved.

Both became ready without help. Look further only if the restarts go on once `postgres` and `api-gateway` are ready.

### No backup for the day

On 2026-12-31 the computer was started more than 12 hours after 02:00 UTC, so the CronJob skipped the day. Run
`make k8s-backup-test`. It worked that day.

### An image is missing although the import succeeded

`k3d image import` can print a success while a node has nothing. Never trust its message, ask the nodes:

```
./k8s/scripts/build-backend-images.sh --verify
make k8s-apps-import
```

The second command imports again, and fails if an image is still missing on a node. The frontend image used to break the
import of all the others; the script now imports it separately.

### 503 under load, and transactions that stay `RECEIVED`

On 2026-12-27, three evaluations answered 503 during a burst: `transaction-service` gave up after 3 s, and
`risk-management-service` decided about 4.7 s after reception. Services that had just started are the likely cause; a
second attempt did not reproduce it. The limits were raised to 6 s (risk) and 12 s (gateway).

Nothing finishes such a transaction automatically, and closing its review case does not either. Only the same request,
sent again with the same idempotency key and the same content, can. Do not correct the rows by hand.

### One 500 when a pod is removed

Seen once, on 2026-12-27, during `ha-test.sh`: the gateway reused a connection to a pod that was stopping. The cause is
probable, not proven. Connections now live 4 s at most, less than the 5 s a pod waits before it stops. Sixty later runs
(30 before the change, 30 after) had no failure, so they do not show that it helps. A crash of a pod is not covered.

### A new pod is refused by the NetworkPolicies

Up to about one second after it starts, a new pod can be refused by a service it is allowed to reach. The test jobs and
the backup wait for the port first. A new job must do the same.

### Decisions fall back to `REVIEW`

When the model cannot be reached, `risk-management-service` still answers 200, with `REVIEW` and the reason `FALLBACK`.
The HTTP status shows nothing. `./k8s/scripts/integration-tests.sh --confirm` fails in that case, but it writes durable
data. Look at `ml-service` first.

## Never tested

- The loss of a node, and a power cut.
- The loss of the volume of PostgreSQL or RabbitMQ. Each has a single replica: while it is down, the platform is too.
- A restart of PostgreSQL or RabbitMQ under load, and what happens to the events in progress.
- The restore of the running databases, and a rebuild on another machine.
- The rollback of a backend version, by hand or by the agent.
- The change of a password or of the JWT key.

Tested, for comparison: the removal of one pod of each replicated service, normally and with `--force`, without a failed
request (`./k8s/scripts/ha-test.sh --confirm`, which deletes pods), and the deletion of the PostgreSQL pod without load,
with its data kept (`./k8s/scripts/verify-data-layer.sh --persist`, which interrupts the platform).
