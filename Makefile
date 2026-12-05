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
