# platform-infra

GitOps source of truth for the single-node **dev** data platform at **`https://data-dev.pepper.io`**.
ArgoCD syncs `main` of this repo; everything running in the cluster is declared here.

Related repos:
[platform-images](https://github.com/Pepper178/platform-images) (every container image, built and pushed to GHCR) ·
[platform-dags](https://github.com/Pepper178/platform-dags) (Airflow DAGs and dbt projects).

---

## 1. What runs where

| Component | Namespace | URL / endpoint | Sync wave |
|---|---|---|---|
| Namespaces | (cluster) | | -10 |
| Traefik (ingress, TCP 9030) | `ingress` | `https://data-dev.pepper.io` | 0 |
| cert-manager | `cert-manager` | | 0 |
| ArgoCD | `argocd` | `/argocd` | 0 |
| Shared Traefik middlewares, IngressRoutes | (several) | | 1 |
| Vault (KV v2 at `platform/`) | `vault` | internal `vault.vault:8200` | 5 (manual gate: `make vault-init`) |
| External Secrets + per-namespace `SecretStore vault` | `external-secrets` | | 10 |
| Root CA, ClusterIssuer `pepper-ca`, host cert, trust-manager, CoreDNS rewrite | `cert-manager`, `ingress`, `kube-system` | | 12 |
| CloudNativePG operator | `cnpg-system` | | 15 |
| Postgres `platform-pg` (+ PgBouncer `platform-pg-pooler-rw`) | `platform-db` | internal `platform-pg-rw.platform-db:5432` | 20 |
| Keycloak (realm `pepper`) | `keycloak` | `/auth` | 22 |
| Silo (S3, pgsty MinIO fork) | `storage` | console `/silo` (admin LAN), S3 internal `silo.storage:9000` | 25 |
| Apache Polaris (Iceberg REST catalog `warehouse`) | `polaris` | `/polaris` (API only) | 30 |
| Apache Ranger | `ranger` | `/ranger` | 40 |
| StarRocks (shared-data, FE + CN) | `starrocks` | MySQL `data-dev.pepper.io:9030`, FE UI `/starrocks` (admin LAN) | 50 |
| Airflow 3 | `airflow` | `/airflow` | 60 |

Data layout:

- Postgres databases: `airflow`, `polaris`, `ranger`, `keycloak` (one role each) and `sample_olist` (sample source).
- Silo buckets: `warehouse` (Iceberg, layers as namespaces `stg/marts/cube/rpt`), `ldz` (landed raw files),
  `starrocks-data` (StarRocks storage volume), `airflow-logs`, `dbt-artifacts` (+ nightly Postgres dumps).
- StarRocks catalogs: `warehouse` (Iceberg via Polaris), `raw_olist` (JDBC to `sample_olist`), database `raw_ldz`
  (views over `FILES()` on `s3://ldz`).

People log in through **Keycloak** (realm `pepper`, groups `platform-admins`, `data-engineers`, `analysts`).
Local admin accounts exist only where a service can't disable them; their passwords are break-glass in Vault.

---

## 2. Repository layout

| Path | Contents | Edit? |
|---|---|---|
| `charts.lock.yaml` | Every Helm chart, pinned (repo, chart, version). | yes |
| `.charts/<svc>/` | Vendored charts, pulled by `scripts/vendor-charts.sh`. The directory *is* the chart. | **no** (except in-house `.charts/ranger/`) |
| `values/base/<svc>.yaml` | Our settings on top of the chart's own `values.yaml`. Image **repositories** live here. | yes |
| `values/dev/<svc>.yaml` | Dev overrides. Image **tags** and resources live here. | yes |
| `apps/dev/` | ArgoCD Applications (app-of-apps; `root.yaml` manages the rest). | yes |
| `manifests/<area>/` | Plain manifests, one Application `manifests-<area>` per folder (kustomize when a `kustomization.yaml` exists). | yes |
| `bootstrap/` | Makefile + scripts to build the platform from an empty machine. See [bootstrap/README.md](bootstrap/README.md). | yes |
| `scripts/` | Repo tooling (vendoring, rendering, CI checks, sample data). | yes |
| `samples/olist/` | Sample-data schema. The data itself (`samples/.data/`) is never committed. | yes |
| `images.lock.yaml` | Latest image pushed by platform-images CI, per package. Written by CI; ArgoCD ignores it. | no |

Values layering for every chart: `.charts/<svc>/values.yaml` → `values/base/<svc>.yaml` → `values/dev/<svc>.yaml`.
ArgoCD Applications use multi-source with a `$values` ref to this repo.

Service → namespace map (used by scripts and `make helm-up`): [scripts/namespaces.sh](scripts/namespaces.sh).

---

## 3. Tools you need

`kubectl`, `helm` **v3.22**, `yq` **v4** (mikefarah), `git`, `gh` (logged in), `docker`, `jq`, `openssl`, `make`.
Cluster access: `export KUBECONFIG=/etc/rancher/k3s/k3s.yaml` on the node (or a copy of it on your machine).

Hosts entry on every machine that opens the UIs (or an internal DNS record):

```
192.168.254.100  data-dev.pepper.io
```

Import `bootstrap/ca/pepper-root-ca.crt` into your OS/browser trust store (`make ca` prints how).
Admin-only routes (`/silo`, `/starrocks`, TCP 9030) are allowed from `192.168.254.0/24` and the node itself
(`manifests/routing/middlewares.yaml`).

---

## 4. Building the platform from scratch

Run from `bootstrap/` on the node (details, DNS and user setup: [bootstrap/README.md](bootstrap/README.md)):

| Step | Command | What it does |
|---|---|---|
| 1 | `make cluster` | Writes GHCR pull credentials for containerd (`make registry`), installs pinned k3s (Traefik disabled, data in `/data/k3s`, system images from `ghcr.io/pepper178`). Needs sudo. |
| 2 | `make ca` | Creates `Pepper Root CA` in `bootstrap/ca/` (gitignored). Never overwrites an existing CA. |
| 3 | `make argocd` | Installs ArgoCD and its read-only deploy key for this repo. |
| 4 | `make root` | Applies the app-of-apps; ArgoCD deploys everything wave by wave. |
| 5 | `make vault-init` | Initialises/unseals Vault, generates every secret, writes policies/roles. Prompts for the GHCR read token. Safe to re-run. |
| 6 | `make seed-samples` | Loads the Olist sample data (needs a Kaggle token; see section 9). |

After a node reboot: **`make vault-unseal`** (everything else recovers by itself).

> Back up `bootstrap/.vault-keys.json` (Vault unseal key + root token) and `bootstrap/ca/` in a password manager.
> Both are gitignored and exist only on the node.

---

## 5. Everyday changes

All changes go through a pull request to `main`. CI must pass (section 8); then merge and ArgoCD applies it
(it polls Git about every 3 minutes; force it with `kubectl -n argocd annotate app <name> argocd.argoproj.io/refresh=hard --overwrite`).

### Change a setting of a service
Edit `values/base/<svc>.yaml` (or `values/dev/` for dev-only values). **Read `.charts/<svc>/values.yaml` for the
exact key names first** — never guess keys. Render locally: `scripts/render-charts.sh <svc>`.

### Upgrade a chart
1. Bump `version` in `charts.lock.yaml` (note the date in the comment).
2. `make -C bootstrap vendor SVC=<svc>` and commit the whole `.charts/<svc>/` diff.
3. Diff the chart's `values.yaml` for renamed keys; adjust `values/`.
4. If the chart's default image changed, mirror the new image first (see "Images" below).

### Add a new service
1. Add it to `charts.lock.yaml`, vendor it, add its namespace to `scripts/namespaces.sh` and `manifests/namespaces/`.
2. Mirror every image it uses into platform-images (`mirror/<name>/Dockerfile`), then point `values/` at `ghcr.io/pepper178/...`.
3. Write `values/base/<svc>.yaml` + `values/dev/<svc>.yaml`; disable bundled databases/Redis (one Postgres rule).
4. Add `apps/dev/<svc>.yaml` (copy an existing one; set `sync-wave`, namespace, `releaseName`).
5. Secrets: add Vault paths (section 6), an ExternalSecret in `manifests/secrets/<ns>.yaml`.
6. Route: an IngressRoute in `manifests/routing/` under its own path (prefer the app's native base path; use a
   Traefik `stripPrefix` middleware only if the app has none).

### Images (all from `ghcr.io/pepper178`)
The cluster pulls **only** from GHCR (CI step `check-images` fails anything else). Images are built in
[platform-images](https://github.com/Pepper178/platform-images). A merge there opens **one PR here**
(`chore(images): bump from platform-images <sha>`) that updates every reference; merge it to roll out.
To pin a tag by hand, edit `values/dev/<svc>.yaml` (`image.tag`) or the full `image:` line in `manifests/`;
list available tags with `gh api /user/packages/container/<name>/versions -q '.[].metadata.container.tags[]'`.
Find where an image is used: `grep -rn 'ghcr.io/pepper178/<name>' values manifests`.

### Init / bootstrap Jobs
Every bootstrap step is an ArgoCD hook Job (`PreSync`/`PostSync`, `hook-delete-policy: BeforeHookCreation`) and
must be safe to re-run: `keycloak-config-cli`, `polaris-admin-bootstrap`, `polaris-bootstrap`, `starrocks-init`,
`ranger-init`, `airflow-pools`. They run again on every sync of their app. Hooks run only inside a sync operation, and
ArgoCD does not count hooks as app resources: an app holding **only** hooks is Synced from the start and its hooks
never fire. Always ship the hook's input as a normal resource (ConfigMap) in the same app; changing it then
triggers a sync and the hook. Jobs that connect to Postgres or other protected
services must retry their first connection: NetworkPolicy rules need a few seconds to admit a new pod.

---

## 6. Secrets

- **Nothing secret goes in Git** (gitleaks runs in CI). Values live in **Vault** (KV v2, mount `platform/`),
  generated by `make vault-init`, and reach pods as Kubernetes Secrets through **External Secrets**.
- Paths: `platform/db/<db>`, `platform/silo/<user>`, `platform/polaris/<principal>`, `platform/starrocks/<user>`,
  `platform/airflow/*`, `platform/ranger/*`, `platform/keycloak/*`, `platform/pki/root-ca`, `platform/github/ghcr-pull`.
- Each namespace has a `SecretStore vault` (Kubernetes auth, role = namespace, ServiceAccount `vault-auth`,
  audience `vault`). The Vault policy for a namespace allows `platform/<ns>/*` plus the shared paths listed in
  `bootstrap/vault-init.sh` (`SHARED=...`). A store cannot read another namespace's secrets.
- **Add a secret:** add its generation to `bootstrap/vault-init.sh` (it never overwrites existing values), extend
  the namespace's shared paths if needed, re-run `make vault-init`, then add an `ExternalSecret`.
- **Rotate a secret:** write the new value in Vault (pass JSON on stdin so no newline sneaks in, e.g.
  `vault kv patch -mount=platform db/airflow - <<<'{"password":"..."}'`); ESO picks it up within its refresh
  interval (5 min for DB roles), CNPG re-applies role passwords automatically.
- Break-glass logins (avoid day to day): Keycloak `keycloak/admin`, Silo `silo/root`, Polaris `polaris/root`,
  StarRocks `starrocks/root`, Ranger `ranger/admin`. Vault root token: `bootstrap/.vault-keys.json`.

Read a value (on the node):
`kubectl -n <ns> get secret <name> -o jsonpath='{.data.<key>}' | base64 -d`

---

## 7. Common tasks per service

| Task | How |
|---|---|
| Add a user | Keycloak admin console, realm `pepper` (steps in [bootstrap/README.md](bootstrap/README.md)). Users are never in Git. |
| Change realm, groups, OIDC clients | `manifests/keycloak/realm-pepper.yaml` (applied by keycloak-config-cli; groups not listed are removed). Client secrets come from Vault via `$(env:<CLIENT>_CLIENT_SECRET)`. |
| ArgoCD access | `values/base/argo-cd.yaml` `configs.rbac` (`platform-admins` → admin, `data-engineers` → read-only). Local admin is disabled. |
| New Postgres database/role | `values/base/cnpg-cluster.yaml` `cluster.roles` + `manifests/postgres/databases.yaml` + `role-secrets.yaml` + Vault `platform/db/<db>`. `pg_hba` only allows each role into the database with its own name (`sameuser`). |
| New bucket / S3 user | `values/base/silo.yaml` (`buckets`, `policies`, `users`) + Vault `platform/silo/<user>`. |
| Polaris catalog roles / principals | `manifests/polaris/polaris-bootstrap.py`. New principals' credentials are written back to Vault. |
| StarRocks native users, catalogs, raw views, security integrations | `manifests/starrocks/starrocks-init.sh`. Quote the reserved word `` `cube` ``. Never `ALTER CATALOG` (see Troubleshooting); credential changes recreate the catalog automatically. |
| Who may read/write what in StarRocks | Ranger policies in `.charts/ranger/files/policies/*.json` (see *Data access* below). No `GRANT`s. |
| New raw source | JDBC: a `CREATE EXTERNAL CATALOG` in `starrocks-init.sh` (driver is in the FE and CN images). Files: land them in `ldz` with a stamped `load_date` column and add a view (see the note in `starrocks-init.sh`). |
| Airflow access per group | Keycloak client roles of `airflow` on each group in `realm-pepper.yaml` (`platform-admins` → Admin, `data-engineers` → User, `analysts` → Viewer). Permissions/policies are created by the `airflow-keycloak-authz` PostSync Job (provider CLI `create-all`, then both decision strategies set to AFFIRMATIVE). |
| DAGs and dbt models | Live in [platform-dags](https://github.com/Pepper178/platform-dags); Airflow git-syncs its branch `deploy/dev` (main + dbt manifest, written by its CI). No change here needed. |
| Airflow pools | `manifests/airflow/airflow-pools-configmap.yaml` (`pools.json`); the `airflow-pools` PostSync Job imports it on every change. |
| Backups | CronJob `pg-dump-nightly` (02:00 UTC) → `s3://dbt-artifacts/backups/<db>/<date>.sql.gz`, newest 7 kept. Run now: `kubectl -n platform-db create job --from=cronjob/pg-dump-nightly pgdump-manual`. |

### Data access: Ranger + StarRocks

StarRocks authorizes every statement with **Apache Ranger** (fe.conf `access_control = ranger`, external catalogs
`"catalog.access.control" = "ranger"`). Ranger service `starrocks_dev`, policies from Git:

| Who | Access |
|---|---|
| `platform-admins`, native `root` | everything (all catalogs, system, storage volumes, ...) |
| native `dbt` (Airflow/Cosmos) | read `raw_olist`, `default_catalog.raw_ldz`; everything in `warehouse` |
| `data-engineers` | read every table and view (incl. `raw_ldz`); no writes |
| `analysts` | read `warehouse.cube` and `warehouse.rpt` only |

- **Change a policy:** edit `.charts/ranger/files/policies/*.json`, PR, merge. ArgoCD syncs `ranger`; the
  `ranger-init` PostSync Job creates/updates policies by name and **deletes policies not in Git** (UI edits are
  overwritten). The FE polls Ranger every 30 s. Each file groups policies by resource level; Ranger allows each
  access type only on one level (`usage`: catalog, `create table`: database, `insert`/`delete`/`drop`: table,
  `select`: column or view) and rejects two policies with identical resources, so add principals to the existing
  policy instead of copying it.
- **Users and groups** come from Keycloak: CronJob `ranger-usersync` (every 15 min) mirrors users, groups and
  memberships into Ranger; the FE plugin reads memberships from Ranger's userstore (`use.rangerGroups`). Adding a
  person to a Keycloak group gives SQL access within ~15 min. Run it now:
  `kubectl -n ranger create job --from=cronjob/ranger-usersync usersync-now`. It never deletes Ranger users; leavers
  lose their group memberships.
- **SQL login (people):** Keycloak username + a Keycloak token as credential, over TLS (port 9030 accepts TLS;
  certificate from `pepper-ca`). Get a token with `scripts/starrocks-token.sh` (browser login, device flow, token
  valid ~5 min to connect), then connect with a MySQL OpenID Connect client: mysql 9.2+
  `--authentication-openid-connect-client-id-token-file`, Connector/J 9.1+ (DBeaver) `idTokenFile`, or
  mysql-connector-python 9.x `openid_token_file`. Examples in the script header. Integration `keycloak` (OAuth2
  authorization code) also exists for clients that speak StarRocks' `authentication_oauth2_client`.
  `authentication_chain = native,keycloak_jwt,keycloak`: `root` and `dbt` are native.
- **Audit:** no Solr/Elasticsearch, so the plugin writes decisions as JSON lines to
  `/opt/starrocks/fe/log/ranger-audit/starrocks_ranger_audit.log` in the FE pod (`"result":0` = denied):
  `kubectl -n starrocks exec starrocks-fe-0 -c fe -- grep '"result":0' /opt/starrocks/fe/log/ranger-audit/starrocks_ranger_audit.log | tail`.
- **Ranger UI** `https://data-dev.pepper.io/ranger` (admin LAN): break-glass `admin` (Vault `ranger/admin`) only.
  Ranger 2.9 has no Keycloak/OIDC login (Knox SSO only); look, don't edit: Git is the source of truth.
- **Plugin account:** the FE downloads policies and the userstore as internal Ranger user `starrocks-plugin`
  (Vault `ranger/plugins`, kept in sync by `ranger-init`); Ranger 2.9 refuses anonymous plugin downloads.

---

## 8. CI (`.github/workflows/infra-pr.yml`)

Runs on every PR and on `main`. All jobs are required by branch protection.

| Job | Checks | Run locally |
|---|---|---|
| `charts-verify` | `.charts/` exactly matches `charts.lock.yaml` | `scripts/vendor-charts.sh && git status --porcelain .charts` |
| `lint-template` | `helm lint`/`template` of every chart with values; kustomize build of `manifests/`; every image from `ghcr.io/pepper178/`; kubeconform | `scripts/render-charts.sh && scripts/render-manifests.sh && scripts/check-images.sh` |
| `gitleaks` | no secrets in the PR's commits | `docker run --rm -v "$PWD:/repo" -w /repo ghcr.io/gitleaks/gitleaks:v8.30.1 dir . --config .gitleaks.toml` |
| `hosts` | `values/` references no host other than `data-dev.pepper.io` (cluster-internal names allowed) | `scripts/check-hosts.sh` |

Conventions: small commits, one concern each, conventional messages (`feat(polaris): ...`, `fix(...)`, `chore(...)`);
rebase-merge (linear history). CODEOWNERS covers `values/` and `.charts/`.

---

## 9. Sample data

`make -C bootstrap seed-samples [LOAD_DATE=yyyy-mm-dd]` (default: today) needs a Kaggle credential on your machine
(`~/.kaggle/kaggle.json`, or `KAGGLE_USERNAME`+`KAGGLE_KEY`, or `KAGGLE_API_TOKEN`) and accepted dataset terms for
`olistbr/brazilian-ecommerce` and `olistbr/marketing-funnel-olist`. It reloads `sample_olist` (truncate + copy, safe
to re-run), lands the marketing CSVs in `ldz/olist_marketing/*/load_date=<date>/`, and re-syncs `starrocks-init` so the
`raw_ldz` views cover the new batch. Data licence: CC BY-NC-SA 4.0 (non-commercial); never bake it into an image.

---

## 10. Troubleshooting

| Symptom | Fix |
|---|---|
| Everything with secrets broken after a reboot | `make -C bootstrap vault-unseal` |
| Vault image changed but pod didn't restart | The chart uses `OnDelete`: `kubectl -n vault delete pod vault-0`, then `make vault-unseal`. |
| An app keeps retrying an old commit | A running sync doesn't switch commits. Cancel it: `kubectl -n argocd exec argocd-application-controller-0 -- argocd app terminate-op argocd/<app> --core`; auto-sync then starts on `main`. |
| ExternalSecret stuck in error after Vault was sealed | `kubectl -n <ns> annotate externalsecret <name> force-sync=$(date +%s) --overwrite` |
| A new pod can't reach Postgres for a few seconds | Expected (NetworkPolicy start-up delay); clients must retry. |
| `/silo` blank page | Use `/silo/` (Traefik redirects); the console only works with the trailing slash. |
| Admin route returns 403 from the node | `data-dev.pepper.io` must resolve to `192.168.254.100`, not `127.0.0.1`. |
| `raw_ldz` filter/aggregation on a path column returns nothing | StarRocks 4.1.8 bug with `columns_from_path`; read `load_date` from the file (already done). |
| Airflow pods stuck in `wait-for-airflow-migrations` | Migrations run as an ArgoCD **Sync** hook (`migrateDatabaseJob.useHelmHooks: false`); the chart's Helm post-install hook would deadlock. Re-sync the `airflow` app. |
| Airflow login loops / Keycloak "Invalid redirect uri" | The api-server needs `--proxy-headers` (set in `values/base/airflow.yaml`) so redirect URIs are `https://`. |
| Airflow user gets 403 everywhere | Check the `airflow-keycloak-authz` Job log: resource server and `Admin` permission must be AFFIRMATIVE; the user's group needs an `airflow` client role. |
| Airflow ↔ Keycloak 404 on token calls | `[keycloak_auth_manager] server_url` must end with `/` (python-keycloak drops `/auth` otherwise). |
| git-sync `Load key ... error in libcrypto` | The SSH key lost its final newline; the `airflow-git-sync` ExternalSecret re-adds it. |
| StarRocks FE crash-loops right after a Ranger config change | Parse error in `ranger-starrocks-*.xml` (e.g. `--` inside an XML comment) hides the whole plugin config ("Ranger URL is null"). Check `fe.log` in the FE log volume. |
| `Access denied; you need ... privilege` in StarRocks | Expected when no policy matches. See the audit log (above), then the policy files. New Keycloak group member: wait for `ranger-usersync` or run it now. |
| SQL client: `authentication_openid_connect_client cannot be loaded` / "connection is insecure" | Token logins need a MySQL OpenID Connect client (mysql 9.2+, Connector/J 9.1+, mysql-connector-python 9.x) **and** TLS. |
| Catalog secrets in FE logs | StarRocks 4.1.8 logs all catalog properties in plain text on `ALTER CATALOG` (and on journal replay): starrocks-init never alters catalogs; never do it by hand. Known limitations: the `raw_ldz` view SQL (read-only `ldz-reader` key) is logged when views are created; `fe.audit.log` does not mask `iceberg.catalog.oauth2.credential` (once per `warehouse` catalog creation). Check with `scripts/check-fe-log-secrets.sh` (counts only, exit 1 on anything unexpected). |
| SQL TLS certificate renewed but clients still see the old one | The FE reads its keystore at start: `kubectl -n starrocks delete pod starrocks-fe-0` (yearly). |
| ArgoCD UI shows `ComparisonError` for a service | Its values files don't exist yet (service not built yet) — deploys nothing, harmless. |
