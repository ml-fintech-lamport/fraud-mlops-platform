# Makefile - helpers for the integration repository.
# RECIPEPREFIX lets us indent recipes with ">" instead of a TAB (copy/paste safe).
.RECIPEPREFIX := >
.DEFAULT_GOAL := help

.PHONY: help doctor init update status

help: ## List available targets
> @grep -E '^[a-zA-Z_-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-10s %s\n", $$1, $$2}'

doctor: ## Check that all required tools are installed
> @./tools/check-tools.sh

init: ## Fetch every submodule at the commit pinned by this repository
> git submodule update --init --recursive

update: ## Move every submodule to the latest commit of its main branch
> git submodule update --init --remote --recursive

status: ## Show the pinned commit of every submodule
> git submodule status

.PHONY: cluster-up cluster-down cluster-test-hpa

cluster-up: ## Create the local k3d cluster "fraud" (does nothing if it exists)
> @k3d cluster list | grep -q '^fraud ' && echo "cluster already exists" || k3d cluster create --config k8s/cluster/k3d-fraud.yaml

cluster-down: ## Delete the local k3d cluster
> k3d cluster delete fraud

cluster-test-hpa: ## Prove that metrics-server and the HPA work
> ./k8s/cluster/hpa-smoke-test.sh

.PHONY: cluster-wait

cluster-wait: ## Wait until the cluster system components are ready
> @for d in coredns metrics-server traefik; do kubectl -n kube-system rollout status deployment/$$d --timeout=240s; done

cluster-test-hpa: cluster-wait

# --- Local docker compose stack: the backend's compose files + our integration override ---
BACKEND_DIR := modules/backend
# Read by "docker compose" everywhere, including inside the backend's own prepare_local.sh
export COMPOSE_FILE     := compose.yaml:compose.console.yaml:$(CURDIR)/compose/compose.integration.yaml
export COMPOSE_PROFILES := apps,console

.PHONY: compose-check compose-config compose-up compose-down compose-reset compose-ps compose-stats compose-smoke

compose-check:
> @test -f $(BACKEND_DIR)/compose.yaml || { echo "ERROR: $(BACKEND_DIR) is empty. Run: make init"; exit 1; }

compose-config: compose-check ## Validate the merged compose configuration
> cd $(BACKEND_DIR) && docker compose config --quiet && echo "compose config OK"

compose-up: compose-check ## Prepare secrets and databases, then start the whole stack
> cd $(BACKEND_DIR) && bash scripts/prepare_local.sh --console && mkdir -p simulator/data && docker compose up -d --build

compose-down: compose-check ## Stop the stack (data volumes are kept)
> cd $(BACKEND_DIR) && docker compose down

compose-reset: compose-check ## Stop the stack and DELETE all local data (asks for confirmation)
> @read -r -p "This deletes ALL local data (volumes). Type yes: " a; if [ "$$a" = "yes" ]; then cd $(BACKEND_DIR) && docker compose down -v; else echo "cancelled"; fi

compose-ps: compose-check ## Show the state of every container
> cd $(BACKEND_DIR) && docker compose ps

compose-stats: ## Show CPU and memory of every container
> docker stats --no-stream --format "table {{.Name}}\t{{.MemUsage}}\t{{.CPUPerc}}"

compose-smoke: compose-check ## Check that the whole stack answers
> ./compose/smoke-test.sh $(BACKEND_DIR)

.PHONY: k8s-preflight k8s-secrets k8s-data-up k8s-data-verify k8s-data-reset

k8s-preflight: ## Read-only checks before deploying the data layer
> ./k8s/scripts/preflight-data.sh $(BACKEND_DIR)

k8s-secrets: ## Create or update the Secrets of namespace fraud from the local backend .env
> ./k8s/scripts/make-secrets.sh $(BACKEND_DIR)

k8s-data-up: ## Deploy namespace, Secrets, PostgreSQL and RabbitMQ
> ./k8s/scripts/apply-data-layer.sh $(BACKEND_DIR)

k8s-data-verify: ## Check PostgreSQL (7 databases) and RabbitMQ
> ./k8s/scripts/verify-data-layer.sh

k8s-data-reset: ## Delete namespace fraud AND all its volumes (asks for confirmation)
> @read -p "Delete namespace fraud and ALL its data? Type yes: " a; [ "$$a" = "yes" ] && kubectl delete namespace fraud

# ---- phase 7c: MLflow server ----
k8s-mlflow-build:
> ./k8s/scripts/build-mlflow-image.sh

k8s-mlflow-up:
> ./k8s/scripts/apply-mlflow.sh

k8s-mlflow-verify:
> ./k8s/scripts/verify-mlflow.sh

k8s-mlflow-user:
> ./k8s/scripts/mlflow-add-user.sh $(MLFLOW_USER)

# ---- phase 7b: application services ----
k8s-apps-build:
> ./k8s/scripts/build-backend-images.sh

k8s-apps-import:
> ./k8s/scripts/build-backend-images.sh --import

k8s-apps-up:
> ./k8s/scripts/apply-apps.sh $(APPS)

k8s-apps-verify:
> ./k8s/scripts/verify-apps.sh $(APPS)

.PHONY: k8s-netpol-up k8s-netpol-test k8s-netpol-down

k8s-netpol-up: ## Apply the NetworkPolicies of the fraud namespace
> kubectl apply -f k8s/network/networkpolicies.yaml

k8s-netpol-test:
> ./k8s/scripts/netpol-test.sh

k8s-netpol-down: ## Roll back: remove every policy of the file
> kubectl delete -f k8s/network/networkpolicies.yaml --ignore-not-found

.PHONY: k8s-ingress-up k8s-ingress-verify k8s-ingress-down

k8s-ingress-up: ## Open the console and the API on localhost:9080 and localhost:9443
> ./k8s/scripts/apply-ingress.sh

k8s-ingress-verify: ## Check what the entry point serves, and what it must not
> ./k8s/scripts/verify-ingress.sh

k8s-ingress-down: ## Roll back: close the entry point
> kubectl --context k3d-$(or $(K3D_CLUSTER),fraud) delete -f k8s/network/ingress.yaml --ignore-not-found

.PHONY: k8s-backup-up k8s-backup-test k8s-backup-export

k8s-backup-up: ## Nightly PostgreSQL and MLflow artifact backup
> ./k8s/scripts/apply-backup.sh

k8s-backup-test:
> ./k8s/scripts/backup-restore-test.sh

k8s-backup-export: ## Copy the backups, encrypted, to OneDrive (docs/offsite-backup.md)
> ./k8s/scripts/backup-export.sh
