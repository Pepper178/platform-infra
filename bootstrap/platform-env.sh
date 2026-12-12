#!/usr/bin/env bash
# make env HOST=<host>: write bootstrap/platform.env (gitignored), the values that differ per installation. Every other
# target and scripts/ read it; `make root` passes it to ArgoCD. Re-run with another HOST to change it, then `make root`.
# Optional: REPO_URL, DAGS_REPO_URL, REVISION, TITLE. Defaults: this clone's `origin`, platform-dags next to it, main.
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILE="$DIR/platform.env"
new_host="${HOST:-}" new_repo="${REPO_URL:-}" new_dags="${DAGS_REPO_URL:-}" new_rev="${REVISION:-}" new_title="${TITLE:-}"
HOST="" REPO_URL="" DAGS_REPO_URL="" REVISION="" TITLE=""
# shellcheck source=/dev/null
[[ -f "$FILE" ]] && source "$FILE"
HOST="${new_host:-$HOST}"; HOST="${HOST,,}"
[[ -n "$HOST" ]] || { echo "usage: make env HOST=data.example.com [TITLE='...'] [REVISION=main]" >&2; exit 1; }
# a DNS name with at least one dot, no scheme, port or path (64 characters: the limit of a certificate's common name)
[[ ${#HOST} -le 64 && "$HOST" =~ ^([a-z0-9]([a-z0-9-]*[a-z0-9])?\.)+[a-z]([a-z0-9-]*[a-z0-9])?$ ]] \
  || { echo "env: HOST must be a plain DNS name such as data.example.com (no https://, port or path): $HOST" >&2; exit 1; }
REPO_URL="${new_repo:-${REPO_URL:-$(git -C "$DIR" remote get-url origin)}}"
DAGS_REPO_URL="${new_dags:-${DAGS_REPO_URL:-${REPO_URL/platform-infra/platform-dags}}}"
[[ "$DAGS_REPO_URL" != "$REPO_URL" ]] || { echo "env: cannot derive the platform-dags address from $REPO_URL, set DAGS_REPO_URL" >&2; exit 1; }
REVISION="${new_rev:-${REVISION:-main}}"
TITLE="${new_title:-${TITLE:-Data platform}}"
{
  echo "# Values of this installation, written by \`make env\`. After a change: make root"
  for v in HOST REPO_URL DAGS_REPO_URL REVISION TITLE; do printf '%s=%q\n' "$v" "${!v}"; done
} > "$FILE"
cat "$FILE"
