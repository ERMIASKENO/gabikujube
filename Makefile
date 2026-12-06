# Developer entry points. CI runs the same targets, so "works on my machine"
# and "works in the pipeline" mean the same thing.
SERVICES := $(notdir $(wildcard apps/*))
ENV ?= dev

COMPONENTS ?= all

.PHONY: help up down test lint validate render tf-validate tf-plan tf-apply tf-preflight aks-status diagnose refresh-secrets smoke

help:            ## list targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-12s %s\n", $$1, $$2}'

up:              ## run the whole shop locally (http://localhost:8080)
	docker compose up --build -d

down:            ## stop local stack
	docker compose down -v

test:            ## unit tests for every service via its Dockerfile test stage
	@for s in $(SERVICES); do echo "== $$s"; docker buildx build --target test apps/$$s || exit 1; done

lint:            ## shellcheck, yamllint, actionlint, bats
	shellcheck $$(git ls-files '*.sh')
	yamllint -c .yamllint.yaml .
	actionlint
	bats scripts/tests

render:          ## regenerate Argo CD cluster manifests from components.yaml
	scripts/ops/render-cluster-apps.sh

validate:        ## helm template + kustomize build + kubeconform everything
	scripts/ci/validate-k8s.sh

tf-validate:     ## terraform fmt + validate, no Azure access needed
	bash scripts/ops/tf.sh $(ENV) validate

tf-plan:         ## terraform plan, e.g. make tf-plan ENV=dev COMPONENTS=aks,acr (needs az login)
	bash scripts/ops/tf.sh $(ENV) plan $(COMPONENTS)

tf-apply:        ## terraform apply for ENV and COMPONENTS (asks before changing anything)
	bash scripts/ops/tf.sh $(ENV) apply $(COMPONENTS)

tf-preflight:    ## check subscription, region, quota and versions for ENV before deploying
	bash scripts/ops/aks-preflight.sh --env $(ENV)

aks-status:      ## cluster, node pool and add-on status for ENV
	bash scripts/ops/aks-ops.sh status --env $(ENV)

diagnose:        ## why is the cluster of the current kubectl context not synced and healthy (read-only)
	bash scripts/ops/cluster-diagnose.sh

refresh-secrets: ## read every secret from Key Vault again now (after a rotation)
	bash scripts/ops/refresh-secrets.sh

smoke:           ## smoke test an environment, e.g. make smoke ENV=staging
	scripts/ops/smoke-test.sh --base-url https://$(if $(filter prod,$(ENV)),,$(ENV).)shop.example.com
