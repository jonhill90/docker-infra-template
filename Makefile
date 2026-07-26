# Convenience wrappers for local use.
#
# The scripts are canonical — on the host or in CI, call `bash scripts/*.sh`
# directly. Nothing here does anything the scripts do not.

.DEFAULT_GOAL := help
.PHONY: help preflight validate verify-functional verify-dns render bootstrap deploy deploy-all verify \
        health ps logs restart down reset backup backup-list backup-prune restore \
        secrets-init secrets-view secrets-update secrets-edit lint clean

STACK ?= edge
# down/reset default to every stack; pass STACK_ARG=<name> to scope them
STACK_ARG ?=

help: ## Show this help
	@echo "docker-infra-template"
	@echo ""
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "  \033[32m%-18s\033[0m %s\n", $$1, $$2}'
	@echo ""
	@echo "  Most targets take STACK=<name> (default: $(STACK))"

# --- Validation -------------------------------------------------------------

preflight: ## Validate configuration before deploying
	@bash scripts/preflight.sh

validate: ## Static validation (compose, config surface, render)
	@bash scripts/validate.sh

verify-functional: ## Full functional matrix on the local Docker daemon (~6 min)
	@bash scripts/verify-functional.sh

verify-dns: ## Verify the DNS-01 sidecar, including real ACME issuance via Pebble
	@bash scripts/verify-dns-httpreq.sh

lint: ## Shellcheck the scripts
	@shellcheck -x --severity=error scripts/*.sh && echo "shellcheck clean"

render: ## Render templated config from .env
	@bash scripts/render.sh

# --- Deployment -------------------------------------------------------------

bootstrap: ## Bootstrap a host — make bootstrap HOST=<ip>
	@test -n "$(HOST)" || { echo "HOST is required: make bootstrap HOST=<ip>"; exit 1; }
	@bash scripts/bootstrap.sh $(HOST)

deploy: ## Deploy one stack — make deploy STACK=<name>
	@bash scripts/deploy.sh $(STACK)

deploy-all: ## Deploy every stack
	@bash scripts/deploy.sh all

verify: ## Check a stack is healthy — make verify STACK=<name>
	@bash scripts/deploy.sh verify $(STACK)

# --- Operations -------------------------------------------------------------

health: ## Health check everything that ships
	@bash scripts/ops.sh health

ps: ## List this project's containers
	@bash scripts/ops.sh ps

logs: ## Tail a container — make logs CONTAINER=<name>
	@test -n "$(CONTAINER)" || { echo "CONTAINER is required: make logs CONTAINER=<name>"; exit 1; }
	@bash scripts/ops.sh logs $(CONTAINER)

restart: ## Restart a stack — make restart STACK=<name>
	@bash scripts/ops.sh restart $(STACK)

down: ## Stop containers and networks. Volumes are KEPT.
	@bash scripts/ops.sh down $(STACK_ARG)

reset: ## down, then DELETE this project's volumes (destructive, prompts)
	@bash scripts/ops.sh reset $(STACK_ARG)

# --- Backups ----------------------------------------------------------------

backup: ## Back up every volume
	@bash scripts/backup.sh backup all

backup-list: ## List backup archives
	@bash scripts/backup.sh list

backup-prune: ## Delete old archives
	@bash scripts/backup.sh prune

restore: ## Restore a volume — make restore VOLUME=<v> ARCHIVE=<path>
	@test -n "$(VOLUME)" -a -n "$(ARCHIVE)" || { echo "VOLUME and ARCHIVE are required"; exit 1; }
	@bash scripts/backup.sh restore $(VOLUME) $(ARCHIVE)

# --- Secrets ----------------------------------------------------------------

secrets-init: ## Generate the age keypair and .sops.yaml
	@bash scripts/secrets.sh init

secrets-view: ## View secrets — make secrets-view [KEY=<key>]
	@bash scripts/secrets.sh view $(KEY)

secrets-update: ## Set a secret — make secrets-update KEY=<k> VALUE=<v>
	@test -n "$(KEY)" -a -n "$(VALUE)" || { echo "KEY and VALUE are required"; exit 1; }
	@bash scripts/secrets.sh update $(KEY) $(VALUE)

secrets-edit: ## Edit secrets in $$EDITOR
	@bash scripts/secrets.sh edit

# --- Housekeeping -----------------------------------------------------------

clean: ## Remove rendered config (regenerated on next deploy)
	@rm -rf config/edge/dynamic/rendered config/observability/prometheus/rendered
	@echo "Removed rendered config."
