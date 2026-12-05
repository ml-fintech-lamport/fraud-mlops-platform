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
