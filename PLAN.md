# olympos-ansible Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One `ansible-playbook` run installs or upgrades an Olympos server on a VM, including its Azure Key Vault, identity and Entra app, from a release tag.

**Architecture:** Three plays in `site.yml`: read-only VM facts, control-node work (release verification with cosign, Azure through `az`), VM install. Azure logic is `command: az …` tasks with explicit lookups first; tests run it against a fake `az` that keeps state in a JSON file, and run the server role against local systemd containers over the `community.docker.docker` connection.

**Tech Stack:** ansible-core 2.21, collections ansible.posix, community.general, community.docker (installed); `az` 2.71; cosign; Python 3 stdlib for the fake `az`; ansible-lint.

**Spec:** `DESIGN.md` (same folder). Product facts: `../olympos/docs/install-systemd.md`, `docs/azure.md`, `docs/install.md` › Verifying releases, `deploy/systemd/config.yaml`, `deploy/bicep/keyvault.bicep`.

## Global Constraints

- Folder `projects/olympos-ansible/`, never inside the olympos repo; not a git repo unless the owner makes it one.
- No `az login`/`logout`/`account set`; every `az` call passes `--subscription {{ azure_subscription_id }}` where the command accepts it.
- Never create `olympos-kek`, `olympos-hmac` or `olympos-oidc-client-secret` when they exist, are soft-deleted, or when the VM's `olympos` database has a `goose_db_version` table.
- `no_log: true` on every task that sees the client secret, the HMAC value or the SP PEM.
- Existing vault: read-only checks (RBAC, soft delete, purge protection); stop with the fix, never change it.
- Roles: Crypto User `12338af0-0e69-4776-bea7-57ae8d297424` scoped to the key; Secrets Officer `b86a8fe4-44ce-4948-aee5-eccb2c155cd7` on the vault; Crypto Officer `14b46e9e-c2b7-41b4-b07b-48a6ebf60603` and Secrets Officer for the signed-in user on the vault.
- Graph service principal appId `00000003-0000-0000-c000-000000000000`; the `User.ReadBasic.All` app role id is looked up from its `appRoles` by `value`, never hard-coded.
- KEK: `--kty RSA --size 3072 --ops wrapKey unwrapKey`; vault: `--enable-rbac-authorization true --enable-purge-protection true --retention-days 90 --sku premium`.
- Asset names: deb `olympos-server_<v>-1_<amd64|arm64>.deb`, rpm `olympos-server-<v>-1.<x86_64|aarch64>.rpm`, where `<v>` is the tag without `v` and with `-` → `.` (`v0.1.0-rc.4` → `0.1.0.rc.4`); sums `SHA256SUMS-<amd64|arm64>`.
- cosign identity regexp `^https://github.com/Warewave-Technology/olympos/.github/workflows/release.yml@refs/tags/v`, issuer `https://token.actions.githubusercontent.com`.
- Files on the VM: config `0640 root:olympos`; `/etc/olympos/tls/ui.{crt,key}` `0640 root:olympos`; `/etc/olympos/sp.pem` `0640 root:olympos`; `/etc/olympos/environment` `0640 root:olympos`.
- All user-facing failure messages in English, naming the variable or the command to run.

## Review Focus

1. Re-run after a successful install: every task reports `ok`, not `changed` (test: second run `changed=0` in Task 5 and Task 3).
2. Inventory points at a new, empty vault but the VM already has Olympos data: stop before creating keys (Task 3 test `kek-missing-with-data`).
3. Requested tag older than installed: stop, no package touched (Task 4 test `downgrade-refused`).
4. Pre-release tag (`v0.1.0-rc.4`): asset names with `.rc.4`, upgrade from it to `v0.1.0` takes the dump (Task 2 unit test, Task 5 upgrade test).
5. Role assignment just created, data plane still 403: retried, not failed (Task 3 test with the fake `az` returning `Forbidden` twice).

---

### Task 1: Skeleton, inventory example, README, lint

**Files:**
- Create: `ansible.cfg`, `site.yml`, `inventory/example.yml`, `README.md`, `.gitignore`, `roles/{release,azure,server}/{tasks/main.yml,defaults/main.yml}`, `Makefile`

**Interfaces:**
- Produces: variables exactly as `DESIGN.md` › Inventory variables; play 1 sets host facts `olympos_vm_arch` (`amd64|arm64`), `olympos_vm_family` (`debian|redhat`), `olympos_installed_version` (string or `""`), `olympos_db_has_data` (bool); plays reference roles `release`, `azure`, `server`; tags `release`, `azure`, `server`.
- `make lint` = `ansible-lint` + `ansible-playbook --syntax-check -i inventory/example.yml site.yml`.

- [ ] Write play 1 (gather_facts, `dpkg-query`/`rpm -q` for version, `psql -Atc "select to_regclass('goose_db_version')"` as `postgres` if PostgreSQL is installed), play 2 `hosts: localhost` delegating per target with `hostvars`, play 3 on the VM.
- [ ] `inventory/example.yml`: one host, every variable with a one-line comment, `olympos_azure_vm: true`.
- [ ] README (English): prerequisites (`brew install cosign`, `az login` done by the owner, the Azure rights list from DESIGN), run, upgrade, what is never rotated, how to rotate the client secret by hand.
- [ ] Run `make lint`; expected: no errors.

### Task 2: Release role (control node)

**Files:**
- Create: `roles/release/tasks/main.yml`, `roles/release/defaults/main.yml`, `filter_plugins/olympos.py`, `tests/test_filters.py`

**Interfaces:**
- Consumes: `olympos_version`, `olympos_vm_arch`, `olympos_vm_family`.
- Produces: fact `olympos_package_path` (verified local file), `olympos_package_name`; filter `olympos_asset_version(tag) -> str`, `olympos_package_name(tag, family, arch) -> str`.

- [ ] Test `tests/test_filters.py` (stdlib `unittest`): `olympos_asset_version('v0.1.0') == '0.1.0'`, `('v0.1.0-rc.4') == '0.1.0.rc.4'`; `olympos_package_name('v0.1.0','debian','arm64') == 'olympos-server_0.1.0-1_arm64.deb'`; `('v0.1.0-rc.4','redhat','amd64') == 'olympos-server-0.1.0.rc.4-1.x86_64.rpm'`; a tag without `v` raises.
- [ ] Run `python3 -m unittest tests/test_filters.py`; expected FAIL (module missing). Implement; expected PASS.
- [ ] Tasks: fail early if `cosign` missing (message `install cosign: brew install cosign`); download package, `.sigstore.json` and `SHA256SUMS-<arch>` with `get_url` into `.cache/<tag>/`; checksum via the single grep'd line and `shasum -a 256 -c` (macOS) with `<file>: OK` required; `cosign verify-blob` with the bundle and the identity/issuer from Global Constraints.
- [ ] Verify: `ansible-playbook -i inventory/example.yml site.yml --tags release -e olympos_version=v0.1.0` against a docker host (Task 5 container) ends with `Verified OK` registered and `olympos_package_path` set; a corrupted file in `.cache` (truncate it) fails with the checksum message and is re-downloaded on the next run.

### Task 3: Azure role with the fake `az`

**Files:**
- Create: `roles/azure/tasks/{main,vault,keys,identity,entra,graph}.yml`, `roles/azure/defaults/main.yml`, `tests/fake_az/az` (Python, executable), `tests/azure_cases.yml`, `tests/run_azure_cases.sh`

**Interfaces:**
- Consumes: Azure variables, `olympos_admin_object_ids`, `olympos_db_has_data`, `olympos_azure_vm`, `olympos_sp_cert_path`, `olympos_public_url`.
- Produces facts for play 3: `olympos_tenant_id`, `olympos_app_client_id`, `olympos_identity_client_id` (Azure VM) or `olympos_sp_client_id` (non-Azure), `olympos_kv_name`.
- Fake `az`: state in `$FAKE_AZ_STATE` (JSON), log of every argv to `$FAKE_AZ_LOG`; supports exactly the subcommands the role uses; `FAKE_AZ_FAIL='<substring>:<n>'` makes the first n matching calls fail with `Forbidden`.

- [ ] Write `tests/azure_cases.yml` cases, each = initial state + extra vars + expected outcome:
  - `fresh`: empty state → vault, key, hmac, identity, VM assignment, app (redirect `<publicURL>/auth/callback`, ID tokens on, delegated `openid profile email`, admin consent attempted), client secret, SP with `appRoleAssignmentRequired`, admin assignments, Graph role all created; second run: no create/set/assign calls in the log.
  - `existing-vault-no-purge`: vault with purge protection off → fails with `purge protection is off on <name>`; no write call in the log.
  - `deleted-vault`: name in deleted vaults → fails with `az keyvault recover`.
  - `kek-missing-with-data`: vault exists without key, `olympos_db_has_data=true` → fails, no `key create`.
  - `hmac-soft-deleted`: → fails with `az keyvault secret recover`, no `secret set`.
  - `two-apps-same-name`: → fails asking for `azure_app_client_id`.
  - `client-secret-exists`: → no `ad app credential reset`.
  - `propagation`: `FAKE_AZ_FAIL='keyvault key create:2'` → succeeds after retries.
  - `graph-no-rights`: Graph POST fails `Authorization_RequestDenied` → run succeeds, prints the `az rest` command.
  - `non-azure`: `olympos_azure_vm=false` → SP created, cert added with `--append`, no `vm identity assign`.
- [ ] `tests/run_azure_cases.sh` runs `ansible-playbook site.yml --tags azure` per case with `PATH=tests/fake_az:$PATH` and checks outcome + log; run it, expected: all FAIL (role empty).
- [ ] Implement the role. HMAC: `az keyvault secret set --value "$(openssl rand -hex 32)"` inside one `shell` with `no_log`. Client secret: `az ad app credential reset --append --years 2` piped straight into `az keyvault secret set` in one `shell`, `no_log`. Data-plane calls `retries: 20, delay: 15, until: rc == 0` only when stderr contains `Forbidden`.
- [ ] Run `tests/run_azure_cases.sh`; expected: all PASS.
- [ ] `ansible-playbook --check --tags azure` with the real `az` against the owner's subscription is **not** run without the owner's yes.

### Task 4: Server role

**Files:**
- Create: `roles/server/tasks/{main,postgres,package,config,service}.yml`, `roles/server/templates/config.yaml.j2`, `roles/server/templates/environment.j2`, `roles/server/templates/bind.conf.j2`, `roles/server/handlers/main.yml`

**Interfaces:**
- Consumes: facts from plays 1 and 2, `olympos_package_path`, TLS paths, optional config variables, `olympos_extra_config`.
- Produces: running `olympos-server`, `/readyz` OK (or, in tests, the expected stop).

- [ ] PostgreSQL exactly as `install-systemd.md` §2 per family (EL: PGDG `EL-9-{{ ansible_architecture }}`, `module disable postgresql`, `postgresql16-server postgresql16-contrib postgresql17`, `initdb` only if `PG_VERSION` missing); role and database via `community.general.postgresql_*` is avoided (needs psycopg2) — use `sudo -u postgres psql -Atc` checks then `createuser`/`createdb`.
- [ ] Version compare (`community.general.version_sort` / `version` test on asset versions): newer installed → fail `installed <x> is newer than <tag>: downgrades are not supported`; older → free-space check (`df` vs `pg_database_size*2`) and `pg_dump -Fc` to `/var/lib/olympos/pre-upgrade/<old>-<UTC>.dump`, fail stops before install.
- [ ] Copy package to `/var/tmp`, `apt`/`dnf` install from file.
- [ ] Template: render `deploy/systemd/config.yaml` keys (publicURL, agentGatewayURL, listen incl. `http: ":{{ olympos_ui_port }}"` and TLS files, entra with `clientSecretRef: kv://<vault>/olympos-oidc-client-secret`, `bootstrapAdmins`, keyVault incl. `managedIdentityClientID` only in Azure mode, database, backup, audit, security, optional slack/deadMansSwitch/targetTLS/references) as a dict, `combine(olympos_extra_config, recursive=True)`, `to_nice_yaml`. Change → restart handler; TLS file change → reload handler.
- [ ] `bind.conf.j2` drop-in under `/etc/systemd/system/olympos-server.service.d/` when `olympos_ui_port < 1024`; `daemon_reload`.
- [ ] `sudo -u olympos olympos-server check-config -db` (`become_user: olympos`; skipped only when the test-only `olympos_skip_check_config` is true, default false), then `systemd` enable/start, then `uri http://127.0.0.1:9090/readyz` from the VM with retries 30 × 5 s.

### Task 5: End-to-end on local containers

**Files:**
- Create: `tests/containers/{ubuntu,rocky}/Dockerfile` (as used for the rc.4 fresh install, plus `python3`), `tests/inventory/containers.yml` (connection `community.docker.docker`, fake Azure facts, `olympos_azure_vm: false`, a self-signed cert generated by the test), `tests/run_e2e.sh`

**Interfaces:**
- Consumes: everything above; `tests/fake_az`.

- [ ] `run_e2e.sh`: build and start both containers (`--privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock`), `DOCKER_CONFIG` temp dir; run the playbook with `olympos_version=v0.1.0-rc.4`; expected: everything up to `check-config -db`, which fails with `key vault: read the HMAC secret` (fake vault) — the test asserts that message, then asserts config file mode/owner, TLS files, drop-in present, package version `0.1.0~rc.4-1`.
- [ ] Run again with `-e olympos_skip_check_config=true` (test-only var) to reach the service start, assert unit active-or-restarting and log line `load hmac key`.
- [ ] Upgrade: run with `olympos_version=v0.1.0`; assert a file in `/var/lib/olympos/pre-upgrade/0.1.0~rc.4-1-*.dump` and version `0.1.0-1`.
- [ ] Downgrade: run with `v0.1.0-rc.4` again; assert failure `downgrades are not supported` and version still `0.1.0-1`.
- [ ] Idempotency: run `v0.1.0` again; assert `changed=0` in the recap.
- [ ] Clean up containers and images (only `olympos-ans-*` names). Expected: script exits 0.
