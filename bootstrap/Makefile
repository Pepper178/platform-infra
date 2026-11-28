# Bootstrap targets for the dev platform. Run from platform-infra/bootstrap/ (or `make -C bootstrap ...`).
SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
ROOT := $(abspath $(CURDIR)/..)
SVC ?=
LOAD_DATE ?= $(shell date +%F)

# k3s: pinned version; data dir on the large disk (images + local-path PVs live under it).
K3S_VERSION ?= v1.37.2+k3s1
K3S_DATA_DIR ?= /data/k3s
export KUBECONFIG ?= /etc/rancher/k3s/k3s.yaml

.PHONY: help cluster ca argocd root vault-init vault-unseal helm-up seed-samples vendor

help:
	@echo "targets: cluster ca argocd root vault-init vault-unseal helm-up SVC=<svc> seed-samples [LOAD_DATE=yyyy-mm-dd] vendor [SVC=<svc>]"

cluster:       ## task 01: install k3s (Traefik disabled). Asks for sudo.
	curl -sfL https://get.k3s.io | \
	  INSTALL_K3S_VERSION="$(K3S_VERSION)" \
	  INSTALL_K3S_EXEC="--disable=traefik --write-kubeconfig-mode=644 --data-dir=$(K3S_DATA_DIR)" \
	  sh -
	@echo "waiting for the node to be Ready..."
	@for i in $$(seq 1 60); do kubectl get nodes 2>/dev/null | grep -q ' Ready ' && break; sleep 5; done
	kubectl wait --for=condition=Ready node --all --timeout=300s
	kubectl get nodes -o wide
	kubectl get storageclass
	@echo
	@echo "kubeconfig: $(KUBECONFIG)  (add 'export KUBECONFIG=$(KUBECONFIG)' to ~/.bashrc)"

ca:            ## task 01: create Pepper Root CA in bootstrap/ca/
	@echo "ca: not implemented yet (task 01)"; exit 1

argocd:        ## task 02: install ArgoCD from .charts/argo-cd
	@echo "argocd: not implemented yet (task 02)"; exit 1

root:          ## task 02: apply the app-of-apps root Application
	@echo "root: not implemented yet (task 02)"; exit 1

vault-init:    ## task 03: init/unseal Vault, write all secrets (idempotent)
	@echo "vault-init: not implemented yet (task 03)"; exit 1

vault-unseal:  ## task 03: unseal Vault from bootstrap/.vault-keys.json
	@echo "vault-unseal: not implemented yet (task 03)"; exit 1

seed-samples:  ## task 09: load Olist sample data
	@echo "seed-samples: not implemented yet (task 09)"; exit 1

vendor:        ## re-vendor all charts, or one with SVC=<svc>
	$(ROOT)/scripts/vendor-charts.sh $(SVC)

helm-up:       ## manual deploy: make helm-up SVC=<svc>
	@test -n "$(SVC)" || { echo "usage: make helm-up SVC=<svc>"; exit 1; }
	@test -d "$(ROOT)/.charts/$(SVC)" || { echo "no chart .charts/$(SVC)"; exit 1; }
	source $(ROOT)/scripts/namespaces.sh; ns=$$(svc_namespace $(SVC)); \
	args=(); for l in base dev; do f=$(ROOT)/values/$$l/$(SVC).yaml; [[ -f $$f ]] && args+=(-f $$f); done; \
	helm upgrade --install $(SVC) $(ROOT)/.charts/$(SVC) -n $$ns --create-namespace "$${args[@]}"
