# olympos-ansible

Installs an Olympos server (systemd package) on one VM, together with the Azure resources it needs: Key Vault,
KEK and HMAC key, a server identity, the Entra app registration and the admin assignments. Give it a release
tag, the VM's address and the admins' Entra object IDs; it ends with a server that answers `/readyz`. Running
it again with a newer tag upgrades. See [DESIGN.md](DESIGN.md) for the decisions behind it.

## Prerequisites

Control node (the machine you run Ansible on):

- Ansible core 2.21 and the collections `ansible.posix` and `community.general`. No other Python packages, no
  `azure.azcollection`.
- The Azure CLI, already signed in by you (`az login`). The playbook never runs `az login`, `az logout` or
  `az account set`; the subscription is passed to every command.
- `cosign`, used to verify the release before anything is copied to the VM:

  ```sh
  brew install cosign
  ```

Azure rights of the signed-in account:

- Contributor (or Owner) on the resource group.
- *User Access Administrator* or *Owner* for the role assignments.
- Rights to create app registrations.
- *Privileged Role Administrator* or *Global Administrator* for the Microsoft Graph app role assignment
  (`User.ReadBasic.All` for the server identity) and the tenant-wide admin consent. If one of these steps fails
  for lack of rights, the run continues and prints the exact command for an administrator to run.

Target VM: SSH access with a sudo-capable user and Python. Supported: Ubuntu 22.04/24.04, Debian 12,
Rocky/Alma 9. The playbook does not create the VM, DNS records or firewall rules.

## Run

```sh
cp inventory/example.yml inventory/prod.yml   # inventory/*.yml is ignored by git, except example.yml
$EDITOR inventory/prod.yml                    # every variable is commented
ansible-playbook -i inventory/prod.yml site.yml
```

The inventory has one group, `olympos`, with one VM. Run a part only with tags: `--tags release`,
`--tags azure`, `--tags server`. The facts play always runs.

`site.yml` has three plays:

1. Read-only facts from the VM: architecture, OS family, installed Olympos version, and whether an Olympos
   database with data already exists. If PostgreSQL is installed but cannot be queried (for example the
   service is stopped), the run stops instead of assuming there is no data: start PostgreSQL and run again.
2. On the control node: download and verify the release (checksums and `cosign verify-blob`), then the Azure
   resources.
3. On the VM: PostgreSQL, the package, `/etc/olympos/config.yaml`, TLS files, service.

`make lint` runs `ansible-lint` and a syntax check.

## Upgrade

Set `olympos_version` to the new tag and run the playbook again. Before the package is installed, the play
checks the free space on `/var/lib/olympos` and writes a dump to
`/var/lib/olympos/pre-upgrade/<old-version>-<UTC timestamp>.dump`. If the dump fails, the run stops before the
package changes. Old dumps are not deleted. A tag older than the installed version stops the run (no
downgrades).

## What is never rotated

These are created only when absent. A re-run never replaces them, because a new HMAC key breaks stored state
and a new KEK makes stored credentials and self backups unreadable:

- the Key Vault key `olympos-kek`
- the Key Vault secret `olympos-hmac`
- the Entra client secret `olympos-oidc-client-secret`

Existing Azure objects are verified, never changed. If a key is missing while the VM already has an Olympos
database with data, or if a key is deleted but recoverable, the run stops and prints the recover command
instead of creating a new one.

`/etc/olympos/config.yaml` is the opposite: the playbook owns it and renders it on every run. Do not edit it by
hand; put extra settings in `olympos_extra_config`.

## Rotating the client secret by hand

The client secret expires after two years. To rotate it, create a new secret for the Entra app and store it
under the same name in Key Vault; the server reads it from there. Replace the placeholders with your values.

```sh
APP_ID=$(az ad app list --display-name <azure_app_name> --query '[0].appId' -o tsv)
NEW_SECRET=$(az ad app credential reset --id "$APP_ID" --append --years 2 --query password -o tsv)
az keyvault secret set --subscription <azure_subscription_id> --vault-name <azure_key_vault_name> \
  --name olympos-oidc-client-secret --value "$NEW_SECRET" --output none
unset NEW_SECRET
```

Then restart the service on the VM (`sudo systemctl restart olympos-server`) and sign in once to check. Remove
the old credential in the Entra portal afterwards. The playbook reuses whatever the vault holds and does not
touch it.
