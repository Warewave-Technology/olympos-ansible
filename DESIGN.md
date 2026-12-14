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
  KEK `olympos-kek` (RSA 3072, wrapKey/unwrapKey), manifest key `olympos-manifest` (EC P-256, sign/verify;
  Olympos v0.4 `docs/install.md` › "The manifest key"; `keyVault.manifestKeyName`), report signing key
  `olympos-report-signing` (EC P-256, sign/verify; Olympos v0.6, signs archived reports;
  `keyVault.reportSigningKeyName`), secret `olympos-hmac`, the Entra app registration with
  its client secret in Key Vault (`olympos-oidc-client-secret`), *Assignment required*, the admins assigned
  to the enterprise application.
- Server identity, chosen by the flag `olympos_azure_vm`:
  - `true` (now): a user-assigned managed identity, assigned to the Azure VM;
    `keyVault.managedIdentityClientID` set.
  - `false` (later, a VM outside Azure): a service principal; its certificate (PEM, cert + key) is read
    from a path on the control node, its public part added to the SP, the PEM written to
    `/etc/olympos/sp.pem`, and `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_CERTIFICATE_PATH` to
    `/etc/olympos/environment`; `managedIdentityClientID` empty.
- The server identity gets: *Key Vault Crypto User* on the KEK, `olympos-manifest` and `olympos-report-signing`
  (keys/sign and keys/get; keys/verify is not needed, the server verifies with the public key), *Key Vault Secrets
  Officer* on the vault, and the Microsoft Graph application role `User.ReadBasic.All` (app role assignment on
  the identity's service principal). Graph is called with the server's own credential (`internal/app/app.go`: `d.Cred`),
  not with the Entra app; the public docs say otherwise and are wrong.
- Release verification on the control node before anything is copied: `SHA256SUMS-<arch>` (strict, the
  single file) and `cosign verify-blob` with the `.sigstore.json` bundle and the release workflow identity,
  exactly as `docs/install.md` › Verifying releases.
- VM: PostgreSQL 16 (+ client 17, and the clients in `olympos_pg_dump_majors`, added later for targets of
  older majors) from PGDG as in `docs/install-systemd.md` (Ubuntu 22.04/24.04, Debian 12,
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
  `az keyvault key recover` / `secret recover` command; do not create a new one. The signing keys
  `olympos-manifest` and `olympos-report-signing` are created next to existing data (a server from before v0.4
  or v0.6 has data but not that key, and a new signing key makes nothing unreadable); only their
  deleted-but-recoverable check applies.
- **Sign-in consent** (my call): the app gets the delegated Graph permissions `openid`, `profile`, `email`
  (what the server requests, `internal/server/auth.go`) and the play tries tenant-wide admin consent. If it
  fails for lack of rights, it continues and prints the command, like the Graph app role step.
  The app gets no Graph application permission.

## Non-goals

- Backup storage (`backup-storage.bicep`), destinations, Slack channels and routes: done in the UI later.
  (The Slack bot token reference and the dead man's switch URL are config keys and are covered above.) So are
  the email settings of Olympos v0.6 (*Settings › Email*, or the `email` block through `olympos_extra_config`).
  The archive of scheduled reports was added later (*Report archive*, below).
- NSG rules, DNS records, the VNet and subnet (firewalld on the VM: see *VM provisioning*). Creating the VM itself was added later, opt-in
  (below, *VM provisioning*).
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
- **External database**: the server role installs only the PGDG clients (16, 17, `olympos_pg_dump_majors`) and
  renders `database.dsnRef`; no PostgreSQL server, no pre-upgrade dump. `site.yml` refuses `olympos_database: external` (its azure role's
  guards against new keys next to data rely on seeing the local database), so upgrading such a server is by
  hand for now.
- The dump stays on the control node only while the run needs it: `.cache/recover/` (0700) is removed when the
  run succeeds, the copy on the VM right after the restore. `pg_restore` / server versions older than the
  manifest's `tool_version` / `server_version` majors stop the run.
- Tests: `tests/recover_cases.json` (fake az, storage included, through `tests/run_azure_cases.sh --cases`)
  and `tests/run_recover_e2e.sh` (old VM, refused run, restore on a new VM, idempotent re-run, external
  database; Ubuntu and Rocky containers).

## VM provisioning (added later)

Until now the owner created the VM by hand and put its address in `ansible_host`. The owner wants one run to go
from nothing to a server answering `/readyz`, the VM included. Azure only (the existing roles assume it).

### What the owner decided

- **Private only.** No public IP. The owner gives an existing subnet (`azure_vm_subnet_id`, a full resource ID);
  the VM's NIC goes into it with a private IP. The owner manages the network: VNet, subnet and NSG are never
  created or changed (the owner's NSG already allows 8443 from everywhere). The NIC gets no NSG of its own.
- **Pause for DNS.** Once the VM exists, the run prints its private IP and waits. The owner creates the DNS
  records and tells Ansible to continue (an interactive `pause`).
- **Image from the inventory.** `azure_vm_image` is the Rocky 9 image whose terms the owner already accepted
  (marketplace URN `publisher:offer:sku:version` or an image resource ID). The playbook never accepts terms.
- **SSH key from the inventory**: `azure_vm_ssh_public_key_path`, a public key file on the control node. The
  admin user is `ansible_user`.
- **Approach 1** (below): `az` tasks in a new role, consistent with the rest.
- **`recover.yml` creates its new VM the same way** (same play, same variables). For a new VM next to a lost one
  that still exists, change `azure_vm_name`.
- **Outbound through the owner's NAT gateway** on the subnet; no proxy.
- **Trusted Launch**: the owner's image supports it; `azure_vm_security_type` defaults to `TrustedLaunch`.
- **firewalld**: when it is active on the VM, the server role opens the UI port and 8443 (on every VM, created
  or not; this was a non-goal while the VMs were made by hand).
- **One NIC, always.** The VM has exactly one network interface; an adopted VM with more stops the run.
- **Never a public IP.** If the server must be reachable from the internet, a load balancer goes in front of it
  (the owner's, outside this playbook). An adopted VM with a public IP stops the run, and the message says so.

### Approaches

1. **A `vm` role of `az` tasks with explicit lookups, in its own play before `facts.yml` (chosen).** Same
   style, same fake-`az` tests as the azure role. Cost: hand-written idempotency checks.
2. Bicep/ARM (`az deployment group create`). Declarative, but every run re-applies the template to an existing
   VM, against "never change an existing VM", and a second mechanism in the repo.
3. `azure.azcollection`: ruled out by the constraints (SDK dependencies).

### Goals

- Opt-in: `azure_vm_create: true`. Without it nothing changes: `ansible_host` from the inventory, as today.
  It requires `olympos_azure_vm: true`.
- A new play, `vm.yml`, imported by `site.yml` and `recover.yml` before `facts.yml`. It runs per VM host with
  its tasks delegated to localhost (like play 2), tagged `always` (every later play needs the address), and
  sets `ansible_host` on the inventory host to the VM's private IP. No `add_host`: the host and its variables
  are already in the inventory.
- **Create when missing, verify when present, never change.** `az vm show --show-details` on
  `azure_vm_resource_group`/`azure_vm_name`:
  - missing: `az vm create` with `--subnet <azure_vm_subnet_id> --public-ip-address "" --nsg ""`, image, size,
    admin user, SSH key (`--authentication-type ssh`), OS disk size and SKU, `--location azure_location`,
    `--security-type azure_vm_security_type`,
    optional `--zone`, `--private-ip-address`, `--tags`, and the plan (`azure_vm_plan`) when given. No identity:
    play 2 creates or finds the managed identity and assigns it, as today. The VM's resource group is created
    when missing (as `vault.yml` does for `azure_resource_group`).
  - present: adopted. Stop (no change made) when it has more than one NIC, when its NIC is not in
    `azure_vm_subnet_id`, when it has a public IP, or when it is not running (print `az vm start ...`; the playbook does not start it). Size, image, disk
    and tags of an existing VM are not compared and never changed.
- **Read-only checks before any write:** the subnet exists and its VNet is in `azure_location` (a VM must be in
  its VNet's region; region names compared without case and spaces, so `West Europe` matches `westeurope`); the
  SSH public key file exists; for a new VM from a marketplace URN the image exists in `azure_location` and its
  terms are accepted (`az vm image terms show`), otherwise stop and print the `az vm image terms accept` command
  for the owner. The inventory's `ansible_ssh_common_args` must not set `UserKnownHostsFile` itself (ssh keeps
  the first value, so the repo's file would be ignored); the run stops and says so.
- **First SSH connection without trust-on-first-use.** `ansible.cfg` has `host_key_checking = True`. The VM's
  host key is read through Azure (`az vm run-command invoke`, `RunShellScript`,
  `cat /etc/ssh/ssh_host_ed25519_key.pub`), an authenticated channel, and written to `.cache/known_hosts` in the
  repo (ignored by git). A VM created in this run always gets its key this way (its IP may still be listed with
  an older machine's key). For an adopted VM the key is first looked up, read-only, in `.cache/known_hosts` and then
  in the owner's `~/.ssh/known_hosts` (`ssh-keygen -F`); only when neither has it is the run command used (its
  first call adds the RunCommandLinux extension to the VM: the one thing the play may add to an adopted VM; my
  call). The run command is retried until its output holds an ed25519 key. The play adds
  `-o 'UserKnownHostsFile="<repo>/.cache/known_hosts" "~/.ssh/known_hosts"'` to the host's SSH arguments (kept:
  what the inventory already has); each path is quoted, so a path with spaces works (OpenSSH 8.7 or newer). The owner's `~/.ssh/known_hosts` is never
  written. The run command is called only when `.cache/known_hosts` has no entry for that IP.
- Then `wait_for_connection` (SSH and Python up), and an outbound check from the VM (my call): HTTPS to the PGDG
  repository (any HTTP status counts as reachable). A failure stops the run before anything is installed, naming
  the URL and pointing at the subnet's outbound path (NAT gateway).
- The Key Vault endpoint (the vault's `vaultUri`, `https://<vault>.vault.azure.net/`) is checked the same way, but
  by the server role (`tasks/vault_reach.yml`) before PostgreSQL and the package: on a first run the vault exists
  only after the azure play, so its name does not resolve yet while vm.yml runs (owner's report). Only with
  `azure_vm_create`, and skipped with `olympos_skip_check_config` (a vault that is not reachable yet).
- **firewalld** (server role, every VM): when `systemctl is-active firewalld` says active, open
  `<olympos_ui_port>/tcp` and `8443/tcp` permanently and immediately (`ansible.posix.firewalld`). Inactive or
  missing firewalld: nothing.
- **DNS wait**, as decided: the host names of `olympos_public_url` and `olympos_gateway_url` are resolved on the
  control node with the system resolver (Python `socket.getaddrinfo`, so macOS split DNS for a VPN works; no
  `dig`). If every name already resolves to the private IP, there is no pause. Otherwise the run prints the IP
  and the names and pauses until the owner presses Enter, then resolves again; a name that still does not
  point at the IP stops the run, naming it (run again: the VM is adopted and the run goes on from there).
  `azure_vm_dns_wait: false` skips the wait and the check (for example while testing with `/etc/hosts`).
- **Re-run**: VM present, known_hosts entry present, DNS right: nothing created, no pause, `changed=0`.

### Non-goals

- Public IP, NSG rules, VNet/subnet, DNS records (the owner's).
- A separate data disk (PostgreSQL stays on the OS disk), backups or snapshots of the VM, scale sets.
- Deleting or resizing a VM. Accepting image terms.
- Other clouds, and VMs outside Azure (`olympos_azure_vm: false` keeps `ansible_host` from the inventory).

### Anti-goals

- Changing or recreating an existing VM (it may hold the Olympos database).
- A public IP or an NSG appearing because of an `az vm create` default.
- Trusting the first SSH host key blindly, or writing to the owner's `~/.ssh`.
- Accepting license terms on the owner's behalf.

### Constraints

- Same as the rest: `az` with `--subscription`, no `az login`/`logout`/`account set`, no new Python packages
  or collections, failure messages in English naming the variable or command. Tests never reach Azure.
- The control node must reach the private IP over SSH (VPN or peering; the owner's network).
- The VM image must have the Azure Linux agent (for `run-command`), `sshd` with an ed25519 host key and Python 3
  (Rocky 9 marketplace images have all three), and match the size's CPU architecture (az refuses otherwise).
- `pause` in a run without a terminal does not wait; the check after it then stops the run when DNS is not
  ready, which is the right outcome there too.

### Inventory variables (new)

- `azure_vm_create` — bool, default `false`.
- `azure_vm_subnet_id` — required with `azure_vm_create`.
- `azure_vm_image` — required; URN or resource ID.
- `azure_vm_plan` — optional dict `{name, product, publisher}` for an image resource ID made from a marketplace
  image with a plan (`az vm create` finds the plan of a marketplace URN itself).
- `azure_vm_ssh_public_key_path` — required.
- `azure_vm_size` — default `Standard_D2s_v5`.
- `azure_vm_os_disk_size_gb` — default `64`; `azure_vm_os_disk_sku` — default `Premium_LRS`.
- `azure_vm_security_type` — default `TrustedLaunch` (`Standard` for an image without it).
- `azure_vm_zone`, `azure_vm_private_ip`, `azure_vm_tags` — optional.
- `azure_vm_dns_wait` — default `true`.
- Existing ones used: `azure_vm_name`, `azure_vm_resource_group`, `azure_location`, `azure_subscription_id`,
  `ansible_user`, `olympos_public_url`, `olympos_gateway_url`. `ansible_host` must not be set in the inventory
  with `azure_vm_create: true` (the run stops if it is and differs from the VM's IP).

### My calls (the owner can override)

- VM before the Azure checks: in `site.yml` and `recover.yml` the VM play runs first, so a run that later stops
  on an Azure check (a missing key in recover, say) leaves an empty VM, which the next run adopts. The
  alternative, moving the read-only Azure checks before the VM, would split the roles.
- Check mode (`--check`): with the VM present it reads as usual; with the VM missing, or present but with a host
  key known neither in `.cache/known_hosts` nor in `~/.ssh/known_hosts`, it reports that and stops, since the
  later plays need a VM to talk to and the run command is never called in check mode.
- Defaults above (size, disk 64 GB Premium SSD). `az vm create` delete options stay at their default, so
  deleting the VM leaves its OS disk (with the database) behind.

### Tests

- Fake `az` gains `vm show --show-details`, `vm create`, `vm run-command invoke`, `network vnet subnet show`
  and `vm image terms show`, with VMs, subnets and accepted terms in its JSON state. `vm create` and
  `vm run-command invoke` count as writes.
- `tests/vm_cases.json` through `tests/run_azure_cases.sh --cases` and a `tests/vm_only.yml`: fresh (created
  with the subnet, no public IP, no NSG, the image and key; `ansible_host` and `.cache/known_hosts` set; a second
  run has no writes and `changed=0`), existing VM adopted, wrong subnet, public IP, stopped VM, missing subnet,
  subnet in another region, terms not accepted, DNS still wrong after the pause, `ansible_host` set in the
  inventory, `azure_vm_create` with `olympos_azure_vm: false`, check mode with a missing VM. The DNS answers come
  from a test-only variable, since `.invalid` names never resolve.
- firewalld: the Rocky e2e container runs firewalld and the test asserts both ports are open after the run (if
  firewalld cannot run in the container, the builder says so and the task is covered by its skip on Ubuntu).
- `make lint` covers `vm.yml`; the existing azure, recover and container e2e tests keep passing (they leave
  `azure_vm_create` off).

### Left to the builder

- Task layout of the `vm` role, retry counts for `run-command` and `wait_for_connection`, how the resolver is
  called (a filter in `filter_plugins/olympos.py` is fine), the exact `pause` text.

## Native ClickHouse backups (added later)

The owner, 2026-12-10: the playbook had no ingest setup; add it behind a flag.

- `olympos_ingest`, default `false`: without it `config.yaml` has neither `listen.ingest` nor `ingest`, so the
  server opens no ingest port and ClickHouse jobs stay logical (Olympos's default).
- `ingest.url` defaults to the host of `olympos_gateway_url` on `olympos_ingest_port` (9444): the VM already has
  that DNS name, and one name per VM keeps the internal CA's certificate simple. `olympos_ingest_url` overrides it,
  for example for a load balancer in front.
- The certificate: Olympos's internal CA by default (no file); an own certificate from the control node like the
  UI's, reloaded with SIGHUP and part of the reload decision of tasks/service.yml.
- `ingest.spillDir` is `/var/lib/olympos/ingest-spill`, like the Helm chart's volume, below the state directory
  the unit may write to, instead of the unit's private /tmp.
- Host firewall: the existing firewalld task opens the port where firewalld runs (the owner uses an NSG). The NSG
  rule for the ClickHouse hosts, ClickHouse's trust of the CA and its egress are the owner's.
- Tests: the container e2e turns it on with an own certificate (step 6) and off again (step 7).

## Report archive (added later, Olympos v0.6)

Scheduled reports are archived to a destination of Olympos before they are viewed or sent. The owner, 2026-12-01:
the reports are for information for now and may move to object storage when asked; until then they stay on disk,
managed by Ansible behind a flag, and with the flag set to blob Ansible also sets up the blob side.

- `olympos_report_archive: local | blob`, default `local`. `local` makes `/var/lib/olympos/nfs/<dir>` (default
  `reports`, olympos:olympos 0750), which Olympos offers as an NFS mount; `blob` makes no directory.
- The destination itself is Olympos data (made in *Settings › Destinations* or its API, and then picked in each
  report's editor), not config: the playbook never writes to Olympos's database, so an admin adds it once. The
  README names the fields.
- Olympos reads every archived report from the destination it was written to. Switching to blob sends new reports
  there; old ones stay on disk, and the playbook never deletes the directory. Copying files does not move reports.
- Local retention: Olympos deletes nothing. An opt-in timer (`olympos_report_archive_cleanup`, off) deletes report
  files older than `olympos_report_archive_days` (2557, at least `reports.archiveRetentionYears`), chosen by their
  `.tags.json` sidecar and their place below a `reports/` directory. Turning it off removes the timer.
- Blob, the owner's choices (2026-12-01): a storage account of its own for reports, created by the playbook (or
  adopted, when it already has the hardening); the private endpoint and the private DNS zone (or an existing zone,
  `azure_report_dns_zone_id`) by the playbook; no immutability policy on the container.
- Blob follows `deploy/bicep/backup-storage.bicep` for what reports need, through `az` like the rest of the azure
  role: the account settings, versioning and 30 days soft delete, the plain container, the `report` and
  `previous-versions` lifecycle rules (the other tiers hold no reports), the writer role without delete, the private
  endpoint, the CanNotDelete lock. One difference: the custom role is assignable in the resource group, not on the
  account, since Microsoft documents management group, subscription and resource group as assignable scopes; it is
  still assigned on the container only. No diagnostic settings (no Log Analytics workspace is known here) and no
  Azure Policy.
- The lifecycle policy is one document per account: the playbook rewrites it only when its two rules differ, and
  keeps the other rules. An existing account, endpoint, role or zone group that does not match stops the run with
  what to fix; nothing existing is changed or deleted, except additions (soft delete or versioning turned on, the
  rules, the container, the role, the endpoint and its DNS, the lock).
- On the VM, blob mode checks that the account's name resolves to a private address and that HTTPS answers,
  before the service starts (skipped with `olympos_skip_check_config`).
- Tests: fake-az cases in `tests/report_storage_cases.json` (fresh, check mode, adopted account with its own rules,
  refusals, a hub DNS zone, a zone already linked, a role that propagates, local mode), the VM check in
  `tests/report_reach_cases.json`, and in the container e2e the local directory and the cleanup timer (steps 6
  and 7). Not tried on a real Azure: the real error text of a missing lifecycle policy, of a VNet linked to two
  zones, and of a custom role that is not known yet are assumptions in the fake az.

## Restore runners (added later, Olympos v0.7)

Olympos v0.7 runs restore tests on restore runners: a VM of their own with Docker, next to the server, that
starts a throwaway PostgreSQL or ClickHouse server, has it restored and removes it (`docs/install-runner.md` in the
Olympos repository). The owner, 2026-12-13: the playbook installs runners and also creates their Azure VMs.

- **Inventory.** Runners are hosts of a second group, `olympos_runners`, in the server's inventory. The server
  plays keep `hosts: olympos`; the runner play comes last in `site.yml` (tag `runner`), so a run upgrades the
  server first and then each runner, the order the upgrade notes ask for. `--tags runner` runs only the runners
  (the VM and facts plays are tagged `always`, so the server's address and facts are still there).
- **The server a runner belongs to** is `olympos_runner_server` (default: the first host of `olympos`). From it come
  the release (`olympos_version`, unless the runner host sets its own), the gateway (`olympos_gateway_url`), the
  ingest endpoint for native ClickHouse restores (when the server has `olympos_ingest`), and the Olympos CA, read
  over SSH from the server's database (`pki_ca`), never from the network. A server outside the inventory (the
  tests' lab) is named by `olympos_runner_gateway` and `olympos_runner_ca` (the `--ca` value of the install
  command) instead.
- **The VM** (with `azure_vm_create`, per runner host): the `vm` role, as for the server, with three differences:
  a data disk is required (`azure_vm_data_disk_size_gb`, LUN 0, SKU `azure_vm_data_disk_sku`), there is no DNS
  wait, and the outbound check reaches Docker's repository and registry instead of PGDG. No managed identity: a
  runner never touches Azure. Managed disks are encrypted at rest by Azure (platform keys); `azure_vm_encryption_at_host`
  (default `false`, it needs the subscription feature `EncryptionAtHost`) adds encryption at host. An adopted
  runner VM without a data disk at LUN 0, or without encryption at host when it is asked for, stops the run.
  `vm.yml` runs for `olympos:olympos_runners` from `site.yml` and for `olympos` alone from `recover.yml`.
- **Docker's data root** on XFS with `pquota`: the data disk (`olympos_runner_data_disk`, default
  `/dev/disk/azure/scsi1/lun0`) is formatted only when it has no signature and no partition (`blkid -p`), reused
  when it is XFS, and anything else stops the run: the playbook never erases a disk. It is mounted on
  `/var/lib/docker` by UUID (`defaults,pquota,nofail`), and a drop-in makes `docker.service` require that mount, so
  Docker never starts on the OS disk. A `/var/lib/docker` that already holds data on another filesystem stops the
  run with the guide's steps (moving data is the owner's call).
- **Docker**: `/etc/docker/daemon.json` gets `"userns-remap": "default"` and
  `"features": {"containerd-snapshotter": false}` merged into what is there, before Docker is installed (its
  package starts it); a change restarts Docker. Docker Engine comes from Docker's own repository, its key checked
  against the published fingerprint, unless a `docker` command is already installed (then that one is kept). After
  the setup the run checks what the runner checks: `docker info` names `userns` and the `overlay2` driver, and
  `findmnt` shows XFS with `prjquota`.
- **The package**: the release role verifies `olympos-runner_<version>-1_<arch>.deb` (or the `.rpm`) like the
  server's (SHA-256 list and cosign); installed from the file, never downgraded. The playbook owns
  `/etc/olympos-runner/runner.yaml` (`server`, and optional `serverName`, `limits`, `ingest`); `enroll` keeps a
  `server` that is already set, so it never rewrites the file.
- **Enrollment** needs the one-time install token of *Settings › Restore runners › Add runner*: an admin action in
  Olympos, never done by the playbook (it writes nothing to Olympos). When `olympos-runner status` says
  `enrolled: no`, the token comes from `olympos_runner_token` (vault or `-e`), or the run asks for it, per runner,
  without echo; without a terminal it stops and says what to do. `enroll` runs as `olympos-runner` with the token on
  standard input (`no_log`). An expired or damaged identity stops the run: re-adding a runner is the admin's
  decision. Before enrolling, the runner VM must reach the gateway's port.
- **The service** is enabled and started once enrolled, restarted when `runner.yaml` or the runner's `docker`
  group changes, and the run waits until the runner logs `connected to olympos`.
- **Not done**: approving images, a runner's `source_cidr` and caps (the API or the UI), revoking, wiping or
  deleting a runner, the NSG (outbound 8443, 9444 for native ClickHouse, the registry; no inbound port).
- **Tests**: filters (package names, the CA from `pki_ca`); fake-az cases for runner VMs (`tests/runner_vm_cases.json`:
  created with the data disk and no DNS wait, adopted, refused without a data disk or without encryption at host);
  the container e2e reads the CA from the server's database; `tests/run_runner_e2e.sh` installs a runner on a new
  OrbStack machine with a loop device as its data disk and enrolls it in the Olympos e2e lab, checks it online
  with a working quota, runs again (`changed=0`), and revokes and deletes it after.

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
