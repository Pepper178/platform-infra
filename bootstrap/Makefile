# Bootstrap targets for the dev platform. Run from platform-infra/bootstrap/ (or `make -C bootstrap ...`).
SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
ROOT := $(abspath $(CURDIR)/..)
SVC ?=
HOST ?=
REPO_URL ?=
DAGS_REPO_URL ?=
REVISION ?=
TITLE ?=
LOAD_DATE ?= $(shell date +%F)

# k3s: pinned version; data dir on the large disk (images + local-path PVs live under it).
K3S_VERSION ?= v1.37.2+k3s1
K3S_DATA_DIR ?= /data/k3s
# Every image comes from GHCR; k3s system images too (ghcr.io/pepper178/rancher/...).
SYSTEM_REGISTRY ?= ghcr.io/pepper178
export KUBECONFIG ?= /etc/rancher/k3s/k3s.yaml

.PHONY: help env cluster registry ca argocd root vault-init vault-unseal vault-backup stop start helm-up seed-samples vendor

help:
	@echo "targets: env HOST=<host> cluster registry ca argocd root vault-init vault-unseal vault-backup stop [YES=1] [NO_BACKUP=1] start helm-up SVC=<svc> seed-samples [LOAD_DATE=yyyy-mm-dd] vendor [SVC=<svc>]"

env:           ## first: write platform.env, the values of this installation: make env HOST=data.example.com
	@HOST="$(HOST)" REPO_URL="$(REPO_URL)" DAGS_REPO_URL="$(DAGS_REPO_URL)" REVISION="$(REVISION)" TITLE="$(TITLE)" $(CURDIR)/platform-env.sh

cluster:       ## task 01: install k3s (Traefik disabled, system images from GHCR). Asks for sudo.
	@sudo test -f /etc/rancher/k3s/registries.yaml || $(CURDIR)/registry.sh
	curl -sfL https://get.k3s.io | \
	  INSTALL_K3S_VERSION="$(K3S_VERSION)" \
	  INSTALL_K3S_EXEC="--disable=traefik --write-kubeconfig-mode=644 --data-dir=$(K3S_DATA_DIR) --system-default-registry=$(SYSTEM_REGISTRY)" \
	  sh -
	@echo "waiting for the node to be Ready..."
	@for i in $$(seq 1 60); do kubectl get nodes 2>/dev/null | grep -q ' Ready ' && break; sleep 5; done
	kubectl wait --for=condition=Ready node --all --timeout=300s
	kubectl get nodes -o wide
	kubectl get storageclass
	@echo
	@echo "kubeconfig: $(KUBECONFIG)  (add 'export KUBECONFIG=$(KUBECONFIG)' to ~/.bashrc)"

registry:      ## node pull credentials, only for private GHCR images (from Vault, else prompt; empty = none); RESTART_K3S=1 to apply now
	$(CURDIR)/registry.sh

ca:            ## task 01: create Pepper Root CA in bootstrap/ca/ (idempotent)
	$(CURDIR)/make-ca.sh

argocd:        ## task 02: install ArgoCD from .charts/argo-cd + read-only repo credential (once)
	$(CURDIR)/argocd.sh

root:          ## task 02: apply the app-of-apps root Application with the values of platform.env (again after changing them)
	source $(ROOT)/scripts/platform-env.sh; render_apps -s templates/root.yaml | kubectl apply -f -

vault-init:    ## task 03: init/unseal Vault, write all secrets (idempotent; prompts for the GHCR token)
	$(CURDIR)/vault-init.sh

vault-unseal:  ## task 03: unseal Vault from bootstrap/.vault-keys.json
	$(CURDIR)/vault-unseal.sh

vault-backup:  ## Vault raft snapshot now -> bootstrap/vault-snapshots/ (VAULT_BACKUP_DIR=...); copy it off the machine
	$(CURDIR)/vault-backup.sh

stop:          ## shut the platform down cleanly (Vault snapshot, drain, stop k3s); data kept. Asks first (YES=1 skips). sudo
	K3S_DATA_DIR=$(K3S_DATA_DIR) $(CURDIR)/stop.sh

start:         ## start after make stop or a reboot: k3s, uncordon, unseal Vault, wait until all apps are Healthy. sudo
	$(CURDIR)/start.sh

seed-samples:  ## task 09: Olist sample data -> sample_olist + ldz (LOAD_DATE=yyyy-mm-dd, default today)
	LOAD_DATE=$(LOAD_DATE) $(ROOT)/scripts/seed-samples.sh

vendor:        ## re-vendor all charts, or one with SVC=<svc>
	$(ROOT)/scripts/vendor-charts.sh $(SVC)

helm-up:       ## manual deploy: make helm-up SVC=<svc>
	@test -n "$(SVC)" || { echo "usage: make helm-up SVC=<svc>"; exit 1; }
	@test -d "$(ROOT)/.charts/$(SVC)" || { echo "no chart .charts/$(SVC)"; exit 1; }
	source $(ROOT)/scripts/namespaces.sh; source $(ROOT)/scripts/platform-env.sh; ns=$$(svc_namespace $(SVC)); \
	args=(); for l in base dev; do f=$(ROOT)/values/$$l/$(SVC).yaml; [[ -f $$f ]] && args+=(-f $$f); done; \
	helm upgrade --install $(SVC) $(ROOT)/.charts/$(SVC) -n $$ns --create-namespace "$${args[@]}" -f <(app_values $(SVC))
