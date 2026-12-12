#!/usr/bin/env bash
# End to end: the whole site.yml (all three plays) against a systemd container that stands in for the VM,
# on Ubuntu 24.04 and Rocky 9, one after the other.
#   tests/run_e2e.sh                 both distros
#   tests/run_e2e.sh rocky           only these
#   OLYMPOS_E2E_OLD=v0.4.1 OLYMPOS_E2E_NEW=v0.5.0 tests/run_e2e.sh
#                                    other releases (default: v0.6.3 and v0.7.0); NEW must be newer
# Needs docker, ansible with community.docker, cosign (OLYMPOS_COSIGN_BIN, default: cosign), openssl,
# python3 and network access (GitHub releases, apt.postgresql.org / download.postgresql.org). The first
# run downloads the OLD and NEW packages of the machine's architecture (about 200 MB each)
# into .cache/. The Azure side is the fake az (tests/fake_az); no real Azure, no real cluster.
#
# Per distro (olympos_azure_vm: false, a generated service principal PEM and UI certificate):
#   1  OLD  stops at check-config: "key vault: read the HMAC secret" (the fake vault does not resolve);
#           package, config (auth.mode: entra), TLS files, drop-in, the local report archive are in place,
#           the service never started
#   2  OLD  -e olympos_skip_check_config=true: the service starts and logs "load hmac key"; on Rocky,
#           firewalld (running in that container) has 443/tcp and 8443/tcp open
#   3  NEW  upgrade: a pre-upgrade dump of the OLD database, the new version installed; from v0.5 on,
#           check-config by hand has no auth.mode warning and the server logs sign-in mode entra; from v0.6 on,
#           the olympos user runs the packaged Typst and check-config has no reports.typstBin warning
#   4  OLD  downgrade: refused ("downgrades are not supported"), nothing changed
#   5  NEW  idempotency: PLAY RECAP shows changed=0; then a test CA in the database's pki_ca is read the way the
#           runner play reads it (tests/runner_ca_only.yml) and comes back as base64 of its PEM
#   6  NEW  olympos_report_archive_cleanup=true: the timer is installed, and its service deletes the reports older
#           than 2557 days below /var/lib/olympos/nfs/reports and nothing else; olympos_ingest=true with an own
#           certificate: config.yaml has listen.ingest and ingest (url on the gateway host, spillDir, the
#           certificate), check-config accepts them, and on Rocky firewalld opens 9444/tcp
#   7  NEW  without both again: the timer, its service and the script are removed, the archive stays; config.yaml
#           has no ingest and the ingest certificate is gone
# The containers (olympos-ans-e2e-*), their images and the temporary files are removed on exit, also on
# failure. OLYMPOS_E2E_KEEP=1 keeps them (and the logs) for debugging.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
cd "$root"

# --- guards ---------------------------------------------------------------------------------------
# Same guard as run_azure_cases.sh: only the fake az may ever run.
export PATH="$here/fake_az:$PATH"
resolved="$(command -v az || true)"
if [ "$resolved" != "$here/fake_az/az" ] || ! grep -q 'FAKE_AZ_MARKER' "$resolved"; then
  echo "refusing to run: az resolves to '${resolved}', which is not the fake az ($here/fake_az/az with FAKE_AZ_MARKER)" >&2
  exit 2
fi
for tool in docker ansible-playbook openssl python3; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
cosign_bin="${OLYMPOS_COSIGN_BIN:-cosign}"
"$cosign_bin" version >/dev/null 2>&1 || { echo "cannot run cosign ($cosign_bin): install it or set OLYMPOS_COSIGN_BIN" >&2; exit 2; }

old="${OLYMPOS_E2E_OLD:-v0.6.3}"
new="${OLYMPOS_E2E_NEW:-v0.7.0}"
# The package version of a release tag: v0.1.0-rc.4 -> 0.1.0~rc.4-1 (deb and rpm alike).
pkg_of() { local v="${1#v}"; printf '%s-1' "${v/-rc/~rc}"; }
# at_least <tag> <tag>: the first is the second or newer (an rc counts as its release).
at_least() { [ "$(printf '%s\n%s\n' "${1#v}" "${2#v}" | sort -V | head -1)" = "${2#v}" ]; }
at_least "$new" "$old" && [ "$new" != "$old" ] || { echo "OLYMPOS_E2E_NEW ($new) must be newer than OLYMPOS_E2E_OLD ($old)" >&2; exit 2; }
old_pkg="$(pkg_of "$old")"
new_pkg="$(pkg_of "$new")"

distros=("$@")
[ ${#distros[@]} -gt 0 ] || distros=(ubuntu rocky)
for d in "${distros[@]}"; do
  [ -f "$here/containers/$d/Dockerfile" ] || { echo "unknown distro: $d (ubuntu, rocky)" >&2; exit 2; }
done

# --- scratch space --------------------------------------------------------------------------------
work="$(mktemp -d)"
# Never touch the user's docker credentials: a private DOCKER_CONFIG that only carries the CLI plugins
# (the legacy builder hangs without buildx).
export DOCKER_CONFIG="$work/docker"
mkdir -p "$DOCKER_CONFIG"
[ -d "$HOME/.docker/cli-plugins" ] && ln -s "$HOME/.docker/cli-plugins" "$DOCKER_CONFIG/cli-plugins"
# A real az would find no login here either.
export AZURE_CONFIG_DIR="$work/azure"
mkdir -p "$AZURE_CONFIG_DIR"

cleanup() {
  local rc=$?
  if [ "${OLYMPOS_E2E_KEEP:-}" = 1 ]; then
    echo "kept: containers olympos-ans-e2e-*, logs and files in $work" >&2
    exit $rc
  fi
  for d in "${distros[@]}"; do
    docker rm -f "olympos-ans-e2e-$d" >/dev/null 2>&1 || true
    docker rmi -f "olympos-ans-e2e-$d" >/dev/null 2>&1 || true
  done
  rm -rf "$work"
  exit $rc
}
trap cleanup EXIT

# Throw-away files for the VM: the UI certificate and the service principal PEM (certificate + key).
files="$work/files"
mkdir -p "$files"
export OLYMPOS_E2E_DIR="$files"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=olympos.test.invalid -days 30 \
  -keyout "$files/ui.key" -out "$files/ui.crt" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=olympos-e2e-sp -days 30 \
  -keyout "$files/sp.key" -out "$files/sp.crt" >/dev/null 2>&1
cat "$files/sp.crt" "$files/sp.key" > "$files/sp.pem"
rm -f "$files/sp.key" "$files/sp.crt"

# --- helpers --------------------------------------------------------------------------------------
fails=0
say() { printf '%s\n' "$*"; }
pass() { say "  PASS  $*"; }
fail() { say "  FAIL  $*"; fails=$((fails + 1)); }
check() { # check <description> <command...>: passes when the command succeeds
  local what="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}
require() { # stop at once when a step cannot go on
  if [ "$fails" -gt 0 ]; then say "stopping: $fails check(s) failed"; exit 1; fi
}

# Runs one pass of site.yml; the output goes to $log and the return code to $rc.
playbook() { # playbook <step-name> <extra ansible-playbook args...>
  local step="$1"; shift
  log="$work/$distro-$step.log"
  set +e
  ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0 ANSIBLE_RETRY_FILES_ENABLED=0 \
    OLYMPOS_E2E_CONTAINER="$container" \
    FAKE_AZ_STATE="$work/$distro-az-state.json" FAKE_AZ_LOG="$work/$distro-az.log" \
    ansible-playbook -i "$here/inventory/containers.yml" site.yml \
      -e "olympos_cosign_bin=$cosign_bin" "$@" >"$log" 2>&1
  rc=$?
  set -e
  say "  ansible-playbook $* -> rc=$rc ($(grep -c . "$log") lines, $(grep -E 'ok=[0-9]+ ' "$log" | tail -1 | sed 's/^ *//'))"
}
in_log() { grep -qF -- "$1" "$log"; }
vm() { docker exec "$container" "$@"; }

pkg_version() {
  if [ "$distro" = ubuntu ]; then
    vm dpkg-query -W -f='${Version}' olympos-server
  else
    vm rpm -q --qf '%{VERSION}-%{RELEASE}' olympos-server
  fi
}
file_is() { # file_is <path> <mode> <owner:group>
  [ "$(vm stat -c '%a %U:%G' "$1")" = "$2 $3" ]
}
unit_state() { vm systemctl show olympos-server -p ActiveState --value; }
changed_total() { # sum of changed= over every host of the PLAY RECAP of $log
  awk '/^PLAY RECAP/ {r=1; next} r && /changed=/ {for (i=1; i<=NF; i++) if ($i ~ /^changed=/) {sub("changed=","",$i); s+=$i}} END {print s+0}' "$log"
}
failed_total() {
  awk '/^PLAY RECAP/ {r=1; next} r && /failed=/ {for (i=1; i<=NF; i++) if ($i ~ /^(failed|unreachable)=/) {sub(/^[a-z]+=/,"",$i); s+=$i}} END {print s+0}' "$log"
}
tail_log() { say "--- last lines of $log"; tail -n 40 "$log"; }

# --- one distro -----------------------------------------------------------------------------------
run_distro() {
  distro="$1"
  container="olympos-ans-e2e-$distro"
  local image="$container"
  say ""
  say "=== $distro ==="

  # A fresh fake Azure per distro; it is kept between this distro's runs, so later runs see the
  # resources as existing.
  python3 -I - "$here/azure_cases.json" "$work/$distro-az-state.json" <<'PY'
import json, sys
json.dump(json.load(open(sys.argv[1]))["base_state"], open(sys.argv[2], "w"))
PY
  : > "$work/$distro-az.log"

  docker build -q -t "$image" "$here/containers/$distro" >/dev/null
  docker rm -f "$container" >/dev/null 2>&1 || true
  docker run -d --name "$container" --privileged --cgroupns=host \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock "$image" >/dev/null
  # "degraded" is fine for a container; wait only until systemd finished starting up. --wait alone can return
  # while systemd is still "initializing" (an exec right after docker run), so ask again, for at most 60 s.
  vm systemctl is-system-running --wait >/dev/null 2>&1 || true
  n=0
  state="$(vm systemctl is-system-running 2>/dev/null || true)"
  while [ "$state" != running ] && [ "$state" != degraded ] && [ $n -lt 60 ]; do
    sleep 1; n=$((n + 1))
    state="$(vm systemctl is-system-running 2>/dev/null || true)"
  done
  [ "$state" = running ] || [ "$state" = degraded ] || { fail "systemd state is '$state' after 60 s"; require; }

  # 1. OLD, stops at check-config
  say "[$distro 1] $old, check-config stops the run"
  playbook 1-first -e "olympos_version=$old"
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "the run succeeded but check-config must fail"
  in_log "olympos-server check-config -db failed" && in_log "key vault: read the HMAC secret" \
    && pass "failed with: key vault: read the HMAC secret" || { fail "no 'key vault: read the HMAC secret' in the output"; tail_log; }
  in_log "TASK [server : Check the configuration]" || in_log "Run olympos-server check-config" \
    && pass "the failing task is check-config (the server role got that far)" || fail "check-config was never reached"
  require
  check "package version is $old_pkg (got $(pkg_version 2>&1))" test "$(pkg_version)" = "$old_pkg"
  check "config.yaml is 640 root:olympos" file_is /etc/olympos/config.yaml 640 root:olympos
  check "environment is 640 root:olympos" file_is /etc/olympos/environment 640 root:olympos
  check "sp.pem is 640 root:olympos" file_is /etc/olympos/sp.pem 640 root:olympos
  check "tls/ui.crt is 640 root:olympos" file_is /etc/olympos/tls/ui.crt 640 root:olympos
  check "tls/ui.key is 640 root:olympos" file_is /etc/olympos/tls/ui.key 640 root:olympos
  check "ui.crt on the VM is the certificate of the test" \
    test "$(vm sha256sum /etc/olympos/tls/ui.crt | cut -d' ' -f1)" = "$(openssl dgst -sha256 -r "$files/ui.crt" | cut -d' ' -f1)"
  check "sp.pem on the VM is the PEM of the test" \
    test "$(vm sha256sum /etc/olympos/sp.pem | cut -d' ' -f1)" = "$(openssl dgst -sha256 -r "$files/sp.pem" | cut -d' ' -f1)"
  check "drop-in bind.conf is present" vm test -f /etc/systemd/system/olympos-server.service.d/bind.conf
  check "drop-in grants CAP_NET_BIND_SERVICE" vm grep -q CAP_NET_BIND_SERVICE /etc/systemd/system/olympos-server.service.d/bind.conf
  check "environment names the service principal files" vm grep -q '^AZURE_CLIENT_CERTIFICATE_PATH=/etc/olympos/sp.pem$' /etc/olympos/environment
  check "config.yaml points at the fake vault" vm grep -q 'kv-olympos-test' /etc/olympos/config.yaml
  check "config.yaml sets auth.mode entra" vm grep -q 'mode: entra' /etc/olympos/config.yaml
  check "config.yaml names the report signing key" vm grep -q 'reportSigningKeyName: olympos-report-signing' /etc/olympos/config.yaml
  check "config.yaml sets reports.typstBin" vm grep -q 'typstBin: /usr/lib/olympos/bin/typst' /etc/olympos/config.yaml
  check "the report archive /var/lib/olympos/nfs/reports is 750 olympos:olympos" file_is /var/lib/olympos/nfs/reports 750 olympos:olympos
  check "no report cleanup timer (olympos_report_archive_cleanup is off)" vm test ! -e /etc/systemd/system/olympos-report-cleanup.timer
  check "the service has not been started yet" test "$(unit_state)" = inactive
  check "the fake az created the vault, its three keys and two secrets" python3 -I - "$work/$distro-az-state.json" <<'PY'
import json, sys
kv = json.load(open(sys.argv[1]))["vaults"]["kv-olympos-test"]
assert {"olympos-kek", "olympos-manifest", "olympos-report-signing"} <= set(kv["keys"]), kv
assert {"olympos-hmac", "olympos-oidc-client-secret"} <= set(kv["secrets"]), kv
PY
  check "the azure role ran only against the fake az (log has calls)" test -s "$work/$distro-az.log"
  require

  # 2. the service starts
  say "[$distro 2] $old again, check-config skipped: the service starts"
  playbook 2-skip -e "olympos_version=$old" -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  require
  check "package version still $old_pkg" test "$(pkg_version)" = "$old_pkg"
  local n=0
  local journal=""
  while :; do
    journal="$(vm journalctl -u olympos-server --no-pager 2>/dev/null || true)"
    [[ "$journal" == *'load hmac key'* ]] && break
    [ $n -ge 30 ] && break
    sleep 1; n=$((n + 1))
  done
  [[ "$journal" == *'load hmac key'* ]] && pass "the service log has 'load hmac key'" || fail "the service log has no 'load hmac key'"
  st="$(unit_state)"
  case "$st" in active | activating) pass "unit is $st (active or restarting)";; *) fail "unit is '$st'";; esac
  say "  unit: $(vm systemctl show olympos-server -p ActiveState -p SubState --value | tr '\n' ' ')"
  say "  log:  $(vm journalctl -u olympos-server --no-pager -n 40 | grep 'load hmac key' | tail -1 | cut -c1-200)"
  # firewalld runs in the Rocky container only (tests/containers/rocky/Dockerfile).
  if [ "$distro" = rocky ]; then
    ports="$(vm firewall-cmd --list-ports 2>&1 || true)"
    say "  firewalld ($(vm systemctl is-active firewalld 2>&1 || true)): ports '$ports'"
    check "firewalld opens 443/tcp" grep -qw '443/tcp' <<<"$ports"
    check "firewalld opens 8443/tcp" grep -qw '8443/tcp' <<<"$ports"
    check "the ports are permanent" grep -qw '8443/tcp' <<<"$(vm firewall-cmd --permanent --list-ports 2>&1 || true)"
  else
    check "no firewalld on Ubuntu (the firewall task is skipped)" test "$(vm systemctl is-active firewalld 2>&1 || true)" != active
  fi
  # The upgrade test needs a migrated database: the service must have run its migrations while it
  # started (before it failed at "load hmac key"). A psql failure is a test failure.
  goose="$(vm runuser -u postgres -- psql -d olympos -Atc "select to_regclass('goose_db_version')" 2>&1)" \
    || { say "  psql: $goose"; goose="(psql failed)"; }
  say "  goose_db_version in the olympos database: '$goose'"
  check "the olympos database has goose_db_version (migrations ran before the upgrade)" test "$goose" = goose_db_version
  require
  # Whatever the service did before it failed, put one table of our own into the database, so the
  # pre-upgrade dump below has something to hold even when no migration ran.
  vm runuser -u postgres -- psql -d olympos -qc "create table if not exists e2e_marker as select 1 as id" >/dev/null
  vm runuser -u postgres -- psql -d olympos -qc "alter table e2e_marker owner to olympos" >/dev/null
  old_version="$(pkg_version)"

  # 3. upgrade
  say "[$distro 3] $new, upgrade with a pre-upgrade dump"
  playbook 3-upgrade -e "olympos_version=$new" -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  require
  check "package version is $new_pkg (got $(pkg_version 2>&1))" test "$(pkg_version)" = "$new_pkg"
  dump="$(vm sh -c "ls /var/lib/olympos/pre-upgrade/${old_version}-*.dump" 2>/dev/null | head -1 || true)"
  say "  dump: ${dump:-none}"
  check "a dump /var/lib/olympos/pre-upgrade/${old_version}-*.dump exists" test -n "$dump"
  require
  check "the dump is 600 olympos:olympos" file_is "$dump" 600 olympos:olympos
  listing="$(vm runuser -u olympos -- pg_restore -l "$dump" 2>&1 || true)"
  check "pg_restore -l reads the dump and lists the table e2e_marker" grep -q 'TABLE .* e2e_marker' <<<"$listing"
  check "pg_restore -l lists goose_db_version" grep -q 'goose_db_version' <<<"$listing"
  say "  pg_restore -l: $(grep -c . <<<"$listing") lines"
  check "no pre-upgrade dump is left half-written" test -z "$(vm sh -c 'ls /var/lib/olympos/pre-upgrade | grep -v "\.dump$"' || true)"
  st="$(unit_state)"
  case "$st" in active | activating) pass "unit is $st after the upgrade";; *) fail "unit is '$st' after the upgrade";; esac
  # Since v0.5 the default sign-in mode is local: an Entra install without auth.mode: entra gets a warning from
  # check-config and from the server. check-config fails later at the fake vault; that error shows it got past
  # the warning.
  if at_least "$new" v0.5.0; then
    cc="$(vm sh -c 'cd /var/lib/olympos && set -a && . /etc/olympos/environment && runuser -u olympos -- olympos-server check-config -db' 2>&1 || true)"
    check "check-config by hand reached the key vault (got: $(head -c 200 <<<"$cc" | tr '\n' ' '))" grep -qF 'key vault: read the HMAC secret' <<<"$cc"
    check "check-config by hand has no auth.mode warning" bash -c '! grep -qF "auth.mode is local" <<<"$1"' _ "$cc"
    n=0
    while :; do
      journal="$(vm journalctl -u olympos-server --no-pager 2>/dev/null || true)"
      grep 'sign-in mode' <<<"$journal" | grep -q entra && break
      [ $n -ge 30 ] && break
      sleep 1; n=$((n + 1))
    done
    say "  log:  $(grep 'sign-in mode' <<<"$journal" | tail -1 | cut -c1-200)"
    check "the server logs sign-in mode entra" bash -c 'grep "sign-in mode" <<<"$1" | grep -q entra' _ "$journal"
    check "the server log has no auth.mode warning" bash -c '! grep -qF "auth.mode is local" <<<"$1"' _ "$journal"
  fi
  # Since v0.6 the package ships Typst for the report PDFs; without reports.typstBin pointing at it check-config
  # warns and no report can be archived.
  if at_least "$new" v0.6.0; then
    typst="$(vm runuser -u olympos -- /usr/lib/olympos/bin/typst --version 2>&1 || true)"
    say "  typst: $(head -1 <<<"$typst")"
    check "the olympos user runs /usr/lib/olympos/bin/typst" grep -q '^typst ' <<<"$typst"
    check "check-config by hand has no reports.typstBin warning" bash -c '! grep -qF "reports.typstBin" <<<"$1"' _ "$cc"
  fi
  dumps_before="$(vm sh -c 'ls /var/lib/olympos/pre-upgrade | wc -l')"

  # 4. downgrade refused
  say "[$distro 4] $old, a downgrade is refused"
  playbook 4-downgrade -e "olympos_version=$old" -e olympos_skip_check_config=true
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "the downgrade was not refused"
  in_log "downgrades are not supported" && pass "failed with: downgrades are not supported" \
    || { fail "no 'downgrades are not supported' in the output"; tail_log; }
  check "package version still $new_pkg" test "$(pkg_version)" = "$new_pkg"
  check "no new dump was made" test "$(vm sh -c 'ls /var/lib/olympos/pre-upgrade | wc -l')" = "$dumps_before"
  require

  # 5. idempotency
  say "[$distro 5] $new again: nothing changes"
  playbook 5-idempotent -e "olympos_version=$new" -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  say "  $(grep -E '^[^ ].* : ok=' "$log" | sed 's/  */ /g' | tr '\n' ';')"
  check "PLAY RECAP: changed=0 (every host, localhost included; got $(changed_total))" test "$(changed_total)" = 0
  check "PLAY RECAP: failed=0 unreachable=0" test "$(failed_total)" = 0
  check "package version still $new_pkg" test "$(pkg_version)" = "$new_pkg"
  require

  # The runner play's CA, read from the server's database (the test server never gets far enough to make its own).
  openssl req -x509 -newkey rsa:2048 -nodes -subj "/CN=Olympos Internal CA e2e" -days 30 \
    -keyout "$work/ca.key" -out "$work/ca.pem" >/dev/null 2>&1
  der_hex="$(openssl x509 -in "$work/ca.pem" -outform DER | od -An -v -tx1 | tr -d ' \n')"
  vm runuser -u postgres -- psql -d olympos -qc "insert into pki_ca (id, cert_der, key_ciphertext, wrapped_dek, kek_version)
    values (1, '\\x$der_hex', '\\x00', '\\x00', 'e2e')" >/dev/null
  set +e
  ANSIBLE_NOCOLOR=1 OLYMPOS_E2E_CONTAINER="$container" ansible-playbook -i "$here/inventory/containers.yml" \
    "$here/runner_ca_only.yml" -e "runner_ca_out=$work/ca.b64" >"$work/$distro-ca.log" 2>&1
  ca_rc=$?
  set -e
  vm runuser -u postgres -- psql -d olympos -qc "delete from pki_ca where id = 1 and kek_version = 'e2e'" >/dev/null
  [ "$ca_rc" -eq 0 ] && pass "the runner play's CA step read pki_ca" || { fail "the CA step failed (rc=$ca_rc)"; tail -20 "$work/$distro-ca.log"; }
  check "its --ca value is base64 of the CA's PEM" \
    test "$(base64 -d < "$work/ca.b64" | openssl x509 -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1)" \
    = "$(openssl x509 -in "$work/ca.pem" -outform DER | openssl dgst -sha256 -r | cut -d' ' -f1)"
  require

  # 6. the opt-in cleanup of the local report archive
  say "[$distro 6] $new with olympos_report_archive_cleanup and olympos_ingest (own certificate)"
  playbook 6-cleanup-ingest -e "olympos_version=$new" -e olympos_skip_check_config=true -e olympos_report_archive_cleanup=true \
    -e olympos_ingest=true -e "olympos_ingest_tls_cert_path=$files/ui.crt" -e "olympos_ingest_tls_key_path=$files/ui.key"
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  require
  # The ingest endpoint of native ClickHouse backups: the URL defaults to the gateway's host on 9444.
  cfg="$(vm cat /etc/olympos/config.yaml)"
  check "config.yaml sets listen.ingest :9444" grep -Eq "^ +ingest: '?:9444'?$" <<<"$cfg"
  check "config.yaml sets ingest.url to the gateway host on 9444" grep -q 'url: https://olympos.test.invalid:9444' <<<"$cfg"
  check "config.yaml sets ingest.spillDir" grep -q 'spillDir: /var/lib/olympos/ingest-spill' <<<"$cfg"
  check "config.yaml names the ingest certificate" grep -q 'tlsCertFile: /etc/olympos/tls/ingest.crt' <<<"$cfg"
  check "tls/ingest.crt is 640 root:olympos" file_is /etc/olympos/tls/ingest.crt 640 root:olympos
  check "tls/ingest.key is 640 root:olympos" file_is /etc/olympos/tls/ingest.key 640 root:olympos
  check "the spill directory is 750 olympos:olympos" file_is /var/lib/olympos/ingest-spill 750 olympos:olympos
  cc="$(vm sh -c 'cd /var/lib/olympos && set -a && . /etc/olympos/environment && runuser -u olympos -- olympos-server check-config -db' 2>&1 || true)"
  check "check-config accepts the ingest settings and reaches the key vault (got: $(head -c 200 <<<"$cc" | tr '\n' ' '))" \
    grep -qF 'key vault: read the HMAC secret' <<<"$cc"
  if [ "$distro" = rocky ]; then
    check "firewalld opens 9444/tcp" grep -qw '9444/tcp' <<<"$(vm firewall-cmd --list-ports 2>&1 || true)"
  fi
  check "the cleanup timer is enabled" test "$(vm systemctl is-enabled olympos-report-cleanup.timer 2>&1)" = enabled
  check "the cleanup timer is active" test "$(vm systemctl is-active olympos-report-cleanup.timer 2>&1)" = active
  check "the cleanup runs on the archive with 2557 days" \
    vm grep -qx 'ExecStart=/usr/local/sbin/olympos-report-cleanup /var/lib/olympos/nfs/reports 2557' \
    /etc/systemd/system/olympos-report-cleanup.service
  # What an NFS destination "reports" with the sub-path "olympos" and the prefix "olympos/" holds: an old report,
  # a new one, and an old backup file (another tier), which must stay.
  vm runuser -u olympos -- sh -c '
    set -e
    d=/var/lib/olympos/nfs/reports/olympos/olympos
    old=$d/reports/def-1/2018-01-01_2018-01-31; new=$d/reports/def-1/2026-11-01_2026-11-30; bak=$d/backups/run-1
    mkdir -p "$old" "$new" "$bak"
    for f in report.json report.pdf manifest.json manifest.json.sig; do
      echo x > "$old/$f"; echo "{\"olympos-tier\":\"report\"}" > "$old/$f.tags.json"
      echo x > "$new/$f"; echo "{\"olympos-tier\":\"report\"}" > "$new/$f.tags.json"
    done
    echo x > "$bak/dump"; echo "{\"olympos-tier\":\"monthly\"}" > "$bak/dump.tags.json"
    touch -d 2018-02-01 "$old"/* "$bak"/*'
  vm systemctl start olympos-report-cleanup.service
  base=/var/lib/olympos/nfs/reports/olympos/olympos
  check "the old report is gone, its period directory too" vm test ! -e "$base/reports/def-1/2018-01-01_2018-01-31"
  check "the new report is kept (8 files)" test "$(vm sh -c "ls $base/reports/def-1/2026-11-01_2026-11-30 | wc -l")" = 8
  check "the old backup file of another tier is kept" vm test -f "$base/backups/run-1/dump"
  say "  log:  $(vm journalctl -u olympos-report-cleanup --no-pager -o cat | grep 'olympos-report-cleanup:' | tail -1)"
  check "the cleanup logged 4 deleted report files" \
    bash -c 'grep -q "deleted 4 report files" <<<"$1"' _ "$(vm journalctl -u olympos-report-cleanup --no-pager -o cat)"
  require

  # 7. the cleanup turned off again
  say "[$distro 7] $new without both: the timer is removed, the archive stays, ingest is off"
  playbook 7-cleanup-ingest-off -e "olympos_version=$new" -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  check "config.yaml has no ingest settings" bash -c '! grep -q "ingest" <<<"$1"' _ "$(vm cat /etc/olympos/config.yaml)"
  check "the ingest certificate and key are gone" vm sh -c '! ls /etc/olympos/tls/ingest.* 2>/dev/null'
  check "the cleanup timer, service and script are gone" vm sh -c '! ls /etc/systemd/system/olympos-report-cleanup.* /usr/local/sbin/olympos-report-cleanup 2>/dev/null'
  check "systemd no longer knows the timer" bash -c '! grep -q olympos-report-cleanup <<<"$1"' _ "$(vm systemctl list-timers --all --no-pager 2>&1)"
  check "the new report is still there" vm test -f "$base/reports/def-1/2026-11-01_2026-11-30/report.json"
  require
}

for d in "${distros[@]}"; do
  run_distro "$d"
done

say ""
if [ "$fails" -gt 0 ]; then
  say "FAIL: $fails check(s) failed"
  exit 1
fi
say "PASS: ${distros[*]}"
