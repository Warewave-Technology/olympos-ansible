# olympos-ansible

Installs an Olympos server (systemd package) on one VM, together with the Azure resources it needs: Key Vault,
KEK and HMAC key, a server identity, the Entra app registration and the admin assignments. Give it a release
tag, the VM's address and the admins' Entra object IDs; it ends with a server that answers `/readyz`. Running
it again with a newer tag upgrades. See [DESIGN.md](DESIGN.md) for the decisions behind it.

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
