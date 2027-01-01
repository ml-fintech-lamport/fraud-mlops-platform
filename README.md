# fraud-mlops-platform
Fraud MLOps platform - role p4

## Deploy a backend by hand

The deployment agent (`tools/deploy-agent.sh`, not enabled) only changes container images. When a backend also
changes a migration or files applied by hand, it logs `MANUAL`, notifies once, and leaves the cluster alone.

Work in the clone that holds `modules/backend/.env`, not in the agent's. `kubectl config current-context` must
print `k3d-fraud`. Keep this order: a service must find its database, its rights and its Secrets when it starts.

1. **Prepare.** If the agent runs, pause it: `touch ~/.local/state/fraud-deploy/pause`. Then take a tested
   backup, because a migration cannot be rolled back, and move to the pinned backend:

   ```
   make k8s-backup-test
   git switch main && git pull --ff-only && git submodule update --init modules/backend
   (cd modules/backend && python3 scripts/init_local_env.py)
   ```

   The last command adds missing credentials and RabbitMQ rights, and keeps the existing passwords.

2. **Data layer and Secrets**: `make k8s-data-up`. It runs `apply-data-layer.sh`, which calls `make-secrets.sh`
   itself; `make k8s-secrets` is enough when only the Secrets changed. Running pods do not see the change:

   - PostgreSQL runs its init SQL on an empty volume only. Restart it, then run the file that changed. `02` and
     `03` skip what exists; `01` does not, so run only its new statements.

     ```
     kubectl -n fraud rollout restart statefulset/postgres
     kubectl -n fraud rollout status statefulset/postgres
     kubectl -n fraud exec postgres-0 -- psql -U postgres -v ON_ERROR_STOP=1 -f /docker-entrypoint-initdb.d/<file>
     ```

   - RabbitMQ reads its settings, users and rights when it starts:
     `kubectl -n fraud rollout restart statefulset/rabbitmq`.

   Each has a single replica: the platform is interrupted while it restarts.

3. **Manifests, then the tag.** Apply first what changed in `k8s/` outside `k8s/apps` (for example
   `make k8s-netpol-up`). Then build and import the images, and deploy:

   ```
   make k8s-apps-import
   make k8s-apps-up APPS="audit-service auth-service customer-service notification-service ml-service risk-management-service transaction-service api-gateway simulator-control"
   ```

   The second command applies each manifest with the new tag, after the audit migration and the ConfigMaps. Never
   run `kubectl apply` on `k8s/apps` directly: the files contain a placeholder instead of the tag. If
   `console-config.json` changed, add `frontend`, then `kubectl -n fraud rollout restart deployment/frontend`.

4. **Check**: `make k8s-data-verify`, `make k8s-apps-verify APPS="..."` with the same list, then
   `./k8s/scripts/integration-tests.sh --confirm`, which writes durable data.

5. **Resume the agent.** If `k8s/` or `tools/` changed, check out the reviewed commit in its clone. Then remove
   `pause`. It must answer `already deployed`.

If a step fails, stop there. Once a migration has run, the previous images may not work with the new schema:
fix it on `main` and deploy forward.

## Off-site backups

See [docs/offsite-backup.md](docs/offsite-backup.md).
