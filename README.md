# platform-infra

ArgoCD source of truth for the single-node **dev** data platform at `https://data-dev.pepper.io`.

| Path | Contents |
|---|---|
| `.charts/<svc>/` | Vendored Helm charts (pulled by `scripts/vendor-charts.sh` from `charts.lock.yaml`). Do not edit, except the in-house `.charts/ranger/`. |
| `values/base/`, `values/dev/` | Values layered on top of each chart's own `values.yaml`. |
| `apps/dev/` | ArgoCD Applications (app-of-apps). |
| `manifests/<area>/` | Plain manifests, one ArgoCD Application per folder. |
| `bootstrap/` | Makefile and scripts for cluster bootstrap. |
| `scripts/` | Repo tooling. |
| `samples/` | Sample data loaders (data itself is never committed). |

Upgrading a chart: bump its `version` in `charts.lock.yaml`, run `make -C bootstrap vendor SVC=<svc>`, open a PR.
