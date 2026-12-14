# olympos-ansible

Installs an Olympos server (systemd package) on one VM, together with the Azure resources it needs: Key Vault,
KEK, signing keys and HMAC key, a server identity, the Entra app registration and the admin assignments. Give it a release
tag, the VM's address and the admins' Entra object IDs; it ends with a server that answers `/readyz`. The server signs in
with Entra ID: the config it writes sets `auth.mode: entra` explicitly, because since Olympos v0.5 the server's default is
local accounts. Local accounts are not supported by this installer yet. Running
it again with a newer tag upgrades. It can also create the Azure VM itself, in a subnet you give it, so one run
goes from nothing to `/readyz` ([Create the VM](#create-the-vm)). When the VM is lost, `recover.yml` rebuilds the server on a new one from the
existing Azure objects and the latest Olympos self backup ([Recover a lost server](#recover-a-lost-server)). It also
sets up restore runners, the VMs that run Olympos v0.7's restore tests, and can create their VMs
([Restore runners](#restore-runners)). See [DESIGN.md](DESIGN.md) for the decisions behind it.

## Prerequisites

Control node (the machine you run Ansible on):

- Ansible core 2.21 and the collections `ansible.posix` and `community.general`. The roles use only
  `ansible.builtin` modules besides these; no other Python packages, no `azure.azcollection`.
  `community.docker` is needed only to run the tests in `tests/`, not to install a server.
- The Azure CLI, already signed in by you (`az login`). The playbook never runs `az login`, `az logout` or
  `az account set`; the subscription is passed to every command. The default subscription of your az session
  must be in `azure_tenant_id`, because the Entra commands run against the session's tenant. If it is not, run
  `az account set --subscription <a subscription in that tenant>` yourself first.
- `cosign`, used to verify the release before anything is copied to the VM:

  ```sh
  brew install cosign
  ```

Azure rights of the signed-in account:

- Contributor (or Owner) on `azure_resource_group`.
- On `azure_vm_resource_group` (the VM's group; `azure_resource_group` when unset): write on the VM, for
  `az vm identity assign`, plus *Managed Identity Operator* on the identity (or Contributor on its group).
- With `azure_vm_create`: *Virtual Machine Contributor* (or Contributor) on `azure_vm_resource_group`;
  `Microsoft.Network/virtualNetworks/subnets/join/action` on the subnet (*Network Contributor* on it, for
  example) and *Reader* on its VNet (the play reads the VNet's region); and, only when `azure_vm_resource_group`
  does not exist yet, the right to create resource groups in the subscription (Contributor there), or create the
  group yourself first. Reading the image and its terms needs only read access to the subscription.
- *User Access Administrator* or *Owner* for the role assignments.
- Rights to create app registrations.
- For the Microsoft Graph app role assignment (`User.ReadBasic.All` for the server identity): *Privileged Role
  Administrator* or *Global Administrator*. For the tenant-wide admin consent of the sign-in scopes: *Cloud
  Application Administrator*, *Application Administrator* or *Global Administrator*. If one of these two steps
  fails for lack of rights, the run continues and prints the exact command for an administrator to run.

Target VM: SSH access with a sudo-capable user and Python. Supported: Ubuntu 22.04/24.04, Debian 12,
Rocky/Alma 9 (also for a restore runner, which needs an empty data disk). When firewalld runs on the VM, the server role opens the UI port and 8443 in it (and the ingest port
with `olympos_ingest`); nothing else on the host firewall is touched. The playbook creates the VM only with `azure_vm_create`, and never NSG rules, VNets,
subnets or DNS records, except the private DNS zone and record of the report storage account with
`olympos_report_archive: blob` ([Blob](#blob)).

## Run

```sh
cp inventory/example.yml inventory/prod.yml   # inventory/*.yml is ignored by git, except example.yml
$EDITOR inventory/prod.yml                    # every variable is commented
ansible-playbook -i inventory/prod.yml site.yml
```

Run it from this folder: Ansible reads `ansible.cfg` (pipelining, interpreter discovery, YAML output) only from
the current directory. From anywhere else, point `ANSIBLE_CONFIG` at it:

```sh
ANSIBLE_CONFIG=~/olympos-ansible/ansible.cfg ansible-playbook -i ~/olympos-ansible/inventory/prod.yml ~/olympos-ansible/site.yml
```

Otherwise `site.yml`, `recover.yml` and `vm.yml` stop at the first task and say so.

The inventory has the group `olympos`, with one VM, and the group `olympos_runners` with its restore runners (none,
or one host per runner VM). Three parts run on their own with tags: `--tags release` (download and verify only),
`--tags azure` (the Azure resources only) and `--tags runner` (the restore runners only). The VM and facts plays always run. There is
no `--tags server`: the server play needs the facts of the earlier plays and values they produce (the identity,
the vault, the app), so to re-render the config or reinstall, run the whole playbook; it is idempotent.

### First look at a real tenant

```sh
ansible-playbook -i inventory/<name>.yml site.yml --check --diff --tags azure
```

This is the safe dry run: it shows what the Azure part would create or change, and changes nothing. A full
`--check` is not supported (the release downloads are skipped in check mode, so the later plays have nothing
to work with). With `azure_vm_create`, the dry run needs the VM to exist already and its host key to be known
(see [Create the VM](#create-the-vm)); otherwise it says what it would create and stops there.

`site.yml` has four plays:

0. Only with `azure_vm_create: true`: create or adopt the Azure VM and point the run at its private IP
   ([Create the VM](#create-the-vm)). Without it, this play does nothing.

1. Read-only facts from the VM: architecture, OS family, installed Olympos version, and whether an Olympos
   database with data already exists. If PostgreSQL is installed but cannot be queried (for example the
   service is stopped), the run stops instead of assuming there is no data: start PostgreSQL and run again.
2. On the control node: download and verify the release (checksums and `cosign verify-blob`), then the Azure
   resources.
3. On the VM: PostgreSQL and the clients your targets need ([PostgreSQL clients for your
   targets](#postgresql-clients-for-your-targets)), the package, `/etc/olympos/config.yaml`, TLS files, the
   firewalld ports (when firewalld runs), service.

Play 0 lives in `vm.yml` and play 1 in `facts.yml`; `recover.yml` uses both.

`make lint` runs `ansible-lint` and a syntax check.

## Create the VM

With `azure_vm_create: true` the playbook creates the Azure VM before anything else (play 0, `vm.yml`). Without
it, nothing changes: the VM is yours and `ansible_host` comes from the inventory.

What you provide, and what the playbook never creates or changes:

- the subnet (`azure_vm_subnet_id`, its full resource ID), with its NSG (agents connect to 8443; you reach the UI
  on `olympos_ui_port`) and an outbound path to the internet: a NAT gateway or a firewall route. The VM has
  exactly one network interface and never a public IP; when the server must be reachable from the internet, put
  a load balancer in front of it;
- the image (`azure_vm_image`): a marketplace URN (`publisher:offer:sku:version`) or an image resource ID. If the
  image has a plan, accept its terms yourself first; the playbook only checks and prints
  `az vm image terms accept --urn ...` when they are not accepted. For an image resource ID made from a marketplace
  image with a plan, set `azure_vm_plan`;
- the SSH public key (`azure_vm_ssh_public_key_path`) for `ansible_user`, the VM's admin user;
- the DNS records of `olympos_public_url` and `olympos_gateway_url`;
- a way from this machine to the VM's private IP (VPN, peering), and OpenSSH 8.7 or newer on this machine (macOS
  ships a newer one).

Leave `ansible_host` out of the inventory: the run sets it to the VM's private IP, and stops if the inventory has
another value. `ansible_ssh_common_args` may hold your own SSH options, but not `UserKnownHostsFile`: the run sets
that one (see step 3) and stops if the inventory does; point `olympos_user_known_hosts_file` at another file of
yours instead. Then run `site.yml` as usual. Play 0:

1. Checks the subnet (it exists, and its VNet is in `azure_location`; `West Europe` and `westeurope` are the same),
   the key file and, for a new VM, the image (in `azure_location`) and its terms. A stop here changes nothing.
2. Creates the VM when there is none named `azure_vm_name` in `azure_vm_resource_group` (and that group when it
   is missing): `az vm create` in the subnet with `--public-ip-address ""` and `--nsg ""`, size `azure_vm_size`
   (default `Standard_D2s_v5`), a `azure_vm_os_disk_size_gb` GB `azure_vm_os_disk_sku` OS disk (default 64 GB
   `Premium_LRS`), `azure_vm_security_type` (default `TrustedLaunch`; `Standard` for an image without Trusted
   Launch). PostgreSQL lives on the OS disk. The managed identity is assigned by play 2, as for a VM made by hand.
   An existing VM is adopted as it is and never changed; the run stops if it has more than one network
   interface, is in another subnet, has a public IP, or is not running (it prints `az vm start ...`).
3. Trusts the VM's SSH host key without a first-use prompt: it is read through Azure (`az vm run-command` runs
   `cat /etc/ssh/ssh_host_ed25519_key.pub` on the VM) and written to `.cache/known_hosts` in this folder. SSH then
   reads that file and your own `~/.ssh/known_hosts`, which the playbook never writes. A VM created in the same
   run always gets its key this way (its IP may still be listed with the key of an older machine); for an
   existing VM, the run command is not used when one of the two files already has the key. (Its first use on a VM adds the RunCommandLinux extension
   to it: the one addition the playbook makes to an existing VM.)
4. Waits for SSH, then checks from the VM that the PostgreSQL repository answers over HTTPS. If not, it stops
   before installing anything and points at the subnet's outbound path. The Key Vault is checked the same way
   later, by the server play: on a first run it exists only once the azure play has created it.
5. Waits for DNS. When the names of `olympos_public_url` and `olympos_gateway_url` already resolve to the VM's
   private IP on this machine, it goes on. Otherwise it prints the IP and the names and waits:

   ```text
   The VM vm-olympos has the private IP 10.20.0.4. Point these DNS names at it:
     olympos.example.com -> 10.20.0.4   (now: does not resolve)
   Press Enter when the records are in place (Ctrl+C, then A, stops the run):
   ```

   Create the records, press Enter, and the run continues with the other plays. If a name still points
   elsewhere, the run stops; run it again, it adopts the VM and goes on from there. Names are resolved with the
   system resolver, so a VPN's DNS settings apply. If the records are not visible from this machine, set
   `azure_vm_dns_wait: false`.

A second run with the VM in place, its key known and DNS right creates nothing and does not wait.

Deleting the VM is up to you; its OS disk (with the Olympos database) is kept when the VM is deleted, as `az vm
create` sets it by default.

## Tests

None of them talks to Azure: `az` is the fake in `tests/fake_az`, which keeps its state in a JSON file, and the
scripts refuse to run when `az` on `PATH` is anything else.

```sh
python3 -m unittest tests/test_filters.py                         # filters (asset names, backup choice, DNS)
tests/run_azure_cases.sh                                           # the azure role, ~20 cases
tests/run_azure_cases.sh --cases tests/recover_cases.json          # recover_azure and recover_backup
tests/run_azure_cases.sh --cases tests/vm_cases.json               # vm.yml (create or adopt the VM)
tests/run_azure_cases.sh --cases tests/runner_vm_cases.json        # vm.yml for a restore runner (its data disk)
tests/run_azure_cases.sh --cases tests/server_reach_cases.json     # the server role's Key Vault check
tests/run_azure_cases.sh --cases tests/report_storage_cases.json   # the azure role with olympos_report_archive: blob
tests/run_azure_cases.sh --cases tests/report_reach_cases.json     # the server role's check of the report storage
tests/run_e2e.sh                                                   # site.yml on Ubuntu and Rocky containers
tests/run_recover_e2e.sh                                           # recover.yml on Ubuntu and Rocky containers
tests/run_runner_e2e.sh                                            # a restore runner on OrbStack machines, enrolled in the lab
```

The two `run_*e2e.sh` scripts start systemd containers (`docker`, `community.docker`) and download the release
packages and PostgreSQL from the internet; each takes a while. By default they install v0.6.3 and upgrade to
v0.7.0 (`run_recover_e2e.sh`: v0.7.0). Other releases:
`OLYMPOS_E2E_OLD=v0.1.0-rc.4 OLYMPOS_E2E_NEW=v0.1.0 tests/run_e2e.sh` and `OLYMPOS_E2E_VERSION=v0.5.0 tests/run_recover_e2e.sh`.
From v0.5 on, the upgrade step also checks that check-config and the server's log carry no `auth.mode` warning;
from v0.6 on, that the `olympos` user runs the packaged Typst and check-config has no `reports.typstBin` warning.
`run_e2e.sh` also reads the Olympos CA from the server's database the way the runner play does.

`run_runner_e2e.sh` needs the Olympos repository's e2e lab (the kind cluster `olympos-lab`, `test/e2e/run.sh`) and
OrbStack. Per distro (Ubuntu 24.04, Rocky 9) it makes a new OrbStack machine with a loop device as the data disk,
runs `site.yml`'s runner play against it, adds the runner in the lab through its API (as *Add runner* does), and
checks that the lab lists it online with a working disk quota; then it revokes and deletes the runner and the
machine. `OLYMPOS_E2E_VERSION` picks the release (default v0.7.0).

## Upgrade

Set `olympos_version` to the new tag and run the playbook again. Before the package is installed, the play
checks the free space on `/var/lib/olympos` and writes a dump to
`/var/lib/olympos/pre-upgrade/<old-version>-<UTC timestamp>.dump`. If the dump fails, the run stops before the
package changes. Old dumps are not deleted. A tag older than the installed version stops the run (no
downgrades).

The first start of v0.6 runs migrations 00037 to 00042 and then fills the new daily metrics table from the
existing data, in the background. The server is ready before that ends, so the run's wait for `/readyz` is the
usual one; the first reports come from the filled table.

v0.7 adds migrations 00043 and 00044 (restore runners and restore tests, off for every job) and needs nothing else
on the server. Its restore runners are upgraded by the same run, after the server
([Restore runners](#restore-runners)).

## Scheduled reports (Olympos v0.6)

What the playbook sets up for them:

- the Key Vault key `olympos-report-signing` and *Key Vault Crypto User* on it for the server identity
  ([What is never rotated](#what-is-never-rotated));
- in `config.yaml`, `keyVault.reportSigningKeyName: olympos-report-signing` and
  `reports.typstBin: /usr/lib/olympos/bin/typst`, the Typst the package ships. Without it no report PDF can be
  made, and a report is archived and sent only with its PDF.

What it leaves to you:

- **The archive destination in Olympos**, once, in the UI ([Where reports are archived](#where-reports-are-archived)).
  The playbook prepares the directory or the storage account; Olympos keeps its destinations in its database.
- **Email.** Set the mail server in *Settings › Email* in the UI, or put the `email` block in
  `olympos_extra_config` (the password as a `kv://` reference in `email.smtp.passwordRef`; see Olympos's
  `docs/configuration.md`). The VM needs outbound access to the mail server on 587 (STARTTLS) or 465 (implicit
  TLS): allow it in the subnet's NSG, the playbook manages no firewall for it. SPF, DKIM and DMARC for the sender's
  domain are set on the mail side.
- **Slack.** To post the PDF, the Slack app needs the bot scope `files:write` (reinstall the app in the workspace
  after adding it), and an admin ticks *May carry reports* on the channels in *Settings › Notifications*.

The other report keys (`reports.archiveRetentionYears`, `reports.maxDefinitions`, `reports.maxDefinitionsPerOwner`)
keep the server's defaults unless you set them in `olympos_extra_config`.

### Where reports are archived

Every report is archived to a destination before it is viewed or sent, and kept there as signed evidence. Where
that is, is `olympos_report_archive`:

| Value | What the playbook does |
|---|---|
| `local` (default) | On the VM: the directory `/var/lib/olympos/nfs/reports` (`olympos_report_archive_dir`), `olympos:olympos`, 0750. Olympos offers every directory below `/var/lib/olympos/nfs` as an NFS mount, so this one is the mount `reports`; whether it is a real NFS share or local disk makes no difference to Olympos. Nothing in Azure. |
| `blob` | In Azure: a storage account for reports, its private endpoint and DNS, the lifecycle rule and the server's role ([Blob](#blob)). On the VM: a check that the account resolves to its private endpoint and answers. No local directory. |

**The one step in Olympos**, by a global admin, after the run: *Settings › Destinations › Add destination*.

- `local`: kind **NFS**, mount **reports**, any sub-path (the dialog suggests `olympos`). The destination test warns
  that the server can delete there: on a filesystem it owns the files, which is expected.
- `blob`: kind **Azure Blob**, the account `azure_report_storage_account`, the container `azure_report_container`
  (`olympos-reports`), authentication **Managed identity**.

Then pick that destination under *Archive* in each report's editor.

**How long reports are kept.** Olympos deletes no archived report: keeping and deleting them is the storage's job,
for at least `reports.archiveRetentionYears` (7 years, 2557 days). `olympos_report_archive_days` (default 2557, never
less than that) is how long:

- `local`: forever, unless you set `olympos_report_archive_cleanup: true`. Then a daily timer
  (`olympos-report-cleanup.timer`, as the user `olympos`) deletes the report files older than
  `olympos_report_archive_days`, those whose `.tags.json` says `"olympos-tier":"report"` below a `reports/`
  directory, and nothing else. Olympos refuses to show a report whose files are gone. Off by default; a run with
  it off again removes the timer, never the reports.
- `blob`: the lifecycle rule `olympos-report` deletes a report `olympos_report_archive_days` after it was written.
  The container has no immutability policy (the owner's choice, 2026-12-01): as Olympos's install guide says, a
  compromised server could then overwrite a report; the signature shows it, and the original is kept as a previous
  version for a day and soft-deleted for 30 more.

**The local archive lives on the VM's OS disk**, next to PostgreSQL. `olympos-self` backups hold the database,
not the archive: after a recovery to a new VM, `recover.yml` makes an empty `reports` directory, and the reports
archived on the old disk cannot be viewed until their files are back at the same path.

**Moving to blob later.** Olympos records each archived report's destination and path, and always reads it from
there. Running with `olympos_report_archive: blob` and choosing the Azure Blob destination in the report editors
sends new reports to blob; the old ones stay readable from the local directory, which the playbook never deletes.
Copying the old files to the storage account does not move them as far as Olympos is concerned: it still reads them
from the disk. Keep the directory and its NFS destination for as long as those reports are to be viewed.

#### Blob

Variables: `azure_report_storage_account` (required: 3-24 lowercase letters and digits, unique in Azure),
`azure_report_container` (default `olympos-reports`), `azure_report_subnet_id` (the subnet of the private endpoint,
in the VM's VNet; default `azure_vm_subnet_id`) and `azure_report_dns_zone_id` (optional, below). The playbook
creates what is missing, with the settings of Olympos's `deploy/bicep/backup-storage.bicep`, all in
`azure_resource_group`:

- the account: StorageV2, ZRS, public network access off, no shared key, no anonymous access, TLS 1.2, HTTPS only;
  versioning, and 30 days soft delete of blobs and containers;
- the container, plain (no immutability policy);
- the lifecycle rules `olympos-report` (`olympos-tier=report`, `olympos_report_archive_days`) and
  `olympos-previous-versions` (previous versions after 1 day); other rules of the account are kept;
- the custom role `Olympos Report Writer (<account>)` (read, write and tag, no delete), assignable in
  `azure_resource_group`, assigned to the server identity on the container;
- the private endpoint `<account>-blob-pe` in `azure_report_subnet_id`, the private DNS zone
  `privatelink.blob.core.windows.net` linked to the VNet, and the endpoint's DNS record in it (a zone group);
- the lock `olympos-reports-cannot-delete` (CanNotDelete) on the account.

An existing account is adopted only with that hardening (the run stops and names what is off before any Azure
write), and never changed, except for what the list adds. A VNet can be linked to one zone of that name only: if
yours already is (a hub zone), set `azure_report_dns_zone_id` to that zone's resource ID; the endpoint's record is
then written there, and the zone's links stay yours. The VM must resolve through Azure's DNS (168.63.129.16), or a
DNS server that forwards to it, to see the private address.

Rights of the signed-in account, besides those under [Prerequisites](#prerequisites): Contributor on
`azure_resource_group` covers the account, the endpoint and the zone; `subnets/join/action` on the subnet and
`virtualNetworks/join/action` on its VNet, for the endpoint and the zone link (*Network Contributor* on the VNet);
*Owner* or *User Access Administrator* on `azure_resource_group` for the custom role, its assignment and the lock.

## PostgreSQL clients for your targets

Olympos backs up a PostgreSQL target with the lowest `pg_dump` it has at or above the target's major version, and a
dump restores only into that `pg_dump`'s major or a newer one. The VM always gets the clients 16 and 17 from PGDG,
with a local or an external database. Without more, a PostgreSQL 15 target is dumped by `pg_dump` 16 and its backup
can never go back into a PostgreSQL 15; a restore test (see [Restore runners](#restore-runners)) then runs on
PostgreSQL 16 instead and says so. List every other major your targets run:

```yaml
olympos_pg_dump_majors: [13, 14, 15]
```

Each one adds `postgresql-client-<N>` (Ubuntu, Debian) or `postgresql<N>` (Rocky, Alma), from 13 up. Set it before the
first backups of those targets: a backup already taken keeps the major it was dumped with. A major taken off the
list is not removed from the VM. `recover.yml` needs none of them: Olympos dumps its own PostgreSQL 16 with
`pg_dump` 16, which is always there ([Which copy is restored](#which-copy-is-restored)).

## Native ClickHouse backups

A ClickHouse job can take native backups: ClickHouse runs its own `BACKUP` and sends the files to the Olympos
server's ingest endpoint, an S3 listener, and the server stores them in the job's destinations (Olympos's
`docs/install.md` › Native ClickHouse backups). Without the endpoint ClickHouse jobs use the logical method. It is
off unless `olympos_ingest: true`:

| Variable | Default | What it does |
|---|---|---|
| `olympos_ingest` | `false` | Turns the endpoint on: `listen.ingest` and `ingest` in `config.yaml`. Off again, both are left out and the server opens no ingest port. |
| `olympos_ingest_port` | `9444` | The port the server listens on (1024 or higher). |
| `olympos_ingest_url` | `https://<host of olympos_gateway_url>:<port>` | `ingest.url`, how ClickHouse reaches the endpoint. Its host needs a DNS record ClickHouse resolves to the VM. |
| `olympos_ingest_tls_cert_path`, `olympos_ingest_tls_key_path` | empty | An own certificate and key on this machine for the host of the URL, copied to `/etc/olympos/tls/ingest.crt` and `.key` (a new one is picked up with a reload). Empty: Olympos's internal CA issues and renews the certificate. |

The playbook also makes `/var/lib/olympos/ingest-spill` (`ingest.spillDir`, where parts that arrive out of order
wait: up to 1 GiB per run, 4 runs by default, on the OS disk) and, where firewalld runs, opens the port in it
(turning the endpoint off does not close it again). The other limits (`ingest.maxRuns`, `maxRunDuration`,
`maxRunBytes`) keep the server's defaults unless you set them in `olympos_extra_config`. The key that signs the
backups, `olympos-manifest`, is already there ([What is never rotated](#what-is-never-rotated)).

What it leaves to you:

- **The network.** ClickHouse connects to the endpoint directly, not through the agent: allow the ClickHouse hosts
  or nodes to the VM on the port in the NSG, and their egress to it where a NetworkPolicy or a firewall restricts it.
- **ClickHouse trusts the certificate.** With the internal CA, add the Olympos CA to ClickHouse's
  `openSSL.client.caConfig` (Olympos's `docs/install.md` › ClickHouse trusts the endpoint); a restore target needs
  it too. A certificate ClickHouse already trusts avoids this: when the UI certificate is a wildcard that covers the
  ingest host, the same files can serve both.

## Restore runners

Olympos v0.7 can test a backup job's latest backup on a schedule: it restores it into a throwaway PostgreSQL or
ClickHouse server on a **restore runner**, a VM of its own with Docker next to the server, checks it and has the
server removed (Olympos's `docs/install-runner.md` and `docs/restore.md` › Restore tests). Read the runner's
security model before you add one: a runner holds production data while a test runs, and Docker access on it is
root, so it runs nothing else.

Each runner is a host in the group `olympos_runners` ([inventory/example.yml](inventory/example.yml)). `site.yml`
sets them up after the server, so an upgrade reaches the server first, as the upgrade notes ask;
`--tags runner` runs only the runners. Per runner it:

1. with `azure_vm_create: true`, creates (or adopts) the VM as for the server ([Create the VM](#create-the-vm)), with
   a data disk at LUN 0 (`azure_vm_data_disk_size_gb`, required; `azure_vm_data_disk_sku`), no managed identity and
   no DNS wait. Azure encrypts managed disks at rest; `azure_vm_encryption_at_host: true` adds encryption at host
   (the subscription needs the feature `Microsoft.Compute/EncryptionAtHost`). An adopted VM without a data disk at
   LUN 0 stops the run;
2. formats the data disk (`olympos_runner_data_disk`, default `/dev/disk/azure/scsi1/lun0`) with XFS, only when it
   holds nothing, and mounts it on `/var/lib/docker` with `pquota`: the disk bound of every test. A disk with a
   filesystem or partitions, or a `/var/lib/docker` that already has data, stops the run; it never erases or moves
   anything;
3. writes `/etc/docker/daemon.json` (`userns-remap`, no containerd image store, plus `olympos_runner_docker_daemon`)
   and installs Docker Engine from Docker's repository (its key checked by fingerprint), unless Docker is already
   there; then checks `docker info` for `userns` and `overlay2`;
4. installs the runner package of the server's `olympos_version`, verified like the server's (SHA-256 list and
   cosign), and writes `/etc/olympos-runner/runner.yaml` (the gateway, and the ingest endpoint for native ClickHouse
   restores when the server has `olympos_ingest`; `olympos_runner_limits_share`, `olympos_runner_limits_rootfs_bytes`);
5. enrolls it once, then starts it and waits until it is connected.

**The install token** is an admin's step in Olympos: *Settings › Restore runners › Add runner*, with the name of
`olympos_runner_name`, shows an install command whose last part is a one-time token (`olyr_…`, valid for an hour).
Run the playbook in a terminal and paste the token when it asks (it is not echoed), or pass it as
`olympos_runner_token` with ansible-vault or `-e`; ignore the command itself, the playbook does what it says. The
CA the runner trusts is read from the server's database over SSH, not taken from the network. A runner that is
enrolled needs no token again; one whose certificate expired (offline for 30 days) is revoked, deleted and added
again in Olympos, and the run says so.

What it leaves to you:

- **The network.** The runner only dials out: allow outbound from its subnet to the server's 8443 (and its ingest
  port for native ClickHouse restores), and to Docker's repository and registry (`download.docker.com`,
  `registry-1.docker.io`, `auth.docker.io`, `production.cloudflare.docker.com`), or the registry of the images
  you approve. No inbound port, except SSH for Ansible.
- **In Olympos:** approving images, a runner's source CIDR and its caps (*Settings › Restore runners* and the API),
  and turning tests on per job (*Test restores* in the backup wizard). The server's `restoreRunners` and
  `restoreTests` settings keep their defaults unless you set them in `olympos_extra_config`. On a VM the gateway
  sees the runner's own address, so a source CIDR of the runner subnet works as it is.
- **Revoking and wiping a runner** (Olympos's `docs/install-runner.md` › Revoke and wipe), and deleting its VM.

## Recover a lost server

`recover.yml` rebuilds the Olympos server on a new VM when the old one is lost. Use the inventory of the lost
server and change only `ansible_host` to the new VM's address (and `azure_vm_name` / `azure_vm_resource_group`
if the new Azure VM has another name). With `azure_vm_create: true`, `recover.yml` creates the new VM the same
way as `site.yml` ([Create the VM](#create-the-vm)): change `azure_vm_name` if the lost VM still exists under its
name (otherwise it is adopted, and refused because it holds data). Keep `olympos_version` at the version the lost server ran, or newer: the
server migrates an older database at start, and refuses one from a newer version.

The Azure objects of the lost server are adopted as they are: the Key Vault, `olympos-kek`, `olympos-hmac`,
`olympos-oidc-client-secret`, the Entra app, the managed identity or service principal and its Key Vault roles.
Nothing there is created, rotated or changed. The one exception: on an Azure VM, the existing managed identity
is assigned to the new VM (`az vm identity assign`), after every other check has passed. If something is missing
the run stops before the VM is touched (with `azure_vm_create`, the new VM itself is created first and stays;
the next run adopts it), and for a deleted but recoverable key or secret it prints the
`az keyvault ... recover` command. The same Key Vault is mandatory: every secret in the Olympos database is
sealed with its KEK.

Two cases, chosen by `olympos_database`:

- **`local`** (the default: PostgreSQL on the VM). The newest copy of the `olympos-self` backup is restored
  into an empty database before the server starts, as in the Olympos docs (*Restoring Olympos itself*). List
  in `olympos_recover_sources` where that job writes; with a destination group, list every member you can
  reach, since each holds its own copy:

  ```yaml
  olympos_recover_sources:
    - type: azure_blob             # read with your own az session (az storage blob ... --auth-mode login)
      account: stolymposweu
      container: olympos-backups
      prefix: ""                   # the destination's prefix
    - type: azure_blob             # the second member of the group
      account: stolymposneu
      container: olympos-backups
    - type: dir                    # a copy fetched by hand, for example from S3 or an NFS export:
      path: ~/olympos-restore      # <run_id>.zip and <run_id>.manifest.json side by side, any depth
  ```

  For an `azure_blob` source your account needs *Storage Blob Data Reader* on the container. A source that
  cannot be read is reported and skipped.
- **`external`** (for example Azure Database for PostgreSQL). The database survived the VM: the server is
  installed against it. Set `olympos_database_dsn_ref` to the Key Vault secret that holds its DSN
  (`kv://<vault>/olympos-db-dsn`); the playbook checks that the secret exists but never reads it. Only the
  PostgreSQL clients (for backups of your targets, [PostgreSQL clients for your
  targets](#postgresql-clients-for-your-targets)) are installed on the VM, no server.

Then:

1. Create the new VM (a supported OS, see Prerequisites) and point the DNS names of `olympos_public_url` and
   `olympos_gateway_url` at it. With `azure_vm_create`, skip this step: the run creates the VM and waits for
   the DNS records.
2. Change the inventory as above.
3. Run it:

   ```sh
   ansible-playbook -i inventory/prod.yml recover.yml
   ```

4. Check as in *Restoring Olympos itself* › Check: sign in (grants are back), agents reconnect within a minute
   (their certificates were issued by the restored internal CA), backup jobs and schedules are back. Runs after
   the dump time are missing from the history, but their blobs are still in the destinations.

### Which copy is restored

Every manifest of an `olympos-self` copy is read (per `azure_blob` source the newest `olympos_recover_scan`,
default 10, by blob path, which holds the date) and the copy that finished last wins; on a tie, the one from
the source listed first. Copies of other targets are ignored. To restore an older run, set
`olympos_recover_run_id` to its `run_id`. The copy is fetched to `.cache/recover/` on the control node and its
SHA-256 must match `blob.sha256` in its own manifest; if it does not, the run stops and nothing is restored
(list another member first, or pin another run). The dump inside is restored with `pg_restore --no-owner
--exit-on-error` as the `olympos` user into a new database `olympos_restored`, which then replaces the empty
`olympos`. The `pg_restore` has the major version of the `pg_dump` that wrote the dump (Olympos dumps a
PostgreSQL 16 with `pg_dump` 16), not the newest installed: `pg_restore` 17 sends `SET transaction_timeout`,
which a PostgreSQL 16 server rejects. A dump written by a newer `pg_dump` than the server (not what Olympos
does) stops the run with the commands to restore it by hand. A dump that needs a newer `pg_restore` or PostgreSQL server than the VM has stops the run.

`.cache/recover/` holds the whole Olympos database while the run is in progress (mode 0700); it is removed when
`recover.yml` succeeds, and the dump on the VM is removed right after the restore.

### Re-running it, and what it refuses

`recover.yml` is safe to run again. After a restore it writes `/var/lib/olympos/recovered-from.json` (which run,
from where); a later run sees it and does not restore again, so a run that failed after the restore (for example
while waiting for `/readyz`) just continues. A failed restore drops `olympos_restored`, so the next run starts
from the same empty database. It refuses to run:

- on a VM that has an Olympos database with data it did not restore itself (wrong `ansible_host`? To keep that
  data, run `site.yml` instead);
- on a VM with another version of `olympos-server` installed (upgrade with `site.yml` after the recovery).

After the recovery, upgrades go through `site.yml` as usual. `site.yml` supports only the local database: a
server on an external database is upgraded by hand for now.

Scheduled reports (v0.6) after a recovery: reports archived before the dump are viewed as before, as long as every
version of `olympos-report-signing` is kept. Reports whose period ended after the dump are made again, marked late;
where the earlier report's objects are still in the archive, the new one cannot overwrite them and its archive
fails with `report.archive_failed` (Olympos's `docs/restore-olympos.md`, "Scheduled reports after a restore").

## What is never rotated

These are created only when absent. A re-run never replaces them, because a new HMAC key breaks stored state
and a new KEK makes stored credentials and self backups unreadable:

- the Key Vault key `olympos-kek`
- the Key Vault key `olympos-manifest` (EC P-256; it signs the manifests of native ClickHouse backups, and a
  manifest verifies only with the key version that signed it)
- the Key Vault key `olympos-report-signing` (EC P-256; from Olympos v0.6 it signs the manifests of archived
  reports, which verify only with the key version that signed them)
- the Key Vault secret `olympos-hmac`
- the Entra client secret `olympos-oidc-client-secret`

If a key is missing while the VM already has an Olympos database with data, or if a key is deleted but
recoverable, the run stops and prints the recover command instead of creating a new one. The two signing keys,
`olympos-manifest` and `olympos-report-signing`, are the exception to the first rule: they are created next to
existing data too, since a server installed before Olympos v0.4 (v0.6) never had them and a new one only signs
what is written from then on. A deleted but recoverable one still stops the run. The server identity gets
*Key Vault Crypto User* on all three keys. Servers before v0.6 do not use `olympos-report-signing`; it is created
anyway, so an upgrade to v0.6 needs no Azure change. Keep every version of it enabled for as long as reports are
archived (7 years by default): a report it signed is refused once its version is disabled or deleted. The
playbook never adds, disables or deletes key versions.

`/etc/olympos/config.yaml` is the opposite of these: the playbook owns it and renders it on every
run. Do not edit it by hand; put extra settings in `olympos_extra_config`.

## What happens to Azure objects that already exist

Existing objects are adopted, not left alone. Each gets exactly this, and nothing is removed:

- **Entra app** (found by `azure_app_name` when exactly one matches, or pinned with `azure_app_client_id`):
  the redirect URI `<public URL>/auth/callback` is added to the existing ones; ID token issuance is turned on;
  the delegated permissions `openid`, `profile` and `email` are added; **Assignment required is turned on** for
  its enterprise application; the admins from the inventory are assigned; a new client secret is appended
  (existing credentials stay) only if the vault has no `olympos-oidc-client-secret`; and tenant-wide admin
  consent is attempted. Warning: Assignment required locks out everyone who is not assigned. Adopting an app
  that other people already use to sign in (a lab, for example) stops them from signing in.
- **Key Vault**: no setting is changed. The signed-in user gets *Key Vault Crypto Officer* and *Key Vault
  Secrets Officer* on it, which needs *User Access Administrator* or *Owner* on the vault.
- **VM**: the managed identity is added to it; identities it already has are kept.

The same holds for an app pinned with `azure_app_client_id`. Run the `--check --diff --tags azure` dry run
above first when the tenant is not yours alone.

## Rotating the client secret by hand

The client secret expires after two years. To rotate it, create a new secret for the Entra app and store it
under the same name in Key Vault; the server reads it from there. Replace the placeholders with your values.

```sh
# The client ID of the app: azure_app_client_id when you set it (preferred)
APP_ID=<azure_app_client_id>
# Without azure_app_client_id: look it up by name (matches names that START with it; check there is one result)
# APP_ID=$(az ad app list --display-name <azure_app_name> --query '[].appId' -o tsv)
NEW_SECRET=$(az ad app credential reset --id "$APP_ID" --append --years 2 --query password -o tsv)
printf '%s' "$NEW_SECRET" | az keyvault secret set --subscription <azure_subscription_id> \
  --vault-name <azure_key_vault_name> --name olympos-oidc-client-secret --file /dev/stdin --output none
unset NEW_SECRET
```

The secret goes in through stdin, so it never appears in a process list.

Then restart the service on the VM (`sudo systemctl restart olympos-server`) and sign in once to check. Remove
the old credential in the Entra portal afterwards. The playbook reuses whatever the vault holds and does not
touch it.
