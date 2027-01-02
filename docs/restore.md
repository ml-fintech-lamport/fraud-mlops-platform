# Restore the databases

`k8s/scripts/restore-backup.sh` puts a backup back: the seven databases, the roles, the MLflow artifacts. Every service
stops during the restore, about three and a half minutes when it was measured, with one replica per service. **Everything written after the backup disappears from
the restored databases**, so use it after a loss or a corruption, not to correct a few rows.

It deletes nothing. The current databases are renamed `<name>_before_<restore id>`; if a step fails, they are put back
and the services start again.

`CONTEXT` is the kubectl context, for example `k3d-fraud`. It is always written out: the script never uses the
current one.

Before it stops anything, the script asks you to type the name of the context. There is no option to skip this.

## 1. Choose the backup

```
k8s/scripts/restore-backup.sh --list CONTEXT
k8s/scripts/restore-backup.sh --check CONTEXT <stamp>
```

`--check` compares the files with their checksums and changes nothing. If the volume of the backups is lost, take an
encrypted copy ([offsite-backup.md](offsite-backup.md)) instead. In your own terminal, with the private key imported
in a `GNUPGHOME` under `/dev/shm` and never on the disk, give the script `-` instead of the stamp, here and in the
next step:

```
gpg --decrypt <stamp>.tar.gpg | k8s/scripts/restore-backup.sh --check CONTEXT -
```

## 2. Restore

**The Secrets are the same** (data lost or damaged, cluster still there):

```
k8s/scripts/restore-backup.sh --confirm CONTEXT <stamp>
```

**The Secrets are new** (new machine, `modules/backend/.env` lost): first install the platform and wait until every
service is ready, so that it creates its accounts with the new passwords. Then:

```
gpg --decrypt <stamp>.tar.gpg | k8s/scripts/restore-backup.sh --confirm CONTEXT - --new-secrets
```

Without `--new-secrets`, nobody can log in and no transaction is evaluated: the backup holds the old password hashes,
and auth-service never changes an existing account. If you forgot it, undo first (step 4), then start again: the option
reads the new hashes in the databases set aside. The accounts that people created themselves keep their old password.

## 3. Check

```
make k8s-data-verify
make k8s-mlflow-verify
make k8s-apps-verify APPS="audit-service auth-service customer-service notification-service ml-service risk-management-service transaction-service api-gateway simulator-control frontend"
./k8s/scripts/integration-tests.sh --confirm
```

These use the current context. The last one writes durable data.

If the backend is newer than the backup, its services migrate their restored database when they start. audit-service
does not: run `make k8s-apps-up APPS=audit-service`, which runs its migration.

## 4. Go back

```
k8s/scripts/restore-backup.sh --undo CONTEXT <restore id>
```

The restore id is printed at the end of the restore. The restored databases are kept, as `<name>_undone_<restore id>`.
The MLflow files that were added stay in the volume.

### If the script was killed

An error or Ctrl+C is handled: the script puts everything back by itself. If it was killed (closed terminal, computer
off, `kill -9`), the services are stopped and the nightly backups suspended. Once `postgres-0` is ready again, run
`--undo` with the restore id, which the script prints **before** it stops the services:

```
== restore <restore id> of backup <stamp> in context CONTEXT
```

It puts the previous databases back if they had been set aside, starts the services and resumes the backups. Without
the id, read it in the names of the databases:

```
kubectl --context CONTEXT -n fraud exec postgres-0 -- psql -U postgres -Atc "select datname from pg_database"
```

If no name contains `_before_`, no database has moved: any id of 14 digits then only starts the services again.
Until `--undo` has run, `/tmp/restore` in the postgres pod still holds the dumps **in clear**.

The databases set aside use space and are in no backup. Nothing removes them: drop them by hand, once you are sure.

## Limits

- **RabbitMQ** is in no backup. Messages still in its queues are delivered when the services start again, even if they
  are about rows that the restored databases do not have. With a new broker, they are lost.
- **A backup holds seven databases dumped one after the other**, not at the same instant. A transaction evaluated during the
  dump can be in one database and not in another.
- The passwords of the databases come from the Secrets of the cluster, never from the backup.

## What was tested

On 2027-01-01, in a throwaway k3d cluster with its own kubeconfig, generated Secrets and one replica per service. The
running cluster was only read, to copy one backup.

| Test | Result |
|---|---|
| Rows and a database deleted, then restore with the same Secrets | every table identical to the moment of the backup; integration tests pass |
| Empty PostgreSQL volume, new Secrets, real backup | without `--new-secrets`, login refused (401); with it, 124 checks and the integration tests pass |
| Broken dump in the middle of a restore | previous databases put back, unchanged, services restarted |
| Undo of a successful restore | previous databases back |
| Unknown context or stamp, damaged archive | refused, nothing changed |

The confirmation, the restart after services that cannot be stopped, and `--undo` after a killed script came later.
They are tested offline only, with a fake `kubectl`: `k8s/scripts/test-restore-backup.sh`.

**Never tested:** a restore on the running cluster `k3d-fraud`, with two replicas per service and messages waiting in
RabbitMQ; a real encrypted copy; a backup older than the backend; another computer.
