#!/usr/bin/env bash
# make stop: shut the whole platform down cleanly and keep all data; the machine keeps running. Start: make start.
#
#  1. Vault snapshot into bootstrap/vault-snapshots/ (only if Vault is unsealed; skip with NO_BACKUP=1);
#  2. drain the node: every pod stops with SIGTERM and its normal grace period, so Postgres, Vault and the rest shut
#     down cleanly. The node stays cordoned and is marked (annotation data-platform/stopped-by), so nothing restarts;
#  3. stop k3s and the containers left (DaemonSet pods) with k3s-killall.sh. Needs sudo.
#
# Volumes, images and the cluster state stay on disk. Rebooting instead of `make start` also works:
# `make vault-unseal` lifts the cordon. Running tasks (an Airflow dbt run) are cut off and fail.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
K3S_DATA_DIR="${K3S_DATA_DIR:?set by the Makefile}"
MARK=data-platform/stopped-by

node="$(kubectl get nodes -o jsonpath='{.items[0].metadata.name}')" || { echo "stop: cluster not reachable (already stopped?)" >&2; exit 1; }
if [[ "${YES:-}" != 1 ]]; then
  read -r -p "stop: stop the whole platform on node $node? [y/N] " answer
  [[ "$answer" == [yY]* ]] || { echo "stop: cancelled"; exit 1; }
fi
sudo -v   # ask for the password now, not after the drain

if [[ "${NO_BACKUP:-}" != 1 ]]; then
  sealed="$(kubectl -n vault exec vault-0 -- vault status -format=json 2>/dev/null | jq -r .sealed 2>/dev/null || true)"
  if [[ "$sealed" == false ]]; then
    "$HERE/vault-backup.sh" || echo "stop: WARNING: Vault snapshot failed; continuing"
  else
    echo "stop: Vault is not unsealed, no snapshot"
  fi
fi

kubectl annotate node "$node" "$MARK=make-stop" --overwrite >/dev/null
echo "stop: draining $node (every pod stops with its normal grace period; up to 10 minutes)"
started=$SECONDS
if kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --disable-eviction --force --timeout=600s \
    >/dev/null 2>&1; then
  echo "stop: all pods stopped after $((SECONDS - started)) s"
else
  echo "stop: WARNING: drain did not finish in 10 minutes; the remaining pods are stopped hard"
fi

echo "stop: stopping k3s"
sudo systemctl stop k3s
sudo K3S_DATA_DIR="$K3S_DATA_DIR" /usr/local/bin/k3s-killall.sh >/dev/null 2>&1
echo "stop: done; all data is kept. Start again: make -C bootstrap start"
