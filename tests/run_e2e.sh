#!/usr/bin/env bash
# End to end: the whole site.yml (all three plays) against a systemd container that stands in for the VM,
# on Ubuntu 24.04 and Rocky 9, one after the other.
#   tests/run_e2e.sh                 both distros
#   tests/run_e2e.sh rocky           only these
# Needs docker, ansible with community.docker, cosign (OLYMPOS_COSIGN_BIN, default: cosign), openssl,
# python3 and network access (GitHub releases, apt.postgresql.org / download.postgresql.org). The first
# run downloads the v0.1.0-rc.4 and v0.1.0 packages of the machine's architecture (about 200 MB each)
# into .cache/. The Azure side is the fake az (tests/fake_az); no real Azure, no real cluster.
#
# Per distro (olympos_azure_vm: false, a generated service principal PEM and UI certificate):
#   1  v0.1.0-rc.4  stops at check-config: "key vault: read the HMAC secret" (the fake vault does not
#                   resolve); package, config, TLS files, drop-in are in place, the service never started
#   2  v0.1.0-rc.4  -e olympos_skip_check_config=true: the service starts and logs "load hmac key"; on Rocky,
#                   firewalld (running in that container) has 443/tcp and 8443/tcp open
#   3  v0.1.0       upgrade: a pre-upgrade dump of the rc.4 database, the new version installed
#   4  v0.1.0-rc.4  downgrade: refused ("downgrades are not supported"), nothing changed
#   5  v0.1.0       idempotency: PLAY RECAP shows changed=0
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

  # 1. rc.4, stops at check-config
  say "[$distro 1] v0.1.0-rc.4, check-config stops the run"
  playbook 1-first -e olympos_version=v0.1.0-rc.4
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "the run succeeded but check-config must fail"
  in_log "olympos-server check-config -db failed" && in_log "key vault: read the HMAC secret" \
    && pass "failed with: key vault: read the HMAC secret" || { fail "no 'key vault: read the HMAC secret' in the output"; tail_log; }
  in_log "TASK [server : Check the configuration]" || in_log "Run olympos-server check-config" \
    && pass "the failing task is check-config (the server role got that far)" || fail "check-config was never reached"
  require
  check "package version is 0.1.0~rc.4-1 (got $(pkg_version 2>&1))" test "$(pkg_version)" = '0.1.0~rc.4-1'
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
  check "the service has not been started yet" test "$(unit_state)" = inactive
  check "the fake az created the vault and its three secrets" python3 -I - "$work/$distro-az-state.json" <<'PY'
import json, sys
kv = json.load(open(sys.argv[1]))["vaults"]["kv-olympos-test"]
assert "olympos-kek" in kv["keys"] and {"olympos-hmac", "olympos-oidc-client-secret"} <= set(kv["secrets"]), kv
PY
  check "the azure role ran only against the fake az (log has calls)" test -s "$work/$distro-az.log"
  require

  # 2. the service starts
  say "[$distro 2] v0.1.0-rc.4 again, check-config skipped: the service starts"
  playbook 2-skip -e olympos_version=v0.1.0-rc.4 -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  require
  check "package version still 0.1.0~rc.4-1" test "$(pkg_version)" = '0.1.0~rc.4-1'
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
  say "[$distro 3] v0.1.0, upgrade with a pre-upgrade dump"
  playbook 3-upgrade -e olympos_version=v0.1.0 -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  require
  check "package version is 0.1.0-1 (got $(pkg_version 2>&1))" test "$(pkg_version)" = '0.1.0-1'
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
  dumps_before="$(vm sh -c 'ls /var/lib/olympos/pre-upgrade | wc -l')"

  # 4. downgrade refused
  say "[$distro 4] v0.1.0-rc.4, a downgrade is refused"
  playbook 4-downgrade -e olympos_version=v0.1.0-rc.4 -e olympos_skip_check_config=true
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "the downgrade was not refused"
  in_log "downgrades are not supported" && pass "failed with: downgrades are not supported" \
    || { fail "no 'downgrades are not supported' in the output"; tail_log; }
  check "package version still 0.1.0-1" test "$(pkg_version)" = '0.1.0-1'
  check "no new dump was made" test "$(vm sh -c 'ls /var/lib/olympos/pre-upgrade | wc -l')" = "$dumps_before"
  require

  # 5. idempotency
  say "[$distro 5] v0.1.0 again: nothing changes"
  playbook 5-idempotent -e olympos_version=v0.1.0 -e olympos_skip_check_config=true
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  say "  $(grep -E '^[^ ].* : ok=' "$log" | sed 's/  */ /g' | tr '\n' ';')"
  check "PLAY RECAP: changed=0 (every host, localhost included; got $(changed_total))" test "$(changed_total)" = 0
  check "PLAY RECAP: failed=0 unreachable=0" test "$(failed_total)" = 0
  check "package version still 0.1.0-1" test "$(pkg_version)" = '0.1.0-1'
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
