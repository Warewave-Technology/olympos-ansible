# olympos-ansible — design

Personal Ansible setup that installs an Olympos server (systemd package) on one VM, including the Azure
resources it needs. Not part of the Olympos repository and never committed there.

## Intent

The owner installs Olympos on VMs for themself. Today that means following `docs/azure.md`,
`docs/install.md` §1 and `docs/install-systemd.md` by hand: about forty commands across Azure, Entra and
the VM, several of which must never be repeated (the HMAC key, the KEK). The playbook does all of it from
one inventory: give it a release tag, the VM's IP and the admins' Entra object IDs, and it ends with a
server that answers `/readyz`. Running it again with a newer tag upgrades.

## Goals

- One command: `ansible-playbook -i inventory/<name>.yml site.yml`.
- Input: release tag (`olympos_version`, e.g. `v0.1.0`), target VM address, admin object IDs, Azure names,
  paths to the UI TLS certificate and key on the control node.
- Azure, created if missing: Key Vault (RBAC, soft delete, purge protection, as `deploy/bicep/keyvault.bicep`),
  KEK `olympos-kek` (RSA 3072, wrapKey/unwrapKey), secret `olympos-hmac`, the Entra app registration with
  its client secret in Key Vault (`olympos-oidc-client-secret`), *Assignment required*, the admins assigned
  to the enterprise application.
- Server identity, chosen by the flag `olympos_azure_vm`:
  - `true` (now): a user-assigned managed identity, assigned to the Azure VM;
    `keyVault.managedIdentityClientID` set.
  - `false` (later, a VM outside Azure): a service principal; its certificate (PEM, cert + key) is read
    from a path on the control node, its public part added to the SP, the PEM written to
    `/etc/olympos/sp.pem`, and `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_CERTIFICATE_PATH` to
    `/etc/olympos/environment`; `managedIdentityClientID` empty.
- The server identity gets: *Key Vault Crypto User* on the KEK, *Key Vault Secrets Officer* on the vault,
  and the Microsoft Graph application role `User.ReadBasic.All` (app role assignment on the identity's
  service principal). Graph is called with the server's own credential (`internal/app/app.go`: `d.Cred`),
  not with the Entra app; the public docs say otherwise and are wrong.
- Release verification on the control node before anything is copied: `SHA256SUMS-<arch>` (strict, the
  single file) and `cosign verify-blob` with the `.sigstore.json` bundle and the release workflow identity,
  exactly as `docs/install.md` › Verifying releases.
- VM: PostgreSQL 16 (+ client 17) from PGDG as in `docs/install-systemd.md` (Ubuntu 22.04/24.04, Debian 12,
  Rocky/Alma 9; on EL with `postgresql16-contrib` and `EL-9-$(uname -m)`), role and database `olympos`, the
  package, `/etc/olympos/config.yaml` from a template, UI TLS files to `/etc/olympos/tls/ui.{crt,key}`
  (`0640 root:olympos`), a systemd drop-in with `CAP_NET_BIND_SERVICE` when the UI port is below 1024,
  `sudo -u olympos olympos-server check-config -db`, service enabled and started, wait for `/readyz`.
- Idempotent: a second run with the same inputs changes nothing.
- **The playbook owns `/etc/olympos/config.yaml` completely** (owner's decision): it is rendered from the
  template on every run and never edited by hand. Inventory variables cover Slack (`slack.botTokenRef`)
  and the dead man's switch (`deadMansSwitch.url`); `olympos_extra_config` (a dict) is deep-merged into
  the `olympos:` section for anything else. A config change restarts the service; a changed TLS file only
  reloads it (`systemctl reload`, SIGHUP).
- **Backup before upgrade** (owner's decision): when the VM has an older version than the requested tag,
  check free space on `/var/lib/olympos` (at least twice the database size), then
  `sudo -u olympos pg_dump -Fc olympos` to `/var/lib/olympos/pre-upgrade/<old-version>-<UTC timestamp>.dump`
  (`0600 olympos`). If the dump fails, stop before the package is installed. Old dumps are not deleted.
- **Existing Azure objects are verified, never changed** (owner's decision):
  - Vault exists: check RBAC authorization, soft delete and purge protection; if one is off, stop and say
    which and how to fix it. SKU, network rules and access for others are not touched.
  - A deleted but recoverable vault with that name: stop and print `az keyvault recover` / the choice of
    another name.
  - Entra app: found by display name; exactly one → adopted; more than one → stop and ask for
    `azure_app_client_id` in the inventory (which, when set, always wins over the name).
  - `olympos-oidc-client-secret` exists in the vault → reused, no new client secret.
- **Lost keys never get replaced silently** (my call, from the anti-goal): before creating `olympos-kek` or
  `olympos-hmac`, the play checks whether the VM already has an Olympos database with tables
  (`goose_db_version` in database `olympos`). If it does and a key is missing, stop: new keys would make
  that data unreadable. A key or secret that is deleted but recoverable: stop and print the
  `az keyvault key recover` / `secret recover` command; do not create a new one.
- **Sign-in consent** (my call): the app gets the delegated Graph permissions `openid`, `profile`, `email`
  (what the server requests, `internal/server/auth.go`) and the play tries tenant-wide admin consent. If it
  fails for lack of rights, it continues and prints the command, like the Graph app role step.
  The app gets no Graph application permission.

## Non-goals

- Backup storage (`backup-storage.bicep`), destinations, Slack channels and routes: done in the UI later.
  (The Slack bot token reference and the dead man's switch URL are config keys and are covered above.)
- NSG / firewall rules, DNS records, creating the VM itself.
- Agents in clusters.
- Key Vault private endpoint.
- External PostgreSQL (Azure Database for PostgreSQL) for `site.yml`: it installs with the local database only.
  `recover.yml` (below) can rebuild a server whose database is external.
- Olympos grants beyond `bootstrapAdmins` (other roles are granted in the UI).

## Anti-goals (failures even if everything "works")

- **Rotating anything that already exists.** `olympos-hmac`, `olympos-kek` and the Entra client secret are
  created only when absent; a re-run never replaces them. A new HMAC key breaks stored state; a new KEK
  makes stored credentials and self backups unreadable.
- Touching the owner's local sessions: no `az login`/`logout`, no `az account set` (the subscription is
  passed per command with `--subscription`), no change to Docker/Helm/gh config.
- Secrets in the output or on disk on the control node: `no_log` on every task that handles the client
  secret or the HMAC value; the HMAC value is generated and written in one `az` call and never printed.
- Downgrades: if the VM has a newer version than the requested tag, stop.
- Installing an unverified package.

## Constraints

- Control node: the owner's Mac; Ansible core 2.21, `az` logged in, `cosign` (not installed today:
  the playbook checks and stops with `brew install cosign`). No extra Python packages; no
  `azure.azcollection`.
- The Azure account running it needs: Contributor (or Owner) on the resource group, *User Access
  Administrator* or *Owner* for the role assignments, rights to create app registrations, and *Privileged
  Role Administrator* or *Global Administrator* for the Graph app role assignment. If the Graph step fails
  for lack of rights, the run continues and prints the exact command for an admin to run.
- RBAC on a new vault does not give the creator data-plane rights: the playbook assigns the signed-in user
  *Key Vault Crypto Officer* and *Key Vault Secrets Officer* on the vault and retries data-plane calls
  while the assignment propagates (up to ~5 minutes).
- Target: SSH with a sudo-capable user; Python on the VM (Ansible requirement).
- Asset names: GitHub replaces `~` with `.` in pre-release asset names
  (`olympos-server_0.1.0.rc.4-1_arm64.deb`); finals are `olympos-server_0.1.0-1_amd64.deb`,
  `olympos-server-0.1.0-1.x86_64.rpm`. Arch from the VM's facts.
- Release `publicURL` must be `https`; the UI is served by Olympos itself with the given certificate
  (no reverse proxy).

## Recover (added later)

The owner runs one server replica (Olympos issue #21, closed as not planned): state lives in PostgreSQL, and on
a VM the answer to a lost server is a playbook that rebuilds it. `recover.yml`:

- Input: the inventory of the lost server, with only `ansible_host` changed (and the VM name if the new Azure VM
  has another). `olympos_database` picks the case: `local` (default) or `external` with
  `olympos_database_dsn_ref` (`kv://<vault>/<secret>`, an existing secret; never read by the playbook).
- Plays: `facts.yml` (play 1 of `site.yml`, moved into its own file and imported by both); a read-only check
  play on the VM; the control-node play (release role, `recover_azure`, `recover_backup`, then the identity
  assignment); the server role.
- **Azure objects are adopted, never created, rotated or changed** (task brief): `recover_azure` only reads.
  Missing vault, key, secret, app, identity or Key Vault role stops the run with the fixing command (the
  `recover` command for a soft-deleted key or secret). The one write is `az vm identity assign` of the existing
  managed identity to a new Azure VM, after every check (`tasks/assign.yml`). Graph app role and admin consent
  belong to the identity and the app and survive the VM; they are not checked.
- **Local database**: `recover_backup` reads the `olympos-self` manifests from `olympos_recover_sources`
  (`azure_blob` with the owner's az session and `--auth-mode login`, or `dir` on the control node), picks the
  copy that finished last over all sources (a destination group writes one copy per member; tie: first listed
  source) or the pinned `olympos_recover_run_id`, fetches it to `.cache/recover/`, checks the zip's SHA-256
  against that copy's manifest and takes `<database>.dump` out of it. The server role restores it before the
  first start (`tasks/restore.yml`): into `olympos_restored` with `pg_restore --no-owner --exit-on-error` as
  `olympos`, then that database replaces the empty `olympos` (docs/restore-olympos.md). The filters
  `olympos_pick_backup` and `olympos_self_copy_problem` hold the choice, with unit tests.
- **Never over data** (my call): a VM whose `olympos` database has `goose_db_version` is refused unless
  `/var/lib/olympos/recovered-from.json` says an earlier `recover.yml` restored it; then the restore is skipped
  and the run continues, so a re-run after a later failure works and a second run changes nothing. A failed
  restore drops `olympos_restored`. Another installed version is refused (upgrades stay with `site.yml`).
- **External database**: the server role installs only the PGDG client and renders `database.dsnRef`; no
  PostgreSQL server, no pre-upgrade dump. `site.yml` refuses `olympos_database: external` (its azure role's
  guards against new keys next to data rely on seeing the local database), so upgrading such a server is by
  hand for now.
- The dump stays on the control node only while the run needs it: `.cache/recover/` (0700) is removed when the
  run succeeds, the copy on the VM right after the restore. `pg_restore` / server versions older than the
  manifest's `tool_version` / `server_version` majors stop the run.
- Tests: `tests/recover_cases.json` (fake az, storage included, through `tests/run_azure_cases.sh --cases`)
  and `tests/run_recover_e2e.sh` (old VM, refused run, restore on a new VM, idempotent re-run, external
  database; Ubuntu and Rocky containers).

## Approaches considered

1. **`az` CLI from the control node, wrapped in Ansible tasks with explicit "exists?" checks (chosen).**
   Same commands as the docs, no Python dependencies, uses the existing `az` session, covers admin consent
   and Graph app role assignments. Cost: the idempotency checks are hand-written.
2. `azure.azcollection` modules. Declarative, but heavy Azure SDK dependencies, weak Entra/Graph support,
   no app role assignment; those steps would be `az` anyway.
3. `keyvault.bicep` from the tag for the vault, `az` for Entra. Vault identical to the project's template,
   but two mechanisms and Bicep cannot create the Entra app.

The owner picked 1. Role assignments mirror the Bicep template (Crypto User scoped to the key, Secrets
Officer on the vault).

## Layout

```
olympos-ansible/
  DESIGN.md
  README.md                 how to run, prerequisites, what each variable means
  ansible.cfg
  site.yml                  play 1: the VM, read-only (arch, OS, installed version, does an Olympos
                            database exist); play 2: localhost (verify release, Azure); play 3: the VM
                            (pre-upgrade dump, install, configure, start)
  inventory/example.yml     one host, every variable with a comment
  roles/
    release/                download + verify on the control node (cache dir per version)
    azure/                  vault, KEK, HMAC, identity, Entra app, assignments, Graph role
    server/                 PostgreSQL, package, config, TLS, drop-in, check-config, service
  .gitignore                inventory/*.yml except example, .cache/
```

## Inventory variables (decided)

- `ansible_host` (VM IP), `ansible_user`.
- `olympos_version` — tag, e.g. `v0.1.0`.
- `olympos_azure_vm` — bool, default `true`.
- `olympos_public_url`, `olympos_gateway_url` (`host:8443`), `olympos_ui_port` (default 443).
- `olympos_tls_cert_path`, `olympos_tls_key_path` — on the control node.
- `olympos_sp_cert_path` — PEM on the control node, only with `olympos_azure_vm: false`.
- `olympos_admin_object_ids` — list of Entra object IDs: `bootstrapAdmins` and enterprise app assignment.
- `azure_subscription_id`, `azure_tenant_id`, `azure_resource_group`, `azure_location`,
  `azure_key_vault_name`, `azure_identity_name`, `azure_vm_name` (+ `azure_vm_resource_group`, default the
  same), `azure_app_name`, `azure_sp_name` (non-Azure mode).
- `azure_app_client_id` — optional; pins the Entra app instead of finding it by name.
- `olympos_slack_bot_token_ref` (`kv://…`), `olympos_dead_mans_switch_url` — optional.
- `olympos_extra_config` — optional dict, deep-merged into `olympos:`.
- Optional pass-through: `olympos_target_ca_path` (→ `targetTLS.caBundleFile`), `olympos_kv_references`.

## Left to the builder

- Task structure inside the roles, check-mode support, tags (`--tags azure`, `--tags server`).
- Client secret lifetime (proposal: 2 years) and how the README tells the owner to rotate it by hand.
- Retry counts and delays.
- How `/readyz` is waited for (proposal: `uri` from the VM itself against `127.0.0.1:9090`).
- Test: a local systemd container (Ubuntu and Rocky) for the `server` role with `olympos_azure_vm: false`
  and a fake vault, expecting `check-config -db` to stop at the HMAC step; the `azure` role is only
  syntax-checked and run with `--check` unless the owner approves real Azure resources.
