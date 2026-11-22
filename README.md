# olympos-ansible

Installs an Olympos server (systemd package) on one VM, together with the Azure resources it needs: Key Vault,
KEK and HMAC key, a server identity, the Entra app registration and the admin assignments. Give it a release
tag, the VM's address and the admins' Entra object IDs; it ends with a server that answers `/readyz`. Running
it again with a newer tag upgrades. When the VM is lost, `recover.yml` rebuilds the server on a new one from the
existing Azure objects and the latest Olympos self backup ([Recover a lost server](#recover-a-lost-server)). See
[DESIGN.md](DESIGN.md) for the decisions behind it.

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
- *User Access Administrator* or *Owner* for the role assignments.
- Rights to create app registrations.
- For the Microsoft Graph app role assignment (`User.ReadBasic.All` for the server identity): *Privileged Role
  Administrator* or *Global Administrator*. For the tenant-wide admin consent of the sign-in scopes: *Cloud
  Application Administrator*, *Application Administrator* or *Global Administrator*. If one of these two steps
  fails for lack of rights, the run continues and prints the exact command for an administrator to run.

Target VM: SSH access with a sudo-capable user and Python. Supported: Ubuntu 22.04/24.04, Debian 12,
Rocky/Alma 9. The playbook does not create the VM, DNS records or firewall rules.

## Run

```sh
cp inventory/example.yml inventory/prod.yml   # inventory/*.yml is ignored by git, except example.yml
$EDITOR inventory/prod.yml                    # every variable is commented
ansible-playbook -i inventory/prod.yml site.yml
```

The inventory has one group, `olympos`, with one VM. Two parts run on their own with tags: `--tags release`
(download and verify only) and `--tags azure` (the Azure resources only). The facts play always runs. There is
no `--tags server`: the server play needs the facts of the earlier plays and values they produce (the identity,
the vault, the app), so to re-render the config or reinstall, run the whole playbook; it is idempotent.

### First look at a real tenant

```sh
ansible-playbook -i inventory/<name>.yml site.yml --check --diff --tags azure
```

This is the safe dry run: it shows what the Azure part would create or change, and changes nothing. A full
`--check` is not supported (the release downloads are skipped in check mode, so the later plays have nothing
to work with).

`site.yml` has three plays:

1. Read-only facts from the VM: architecture, OS family, installed Olympos version, and whether an Olympos
   database with data already exists. If PostgreSQL is installed but cannot be queried (for example the
   service is stopped), the run stops instead of assuming there is no data: start PostgreSQL and run again.
2. On the control node: download and verify the release (checksums and `cosign verify-blob`), then the Azure
   resources.
3. On the VM: PostgreSQL, the package, `/etc/olympos/config.yaml`, TLS files, service.

Play 1 lives in `facts.yml`, which `recover.yml` uses too.

`make lint` runs `ansible-lint` and a syntax check.

## Tests

None of them talks to Azure: `az` is the fake in `tests/fake_az`, which keeps its state in a JSON file, and the
scripts refuse to run when `az` on `PATH` is anything else.

```sh
python3 -m unittest tests/test_filters.py                         # filters (asset names, backup choice)
tests/run_azure_cases.sh                                           # the azure role, ~20 cases
tests/run_azure_cases.sh --cases tests/recover_cases.json          # recover_azure and recover_backup
tests/run_e2e.sh                                                   # site.yml on Ubuntu and Rocky containers
tests/run_recover_e2e.sh                                           # recover.yml on Ubuntu and Rocky containers
```

The two `run_*e2e.sh` scripts start systemd containers (`docker`, `community.docker`) and download the release
packages and PostgreSQL from the internet; each takes a while.

## Upgrade

Set `olympos_version` to the new tag and run the playbook again. Before the package is installed, the play
checks the free space on `/var/lib/olympos` and writes a dump to
`/var/lib/olympos/pre-upgrade/<old-version>-<UTC timestamp>.dump`. If the dump fails, the run stops before the
package changes. Old dumps are not deleted. A tag older than the installed version stops the run (no
downgrades).

## Recover a lost server

`recover.yml` rebuilds the Olympos server on a new VM when the old one is lost. Use the inventory of the lost
server and change only `ansible_host` to the new VM's address (and `azure_vm_name` / `azure_vm_resource_group`
if the new Azure VM has another name). Keep `olympos_version` at the version the lost server ran, or newer: the
server migrates an older database at start, and refuses one from a newer version.

The Azure objects of the lost server are adopted as they are: the Key Vault, `olympos-kek`, `olympos-hmac`,
`olympos-oidc-client-secret`, the Entra app, the managed identity or service principal and its Key Vault roles.
Nothing there is created, rotated or changed. The one exception: on an Azure VM, the existing managed identity
is assigned to the new VM (`az vm identity assign`), after every other check has passed. If something is missing
the run stops before the VM is touched, and for a deleted but recoverable key or secret it prints the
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
  PostgreSQL client (for backups of your targets) is installed on the VM, no server.

Then:

1. Create the new VM (a supported OS, see Prerequisites) and point the DNS names of `olympos_public_url` and
   `olympos_gateway_url` at it.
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

## What is never rotated

These are created only when absent. A re-run never replaces them, because a new HMAC key breaks stored state
and a new KEK makes stored credentials and self backups unreadable:

- the Key Vault key `olympos-kek`
- the Key Vault secret `olympos-hmac`
- the Entra client secret `olympos-oidc-client-secret`

If a key is missing while the VM already has an Olympos database with data, or if a key is deleted but
recoverable, the run stops and prints the recover command instead of creating a new one.

`/etc/olympos/config.yaml` is the opposite of these three: the playbook owns it and renders it on every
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
