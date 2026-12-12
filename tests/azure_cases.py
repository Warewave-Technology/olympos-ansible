#!/usr/bin/env python3
"""Runs the azure role against the fake az for every case in tests/azure_cases.json, or the recover roles for
every case in tests/recover_cases.json, or vm.yml for every case in tests/vm_cases.json (--cases).

tests/report_storage_cases.json runs the azure role with olympos_report_archive: blob.

Started by tests/run_azure_cases.sh (which puts tests/fake_az first on PATH). Python 3 standard library
only. Usage: tests/run_azure_cases.sh [--cases tests/recover_cases.json] [--keep] [case-name ...]
"""

import copy
import hashlib
import base64
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # -I leaves the script's directory out
import self_copy  # noqa: E402  (tests/self_copy.py)

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
FAKE_AZ = os.path.join(HERE, "fake_az", "az")
GRAPH_APP_ID = "00000003-0000-0000-c000-000000000000"
CRYPTO_USER = "12338af0-0e69-4776-bea7-57ae8d297424"
SECRETS_OFFICER = "b86a8fe4-44ce-4948-aee5-eccb2c155cd7"
CRYPTO_OFFICER = "14b46e9e-c2b7-41b4-b07b-48a6ebf60603"
DEFAULT_ROLE = "00000000-0000-0000-0000-000000000000"

WRITE_COMMANDS = {
    ("group", "create"), ("keyvault", "create"), ("keyvault", "key", "create"), ("keyvault", "secret", "set"),
    ("role", "assignment", "create"), ("identity", "create"), ("vm", "identity", "assign"),
    ("ad", "app", "create"), ("ad", "app", "update"), ("ad", "app", "permission", "add"),
    ("ad", "app", "permission", "admin-consent"), ("ad", "app", "credential", "reset"),
    ("ad", "sp", "create"), ("ad", "sp", "update"), ("vm", "create"), ("vm", "run-command", "invoke"),
    ("storage", "account", "create"), ("storage", "account", "blob-service-properties", "update"),
    ("storage", "container-rm", "create"), ("storage", "account", "management-policy", "create"),
    ("role", "definition", "create"), ("network", "private-endpoint", "create"),
    ("network", "private-endpoint", "dns-zone-group", "create"), ("network", "private-dns", "zone", "create"),
    ("network", "private-dns", "link", "vnet", "create"), ("lock", "create"),
}


class CaseFailure(Exception):
    pass


def words(argv):
    out = []
    for a in argv:
        if a.startswith("-"):
            break
        out.append(a)
    return tuple(out)


def is_write(argv):
    w = words(argv)
    if w in WRITE_COMMANDS:
        return True
    if w == ("rest",):
        for i, a in enumerate(argv):
            if a in ("--method", "-m") and i + 1 < len(argv) and argv[i + 1].lower() != "get":
                return True
    return False


def read_log(path):
    if not os.path.exists(path):
        return []
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


# ---------------------------------------------------------------- static checks

SECRET_TASK_MARKERS = [
    (re.compile(r"credential reset(?![^\n]*--cert)"), "creates the Entra client secret"),
    (re.compile(r"openssl rand"), "generates the HMAC key"),
    # identity.yml names the PEM path olympos_sp_pem only in the task that reads the PEM.
    (re.compile(r"olympos_sp_pem"), "reads the service principal PEM"),
    # roles/runner/tasks/enroll.yml: asks for, takes and passes on a restore runner's install token.
    (re.compile(r"echo: false|olympos_runner_token_effective:|stdin: .*olympos_runner_token"), "sees a runner's install token"),
]


def static_no_log_check():
    """Every task that sees the client secret, the HMAC value, the SP PEM or a runner's install token has no_log: true."""
    problems = []
    seen = 0
    files = [os.path.join(ROOT, "roles", role, "tasks", fn)
             for role in ("azure", "recover_azure", "runner")
             for fn in sorted(os.listdir(os.path.join(ROOT, "roles", role, "tasks")))]
    for path in files:
        fn = os.path.relpath(path, os.path.join(ROOT, "roles"))
        text = open(path).read()
        # Split into task blocks at every "- name:" line (blocks nest, so a block's own header is a task too;
        # the marker must then be inside that header's text, which only happens for leaf tasks here).
        parts = re.split(r"(?m)^(?=\s*- name:)", text)
        for part in parts:
            for rx, why in SECRET_TASK_MARKERS:
                if rx.search(part):
                    seen += 1
                    if not re.search(r"(?m)^\s+no_log: true\s*$", part):
                        name = re.search(r"- name: (.*)", part)
                        problems.append("{}: task '{}' {} but has no 'no_log: true'".format(
                            fn, name.group(1) if name else "?", why))
    if seen < 6:
        problems.append("expected at least 6 secret-handling tasks in roles/*/tasks, found {}".format(seen))
    return problems


# ---------------------------------------------------------------- state checks

def one_app(state, name):
    apps = [a for a in state["apps"] if a["displayName"] == name]
    if len(apps) != 1:
        raise CaseFailure("expected one app named {}, found {}".format(name, len(apps)))
    return apps[0]


def sp_for(state, app_id):
    sps = [s for s in state["sps"] if s["appId"] == app_id]
    if len(sps) != 1:
        raise CaseFailure("expected one service principal for app {}, found {}".format(app_id, len(sps)))
    return sps[0]


def assert_(cond, msg):
    if not cond:
        raise CaseFailure(msg)


def graph_sp(state):
    return sp_for(state, GRAPH_APP_ID)


def graph_ids(state):
    g = graph_sp(state)
    scopes = {s["value"]: s["id"] for s in g["oauth2PermissionScopes"]}
    roles = {r["value"]: r["id"] for r in g["appRoles"]}
    return g, scopes, roles


def has_ra(state, principal, role, scope):
    return [r for r in state["role_assignments"]
            if r["principalId"] == principal and r["roleDefinitionGuid"] == role and r["scope"].lower() == scope.lower()]


def server_principal(state, v):
    if v["olympos_azure_vm"]:
        i = state["identities"].get("{}/{}".format(v["azure_resource_group"], v["azure_identity_name"]))
        assert_(i is not None, "managed identity missing")
        return i["principalId"]
    app = one_app(state, v["azure_sp_name"])
    return sp_for(state, app["appId"])["id"]


def check_fresh_world(state, v, facts, ctx, graph_rights=True, consent=None):
    consent = graph_rights if consent is None else consent
    sub = v["azure_subscription_id"]
    kv = state["vaults"].get(v["azure_key_vault_name"])
    assert_(kv is not None, "vault missing")
    assert_(kv["enableRbacAuthorization"] and kv["enableSoftDelete"] and kv["enablePurgeProtection"],
            "vault flags wrong: {}".format(kv))
    assert_(kv["softDeleteRetentionInDays"] == 90 and kv["sku"] == "premium", "vault retention/sku wrong")
    kv_id = "/subscriptions/{}/resourceGroups/{}/providers/Microsoft.KeyVault/vaults/{}".format(
        sub, kv["resourceGroup"], kv["name"])
    kek = kv["keys"].get("olympos-kek")
    assert_(kek is not None, "olympos-kek missing")
    assert_(kek.get("kty") == "RSA" and kek.get("size") == 3072 and kek.get("ops") == ["wrapKey", "unwrapKey"],
            "olympos-kek parameters wrong: {}".format(kek))
    assert_(len(kek["versions"]) == 1, "olympos-kek has {} versions (rotated!)".format(len(kek["versions"])))
    hmac = kv["secrets"].get("olympos-hmac")
    assert_(hmac is not None, "olympos-hmac missing")
    assert_(len(hmac["versions"]) == 1, "olympos-hmac rotated")
    assert_(re.fullmatch(r"[0-9a-f]{64}", hmac["value"]) is not None,
            "olympos-hmac is not 64 hex characters (newline?): {!r}".format(hmac["value"][:6] + "..."))
    assert_(hmac["source"] == "file:/dev/stdin", "olympos-hmac not written through stdin: " + hmac["source"])
    app = one_app(state, v["azure_app_name"])
    cs = kv["secrets"].get("olympos-oidc-client-secret")
    assert_(cs is not None, "olympos-oidc-client-secret missing")
    assert_(len(cs["versions"]) == 1, "client secret rotated")
    assert_(cs["source"] == "file:/dev/stdin", "client secret not written through stdin")
    assert_(cs["value"] in [c.get("secretText") for c in app["passwordCredentials"]],
            "vault client secret is not the app's password (newline or wrong app?)")
    redirect = v["olympos_public_url"].rstrip("/") + "/auth/callback"
    assert_(redirect in app["web"]["redirectUris"], "redirect URI missing: {}".format(app["web"]["redirectUris"]))
    assert_(app["web"]["implicitGrantSettings"]["enableIdTokenIssuance"] is True, "ID token issuance off")
    g, scopes, roles = graph_ids(state)
    rra = [r for r in app["requiredResourceAccess"] if r["resourceAppId"] == GRAPH_APP_ID]
    assert_(len(rra) == 1, "Graph requiredResourceAccess entries: {}".format(len(rra)))
    ids = [a["id"] for a in rra[0]["resourceAccess"] if a["type"] == "Scope"]
    for s in ("openid", "profile", "email"):
        assert_(ids.count(scopes[s]) == 1, "delegated scope {} present {} times".format(s, ids.count(scopes[s])))
    assert_(not [a for a in rra[0]["resourceAccess"] if a["type"] == "Role"], "app got a Graph application role")
    sp = sp_for(state, app["appId"])
    assert_(sp["appRoleAssignmentRequired"] is True, "assignment required is off")
    for admin in v["olympos_admin_object_ids"]:
        n = [r for r in state["app_role_assignments"]
             if r["principalId"] == admin and r["resourceId"] == sp["id"] and r["appRoleId"] == DEFAULT_ROLE]
        assert_(len(n) == 1, "admin {} assigned {} times".format(admin, len(n)))
    user = state["signed_in_user"]["id"]
    for role in (CRYPTO_OFFICER, SECRETS_OFFICER):
        assert_(len(has_ra(state, user, role, kv_id)) == 1, "signed-in user lacks role {} on vault".format(role))
    sp_principal = server_principal(state, v)
    assert_(len(has_ra(state, sp_principal, CRYPTO_USER, kv_id + "/keys/olympos-kek")) == 1,
            "server lacks Crypto User on the key")
    assert_(len(has_ra(state, sp_principal, SECRETS_OFFICER, kv_id)) == 1, "server lacks Secrets Officer on vault")
    check_manifest_key(state, v, facts, ctx)
    check_report_signing_key(state, v, facts, ctx)
    graph_role = [r for r in state["app_role_assignments"]
                  if r["principalId"] == sp_principal and r["resourceId"] == g["id"]]
    grants = [x for x in state["grants"] if x["clientId"] == sp["id"] and x["resourceId"] == g["id"]
              and x["consentType"] == "AllPrincipals"]
    if graph_rights:
        assert_(len(graph_role) == 1 and graph_role[0]["appRoleId"] == roles["User.ReadBasic.All"],
                "server Graph app role wrong: {}".format(graph_role))
    else:
        assert_(not graph_role, "Graph app role assigned although denied")
    if consent:
        assert_(len(grants) == 1 and set(grants[0]["scope"].split()) >= {"openid", "profile", "email"},
                "admin consent missing: {}".format(grants))
    else:
        assert_(not grants, "admin consent granted although refused")
    expect_facts = {"olympos_tenant_id": v["azure_tenant_id"], "olympos_app_client_id": app["appId"],
                    "olympos_kv_name": v["azure_key_vault_name"]}
    for k, val in expect_facts.items():
        assert_(facts.get(k) == val, "fact {} = {!r}, expected {!r}".format(k, facts.get(k), val))
    # The sign-in app itself never gets an app role (DESIGN: no Graph application permission).
    assert_(not [r for r in state["app_role_assignments"] if r["principalId"] == sp["id"]],
            "sign-in app's service principal got an app role")


def check_signing_key(state, v, name):
    """A signing key: EC P-256 for sign and verify, never rotated, and the server identity holds Key Vault
    Crypto User on it."""
    kv = state["vaults"][v["azure_key_vault_name"]]
    kv_id = "/subscriptions/{}/resourceGroups/{}/providers/Microsoft.KeyVault/vaults/{}".format(
        v["azure_subscription_id"], kv["resourceGroup"], kv["name"])
    key = kv["keys"].get(name)
    assert_(key is not None, "{} missing".format(name))
    assert_(key.get("kty") == "EC" and key.get("curve") == "P-256" and key.get("ops") == ["sign", "verify"],
            "{} parameters wrong: {}".format(name, key))
    assert_(len(key["versions"]) == 1, "{} has {} versions (rotated!)".format(name, len(key["versions"])))
    assert_(len(has_ra(state, server_principal(state, v), CRYPTO_USER, kv_id + "/keys/" + name)) == 1,
            "server lacks Crypto User on {}".format(name))


def check_manifest_key(state, v, facts, ctx):
    """olympos-manifest (Olympos docs/install.md, "The manifest key") signs native ClickHouse backup manifests."""
    check_signing_key(state, v, "olympos-manifest")


def check_report_signing_key(state, v, facts, ctx):
    """olympos-report-signing (Olympos v0.6) signs the manifests of archived reports."""
    check_signing_key(state, v, "olympos-report-signing")


def check_no_graph_role(state, v, facts, ctx):
    check_fresh_world(state, v, facts, ctx, graph_rights=False)


def check_no_admin_consent(state, v, facts, ctx):
    check_fresh_world(state, v, facts, ctx, graph_rights=True, consent=False)


def check_azure_vm_identity(state, v, facts, ctx):
    key = "{}/{}".format(v["azure_resource_group"], v["azure_identity_name"])
    i = state["identities"].get(key)
    assert_(i is not None, "identity missing")
    vm = state["vms"]["{}/{}".format(v["azure_vm_resource_group"], v["azure_vm_name"])]
    assigned = [x for x in vm["userAssignedIdentities"] if x.lower().endswith("/" + v["azure_identity_name"])]
    assert_(len(assigned) == 1, "identity assigned to the VM {} times".format(len(assigned)))
    assert_(facts.get("olympos_identity_client_id") == i["clientId"], "olympos_identity_client_id wrong")
    assert_(not facts.get("olympos_sp_client_id"), "olympos_sp_client_id set in Azure VM mode")


def check_non_azure_sp(state, v, facts, ctx):
    app = one_app(state, v["azure_sp_name"])
    sp_for(state, app["appId"])
    creds = app["keyCredentials"]
    assert_(len(creds) == 1, "service principal has {} certificate credentials".format(len(creds)))
    assert_(creds[0]["customKeyIdentifier"] == ctx["cert_thumbprint"], "certificate thumbprint differs")
    assert_(not app["passwordCredentials"], "server app got a client secret")
    assert_(not state["identities"], "a managed identity was created in non-Azure mode")
    assert_(facts.get("olympos_sp_client_id") == app["appId"], "olympos_sp_client_id wrong")
    assert_(not facts.get("olympos_identity_client_id"), "olympos_identity_client_id set in non-Azure mode")


def check_nothing_created(state, v, facts, ctx):
    before = copy.deepcopy(ctx["initial_state"])
    after = copy.deepcopy(state)
    after.pop("_fail_counts", None)
    before.pop("_fail_counts", None)
    assert_(before == after, "check mode changed the fake Azure state")


def check_secrets_untouched(state, v, facts, ctx):
    init = ctx["initial_state"]["vaults"][v["azure_key_vault_name"]]
    now = state["vaults"][v["azure_key_vault_name"]]
    for name, s in init["secrets"].items():
        assert_(now["secrets"][name]["value"] == s["value"] and now["secrets"][name]["versions"] == s["versions"],
                "existing secret {} was changed".format(name))
    for name, k in init["keys"].items():
        assert_(now["keys"][name]["versions"] == k["versions"], "existing key {} was rotated".format(name))


def check_adopted_app(state, v, facts, ctx):
    init_apps = {a["id"]: a for a in ctx["initial_state"]["apps"]}
    apps = {a["id"]: a for a in state["apps"]}
    assert_(len(apps) == 2, "apps were created or removed")
    other = apps["a1000000-0000-4000-8000-000000000001"]
    assert_(other == init_apps["a1000000-0000-4000-8000-000000000001"], "the other app was changed")
    app = apps["a1000000-0000-4000-8000-000000000002"]
    assert_(app["web"]["redirectUris"] == ["https://old.example.com/cb", "https://olympos.example.com/auth/callback"],
            "redirect URIs: {}".format(app["web"]["redirectUris"]))
    assert_(app["web"]["implicitGrantSettings"]["enableIdTokenIssuance"] is True, "ID token issuance off")
    assert_(app["signInAudience"] == "AzureADMultipleOrgs", "sign-in audience of the adopted app changed")
    _, scopes, _ = graph_ids(state)
    rra = [r for r in app["requiredResourceAccess"] if r["resourceAppId"] == GRAPH_APP_ID]
    ids = [a["id"] for a in rra[0]["resourceAccess"]]
    want = [scopes["User.Read"], scopes["openid"], scopes["profile"], scopes["email"]]
    assert_(sorted(ids) == sorted(want), "Graph scopes on the adopted app: {}".format(ids))
    old = [c for c in app["passwordCredentials"] if c["keyId"] == "k0000000-0000-4000-8000-000000000001"]
    assert_(len(old) == 1, "the adopted app's existing client secret was removed")
    assert_(len(app["passwordCredentials"]) == 2, "expected one new client secret")
    cs = state["vaults"][v["azure_key_vault_name"]]["secrets"]["olympos-oidc-client-secret"]
    assert_(cs["value"] != "old-password-not-in-vault" and cs["value"] in
            [c["secretText"] for c in app["passwordCredentials"]], "vault holds the wrong client secret")
    assert_(facts.get("olympos_app_client_id") == app["appId"], "olympos_app_client_id is not the pinned app")


def check_client_secret_reused(state, v, facts, ctx):
    app = one_app(state, v["azure_app_name"])
    sp = sp_for(state, app["appId"])
    assert_(sp["appRoleAssignmentRequired"] is True, "assignment required is off")
    assert_(not app["passwordCredentials"], "a new client secret was created although the vault has one")
    assert_(facts.get("olympos_app_client_id") == app["appId"], "olympos_app_client_id wrong")


def check_dump_matches_choice(state, v, facts, ctx):
    run_id = facts.get("olympos_restore_run_id")
    assert_(run_id in ctx.get("dump_sha", {}), "no copy was chosen (olympos_restore_run_id {!r})".format(run_id))
    assert_(facts.get("olympos_restore_dump_sha256") == ctx["dump_sha"][run_id],
            "the dump on the control node is not the database dump of run {}".format(run_id))


def check_world_unchanged(state, v, facts, ctx):
    """recover.yml changes nothing in Azure except the VM's identities."""
    before = copy.deepcopy(ctx["setup_state"])
    after = copy.deepcopy(state)
    for st in (before, after):
        st.pop("vms", None)
        st.pop("_fail_counts", None)
    assert_(before == after, "the Azure state changed beyond the VM's identities")


def the_vm(state, v):
    vm = state["vms"].get("{}/{}".format(v["azure_vm_resource_group"], v["azure_vm_name"]))
    assert_(vm is not None, "the VM is not in the fake state")
    return vm


def known_host(path, ip):
    """The key lines ssh-keygen finds for ip in a known_hosts file ([] when none)."""
    if not os.path.exists(path):
        return []
    p = subprocess.run(["ssh-keygen", "-F", ip, "-f", path], capture_output=True, text=True)
    return [ln for ln in p.stdout.splitlines() if ln and not ln.startswith("#")]


def check_vm_facts(vm, v, facts):
    assert_(facts.get("ansible_host") == vm["privateIp"],
            "ansible_host is {!r}, not the VM's private IP {}".format(facts.get("ansible_host"), vm["privateIp"]))
    assert_(facts.get("olympos_vm_private_ip") == vm["privateIp"], "olympos_vm_private_ip wrong")
    # What ssh itself makes of the arguments, split the way Ansible's ssh connection splits them (shlex).
    args = shlex.split(facts.get("ansible_ssh_common_args", ""))
    p = subprocess.run(["ssh", "-G", "-F", "/dev/null"] + args + [vm["privateIp"]], capture_output=True, text=True,
                       stdin=subprocess.DEVNULL)
    files = [ln.split(" ", 1)[1] for ln in p.stdout.splitlines() if ln.startswith("userknownhostsfile ")]
    want = " ".join([os.path.expanduser(v["olympos_known_hosts_file"]), os.path.expanduser(v["olympos_user_known_hosts_file"])])
    assert_(files == [want], "ssh reads the known_hosts files {} from ansible_ssh_common_args {!r}, expected [{!r}] ({})"
            .format(files, facts.get("ansible_ssh_common_args"), want, p.stderr.strip()))


def check_vm_created(state, v, facts, ctx):
    vm = the_vm(state, v)
    c = vm["create"]
    want = {"--subnet": [v["azure_vm_subnet_id"]], "--image": [v["azure_vm_image"]], "--location": [v["azure_location"]],
            "--size": ["Standard_D2s_v5"], "--admin-username": [v["ansible_user"]],
            "--ssh-key-values": [v["azure_vm_ssh_public_key_path"]], "--os-disk-size-gb": ["64"],
            "--storage-sku": ["Premium_LRS"], "--security-type": ["TrustedLaunch"],
            "--public-ip-address": [""], "--nsg": [""], "--authentication-type": ["ssh"]}
    for k, val in want.items():
        assert_(c.get(k) == val, "vm create {} = {!r}, expected {!r}".format(k, c.get(k), val))
    assert_(not vm["userAssignedIdentities"], "the VM got an identity at create (play 2 assigns it)")
    check_vm_facts(vm, v, facts)
    check_known_host_written(state, v, facts, ctx)


def check_runner_vm_created(state, v, facts, ctx):
    """A restore runner's VM: the server's options, plus the data disk at LUN 0 with a SKU per disk, encryption at
    host when asked, and no identity."""
    vm = the_vm(state, v)
    c = vm["create"]
    size = str(v["azure_vm_data_disk_size_gb"])
    want = {"--subnet": [v["azure_vm_subnet_id"]], "--image": [v["azure_vm_image"]], "--location": [v["azure_location"]],
            "--admin-username": [v["ansible_user"]], "--public-ip-address": [""], "--nsg": [""],
            "--authentication-type": ["ssh"], "--security-type": ["TrustedLaunch"],
            "--storage-sku": ["os=Premium_LRS", "0=" + v.get("azure_vm_data_disk_sku", "Premium_LRS")],
            "--data-disk-sizes-gb": [size]}
    if v.get("azure_vm_encryption_at_host"):
        want["--encryption-at-host"] = ["true"]
    for k, val in want.items():
        assert_(c.get(k) == val, "vm create {} = {!r}, expected {!r}".format(k, c.get(k), val))
    if not v.get("azure_vm_encryption_at_host"):
        assert_("--encryption-at-host" not in c, "vm create got --encryption-at-host without azure_vm_encryption_at_host")
    assert_(vm["dataDisks"] == [{"lun": 0, "diskSizeGb": int(size)}], "data disks {}".format(vm["dataDisks"]))
    assert_(not vm["userAssignedIdentities"], "the runner VM got an identity")
    check_vm_facts(vm, v, facts)
    check_known_host_written(state, v, facts, ctx)


def check_vm_adopted(state, v, facts, ctx):
    vm = the_vm(state, v)
    before = dict(ctx["initial_state"]["vms"]["{}/{}".format(v["azure_vm_resource_group"], v["azure_vm_name"])])
    after = dict(vm)
    after.pop("runCommandExtension", None)
    after.pop("runCommandCalls", None)
    assert_(before == after, "the adopted VM was changed: {} -> {}".format(before, after))
    check_vm_facts(vm, v, facts)


def check_known_host_written(state, v, facts, ctx):
    vm = the_vm(state, v)
    lines = known_host(v["olympos_known_hosts_file"], vm["privateIp"])
    assert_(len(lines) == 1 and lines[0].split(None, 1)[1] == vm["hostKey"],
            "{} does not hold the VM's host key for {}: {}".format(v["olympos_known_hosts_file"], vm["privateIp"], lines))


REPORT_DATA_ACTIONS = sorted("Microsoft.Storage/storageAccounts/blobServices/containers/blobs/" + a
                             for a in ("read", "write", "add/action", "tags/read", "tags/write"))


def check_report_storage(state, v, facts, ctx):
    """olympos_report_archive: blob, as deploy/bicep/backup-storage.bicep for reports."""
    sub, rg = v["azure_subscription_id"], v["azure_resource_group"]
    name, container = v["azure_report_storage_account"], v.get("azure_report_container", "olympos-reports")
    a = state["storage_accounts"].get(name)
    assert_(a is not None and a.get("resourceGroup") == rg, "report storage account missing")
    p = a["props"]
    for k, want in (("kind", "StorageV2"), ("publicNetworkAccess", "Disabled"), ("allowSharedKeyAccess", False),
                    ("allowBlobPublicAccess", False), ("minimumTlsVersion", "TLS1_2"), ("enableHttpsTrafficOnly", True)):
        assert_(p.get(k) == want, "account {} is {!r}, expected {!r}".format(k, p.get(k), want))
    b = a["blob_service"]
    assert_(b.get("isVersioningEnabled") and b.get("deleteRetention", 0) >= 30 and b.get("containerDeleteRetention", 0) >= 30,
            "versioning or soft delete off: {}".format(b))
    assert_(container in a["container_props"], "container {} missing".format(container))
    rules = {r["name"]: r for r in a["policy"]["rules"]}
    rep = rules.get("olympos-report")
    assert_(rep is not None, "lifecycle rule olympos-report missing")
    assert_(rep["definition"]["filters"]["blobIndexMatch"] == [{"name": "olympos-tier", "op": "==", "value": "report"}],
            "olympos-report filters on {}".format(rep["definition"]["filters"]))
    days = int(v.get("olympos_report_archive_days", 2557))
    assert_(rep["definition"]["actions"]["baseBlob"]["delete"]["daysAfterCreationGreaterThan"] == days,
            "olympos-report keeps {} days, expected {}".format(rep["definition"]["actions"], days))
    prev = rules.get("olympos-previous-versions")
    assert_(prev is not None and prev["definition"]["filters"]["prefixMatch"] == [container + "/"],
            "lifecycle rule olympos-previous-versions missing or for another container")
    for keep in ctx.get("kept_rules", []):
        assert_(keep in rules, "the account's own lifecycle rule {} was dropped".format(keep))
    roles = [r for r in state["custom_roles"] if r["roleName"] == "Olympos Report Writer ({})".format(name)]
    assert_(len(roles) == 1, "{} report writer roles".format(len(roles)))
    perm = roles[0]["permissions"]
    assert_(sorted(perm["dataActions"]) == REPORT_DATA_ACTIONS, "role data actions {}".format(perm["dataActions"]))
    assert_(perm["notDataActions"] == ["Microsoft.Storage/storageAccounts/blobServices/containers/blobs/delete"],
            "role notDataActions {}".format(perm["notDataActions"]))
    assert_(roles[0]["assignableScopes"] == ["/subscriptions/{}/resourceGroups/{}".format(sub, rg)],
            "role assignable at {}".format(roles[0]["assignableScopes"]))
    cid = "/subscriptions/{}/resourceGroups/{}/providers/Microsoft.Storage/storageAccounts/{}/blobServices/default/" \
          "containers/{}".format(sub, rg, name, container)
    assert_(has_ra(state, server_principal(state, v), roles[0]["name"], cid),
            "the server identity has no report writer role on the container")
    pe = state["private_endpoints"].get("{}/{}-blob-pe".format(rg, name))
    assert_(pe is not None, "private endpoint missing")
    assert_(pe["subnet"]["id"].lower() == v["azure_report_subnet_id"].lower(), "endpoint in subnet {}".format(pe["subnet"]))
    zid = v.get("azure_report_dns_zone_id") or \
        "/subscriptions/{}/resourceGroups/{}/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net" \
        .format(sub, rg)
    zone = {k.lower(): z for k, z in state["private_dns_zones"].items()}.get(zid.lower())
    assert_(zone is not None, "private DNS zone {} missing".format(zid))
    assert_(zone.get("records", {}).get(name) == pe["ip"], "no A record for {} in {}".format(name, zid))
    vnet = v["azure_report_subnet_id"].rsplit("/subnets/", 1)[0].lower()
    assert_(vnet in [x.lower() for x in zone["links"]], "the VNet is not linked to {}".format(zid))
    assert_([lk["level"] for lk in a["locks"]].count("CanNotDelete") >= 1, "no CanNotDelete lock on the account")


CHECKS = {
    "report_storage": check_report_storage,
    "vm_created": check_vm_created,
    "runner_vm_created": check_runner_vm_created,
    "vm_adopted": check_vm_adopted,
    "known_host_written": check_known_host_written,
    "dump_matches_choice": check_dump_matches_choice,
    "world_unchanged": check_world_unchanged,
    "client_secret_reused": check_client_secret_reused,
    "fresh_world": check_fresh_world,
    "no_graph_role": check_no_graph_role,
    "no_admin_consent": check_no_admin_consent,
    "azure_vm_identity": check_azure_vm_identity,
    "non_azure_sp": check_non_azure_sp,
    "nothing_created": check_nothing_created,
    "secrets_untouched": check_secrets_untouched,
    "manifest_key": check_manifest_key,
    "report_signing_key": check_report_signing_key,
    "adopted_app": check_adopted_app,
}


# ---------------------------------------------------------------- invariants (every run)

def secret_values(state, ctx):
    vals = set()
    for v in state.get("vaults", {}).values():
        for s in v.get("secrets", {}).values():
            vals.add(s["value"])
    for a in state.get("apps", []):
        for c in a.get("passwordCredentials", []):
            if c.get("secretText"):
                vals.add(c["secretText"])
    vals |= set(ctx.get("extra_secrets", []))
    return {x for x in vals if x and len(x) >= 8}


def check_invariants(state, log, output, ctx):
    secrets = secret_values(state, ctx)
    for argv in log:
        joined = "\x00".join(argv)
        for s in secrets:
            assert_(s not in joined, "a secret value appears in an az argv: {}".format(words(argv)))
        assert_("--value" not in argv, "az keyvault secret set --value puts the secret into argv")
    for s in secrets:
        assert_(s not in output, "a secret value appears in the ansible output")
    for v in state.get("vaults", {}).values():
        for name, k in v.get("keys", {}).items():
            assert_(len(k["versions"]) == 1, "key {} has {} versions".format(name, len(k["versions"])))
        for name, s in v.get("secrets", {}).items():
            assert_(len(s["versions"]) == 1, "secret {} has {} versions".format(name, len(s["versions"])))
    seen = set()
    for r in state.get("role_assignments", []):
        key = (r["principalId"], r["roleDefinitionGuid"], r["scope"].lower())
        assert_(key not in seen, "duplicate role assignment {}".format(key))
        seen.add(key)
    for a in state.get("apps", []):
        for rra in a["requiredResourceAccess"]:
            ids = [x["id"] for x in rra["resourceAccess"]]
            assert_(len(ids) == len(set(ids)), "duplicate permission on app {}".format(a["displayName"]))
        assert_(not a.get("_patched_by_create"), "az ad app create was run against an existing app")
    for argv in log:
        w = words(argv)
        if w == ("ad", "app", "credential", "reset"):
            assert_("--append" in argv, "az ad app credential reset without --append deletes existing secrets")


# ---------------------------------------------------------------- running

def make_cert(tmp):
    key = os.path.join(tmp, "k.pem")
    crt = os.path.join(tmp, "c.pem")
    subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=olympos-test",
                    "-days", "30", "-keyout", key, "-out", crt], check=True, capture_output=True)
    pem = os.path.join(tmp, "sp.pem")
    with open(pem, "w") as out:
        out.write(open(crt).read())
        out.write(open(key).read())
    os.chmod(pem, 0o600)
    der = base64.b64decode("".join(open(crt).read().split("-----")[2].split()))
    key_lines = [ln for ln in open(key).read().splitlines() if ln and not ln.startswith("-----")]
    return pem, hashlib.sha1(der).hexdigest().upper(), key_lines[1:3]


def substitute(obj, repl):
    if isinstance(obj, str):
        for k, v in repl.items():
            obj = obj.replace(k, v)
        return obj
    if isinstance(obj, list):
        return [substitute(x, repl) for x in obj]
    if isinstance(obj, dict):
        return {k: substitute(x, repl) for k, x in obj.items()}
    return obj


def run_playbook(tmp, run_no, variables, env_extra, check_mode, state_path, playbook, inventory=None):
    log_path = os.path.join(tmp, "az-{}.log".format(run_no))
    facts_path = os.path.join(tmp, "facts-{}.json".format(run_no))
    vars_path = os.path.join(tmp, "vars-{}.json".format(run_no))
    v = dict(variables, azure_only_facts_file=facts_path)
    with open(vars_path, "w") as f:
        json.dump(v, f)
    env = dict(os.environ, FAKE_AZ_STATE=state_path, FAKE_AZ_LOG=log_path, ANSIBLE_NOCOLOR="1",
               ANSIBLE_FORCE_COLOR="0", ANSIBLE_RETRY_FILES_ENABLED="0")
    env.pop("FAKE_AZ_FAIL", None)
    env.update(env_extra)
    cmd = ["ansible-playbook", playbook, "-e", "@" + vars_path] + (["-i", inventory] if inventory else [])
    if check_mode:
        cmd.append("--check")
    # No terminal: a pause (vm.yml's DNS wait) must not wait for a key press.
    p = subprocess.run(cmd, cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    output = p.stdout + p.stderr
    facts = json.load(open(facts_path)) if os.path.exists(facts_path) else {}
    return p.returncode, output, read_log(log_path), facts


def evaluate(expect, rc, output, log, facts, state, v, ctx):
    errs = []

    def check(cond, msg):
        if not cond:
            errs.append(msg)

    ok = expect.get("ok", True)
    check((rc == 0) == ok, "playbook rc {} but expected {}".format(rc, "success" if ok else "failure"))
    for s in expect.get("output", []):
        check(s in output, "output lacks {!r}".format(s))
    for s in expect.get("output_not", []):
        check(s not in output, "output contains {!r}".format(s))
    joined = [" ".join(a) for a in log]
    for s in expect.get("log", []):
        check(any(s in j for j in joined), "no az call contains {!r}".format(s))
    for s in expect.get("log_not", []):
        bad = [j for j in joined if s in j]
        check(not bad, "az call contains {!r}: {}".format(s, bad[:1]))
    for k, want in expect.get("facts", {}).items():
        check(facts.get(k) == want, "fact {} is {!r}, expected {!r}".format(k, facts.get(k), want))
    for s, n in expect.get("log_count", {}).items():
        c = sum(1 for j in joined if s in j)
        check(c == n, "{!r} called {} times, expected {}".format(s, c, n))
    if expect.get("no_writes") or "no_writes_except" in expect:
        allowed = set(expect.get("no_writes_except", []))
        writes = [" ".join(words(a)) + (" (" + a[a.index("--method") + 1] + ")" if "--method" in a else "")
                  for a in log if is_write(a) and " ".join(words(a)) not in allowed]
        check(not writes, "write calls: {}".format(writes))
    try:
        check_invariants(state, log, output, ctx)
    except CaseFailure as e:
        errs.append("invariant: {}".format(e))
    for name in expect.get("checks", []):
        try:
            CHECKS[name](state, v, facts, ctx)
        except CaseFailure as e:
            errs.append("{}: {}".format(name, e))
        except (KeyError, TypeError, IndexError) as e:
            errs.append("{}: state not as expected ({}: {})".format(name, type(e).__name__, e))
    return errs


SELF_DIR = "olympos/olympos/olympos-db/postgresql"


def make_backups(tmp, copies, locations, state, ctx):
    """Writes olympos-self copies (tests/self_copy.py, with a fake dump) into the fake storage accounts and
    directories named by locations. A copy listed in "tamper" for a location gets different bytes there, so
    its SHA-256 no longer matches its manifest."""
    ctx.setdefault("dump_sha", {})
    group = {"name": "olympos-group", "members": sorted(locations)}
    for c in copies:
        run_id, finished = c["run_id"], c["finished_at"]
        content = "PGDMP fake dump of run {}\n".format(run_id).encode()
        ctx["dump_sha"][run_id] = hashlib.sha256(content).hexdigest()
        day = finished[:10].replace("-", "/")
        for loc_name in c["where"]:
            loc = locations[loc_name]
            prefix = loc.get("prefix", "").strip("/")
            blob_path = "/".join(([prefix] if prefix else []) + [SELF_DIR, day, run_id + ".zip"])
            out = os.path.join(tmp, "copies", loc_name) if "account" in loc else os.path.join(tmp, loc["dir"], day)
            zpath, mpath, _ = self_copy.write_copy(content, run_id, finished, blob_path, out, loc_name, group,
                                                   c.get("database", "olympos"),
                                                   target=c.get("target", "olympos-self"))
            if loc_name in c.get("tamper", []):
                with open(zpath, "ab") as f:
                    f.write(b"tampered")
            if "account" in loc:
                cont = state.setdefault("storage_accounts", {}).setdefault(loc["account"], {}) \
                    .setdefault("containers", {}).setdefault(loc["container"], {})
                cont[blob_path] = {"file": zpath}
                cont[blob_path[:-4] + ".manifest.json"] = {"file": mpath}


def edit_state(state, edits):
    """Edits of the fake az state: ["delete", key, ...], ["set", key, ..., value] and
    ["drop_where", key, ..., {field: value}] (removes the items of that list whose fields all match)."""
    for op in edits:
        kind = op[0]
        keys, arg = (op[1:], None) if kind == "delete" else (op[1:-1], op[-1])
        node = state
        for k in keys[:-1]:
            node = node[k]
        if kind == "delete":
            del node[keys[-1]]
        elif kind == "set":
            node[keys[-1]] = arg
        elif kind == "drop_where":
            node[keys[-1]] = [x for x in node[keys[-1]] if any(x.get(f) != v for f, v in arg.items())]
        else:
            raise ValueError("unknown state edit {!r}".format(kind))


def run_case(case, base_vars, base_state, keep, doc):
    tmp = tempfile.mkdtemp(prefix="olympos-azure-{}-".format(case["name"]))
    ctx = {"kept_rules": case.get("kept_rules", [])}
    repl = {"@TMP@": tmp}
    if "@CERT_PEM@" in json.dumps(case):
        pem, thumb, key_chunks = make_cert(tmp)
        repl["@CERT_PEM@"] = pem
        ctx["cert_thumbprint"] = thumb
        ctx["extra_secrets"] = key_chunks  # pieces of the private key must never show up anywhere
    for rel, content in dict(doc.get("files", {}), **case.get("files", {})).items():
        with open(os.path.join(tmp, rel), "w") as f:
            f.write(substitute(content, repl))
    state = copy.deepcopy(base_state)
    state.update(copy.deepcopy(case.get("state", {})))
    make_backups(tmp, case.get("backups", doc.get("base_backups", [])), doc.get("locations", {}), state, ctx)
    variables = substitute(dict(base_vars), repl)
    variables.update(substitute(case.get("vars", {}), repl))
    state_path = os.path.join(tmp, "state.json")
    with open(state_path, "w") as f:
        json.dump(state, f, indent=2)
    ctx["initial_state"] = copy.deepcopy(state)
    runs = [{"check_mode": case.get("check_mode", False), "env": case.get("env", {}), "vars": {},
             "state_edit": case.get("state_edit", []), "expect": case["expect"]}] + case.get("then", [])
    failures = []
    # Setup runs get the case's vars too (a non-Azure world for a non-Azure case), overridden by setup_vars.
    setup_vars = substitute(case.get("setup_vars", {}), repl)
    runs = [dict(r, vars=dict(substitute(r.get("vars", {}), repl), **setup_vars)) for r in doc.get("setup", [])] + runs
    for i, run in enumerate(runs):
        v = dict(variables, **run.get("vars", {}))
        if run.get("state_edit"):
            state = json.load(open(state_path))
            edit_state(state, run["state_edit"])
            with open(state_path, "w") as f:
                json.dump(state, f, indent=2)
        playbook = run.get("playbook", doc.get("playbook", "tests/azure_only.yml"))
        rc, output, log, facts = run_playbook(tmp, i, v, substitute(run.get("env", {}), repl), run.get("check_mode", False),
                                              state_path, playbook, doc.get("inventory"))
        with open(os.path.join(tmp, "output-{}.txt".format(i)), "w") as f:
            f.write(output)
        state = json.load(open(state_path))
        if i < len(doc.get("setup", [])):
            ctx["setup_state"] = copy.deepcopy(state)
        errs = evaluate(run["expect"], rc, output, log, facts, state, v, ctx)
        label = "run {}{}".format(i + 1, " (--check)" if run.get("check_mode") else "")
        for e in errs:
            failures.append("{}: {}".format(label, e))
        if errs:
            tail = "\n".join(output.strip().splitlines()[-25:])
            failures.append("{}: last output lines:\n{}".format(label, tail))
            break
    if not failures and not keep:
        shutil.rmtree(tmp)
    return failures, tmp


def main(argv):
    keep = "--keep" in argv
    cases_file = os.path.join(HERE, "azure_cases.json")
    if "--cases" in argv:
        i = argv.index("--cases")
        cases_file = os.path.abspath(argv[i + 1])
        argv = argv[:i] + argv[i + 2:]
    names = [a for a in argv if not a.startswith("--")]
    resolved = shutil.which("az")
    if resolved is None or os.path.realpath(resolved) != os.path.realpath(FAKE_AZ):
        print("refusing to run: az resolves to {}, not {}".format(resolved, FAKE_AZ))
        return 2
    cases_doc = json.load(open(cases_file))
    cases = cases_doc["cases"]
    if names:
        unknown = set(names) - {c["name"] for c in cases}
        if unknown:
            print("unknown case(s): {}".format(", ".join(sorted(unknown))))
            return 2
        cases = [c for c in cases if c["name"] in names]
    results = []
    problems = static_no_log_check()
    print("{} static: no_log on every task that sees a secret or the SP PEM".format("FAIL" if problems else "PASS"))
    for p in problems:
        print("    " + p)
    results.append(not problems)
    for case in cases:
        failures, tmp = run_case(case, cases_doc["base_vars"], cases_doc["base_state"], keep, cases_doc)
        print("{} {}".format("FAIL" if failures else "PASS", case["name"]))
        for f in failures:
            print("    " + f.replace("\n", "\n    "))
        if failures or keep:
            print("    (files kept in {})".format(tmp))
        results.append(not failures)
    passed = sum(results)
    print("{}/{} passed".format(passed, len(results)))
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
