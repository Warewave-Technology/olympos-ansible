#!/usr/bin/env bash
# End to end for recover.yml: systemd containers stand in for the lost VM and the new ones, on Ubuntu 24.04
# and Rocky 9, one distro after the other.
#   tests/run_recover_e2e.sh                 both distros
#   tests/run_recover_e2e.sh ubuntu          only these
#   OLYMPOS_E2E_VERSION=v0.5.0 tests/run_recover_e2e.sh
#                                            another release (default: v0.7.0)
# Needs what tests/run_e2e.sh needs (docker, ansible with community.docker, cosign, openssl, python3, network
# access for the release and PGDG). The Azure side is the fake az (tests/fake_az), storage accounts included;
# no real Azure. Per distro, with olympos_azure_vm: false and olympos_skip_check_config: true (the fake vault
# cannot be reached, so the server stops at "load hmac key" after its migrations):
#   1  old VM: site.yml with that release; the server migrates its database; two olympos-self copies are made from it
#      with pg_dump -Fc (tests/self_copy.py): R1 in both members of a destination group (fake storage
#      accounts A and B), R2 (newer, one more row) only in B
#   2  recover.yml against the old VM: refused (it has data that recover.yml did not restore)
#   3  new VM: recover.yml restores R2 (the newest over both members) and starts the server; with
#      olympos_pg_dump_majors: [15] the clients 15, 16 and 17 are installed and the restore still takes pg_restore 16
#   4  new VM again: nothing to do, PLAY RECAP changed=0
#   5  another new VM, olympos_database: external: package and config against the DSN secret, no PostgreSQL
#      server on the VM, the clients 15, 16 and 17
# The containers (olympos-ans-rec-*), their images and the temporary files are removed on exit, also on
# failure. OLYMPOS_E2E_KEEP=1 keeps them (and the logs) for debugging.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
cd "$root"

# --- guards ---------------------------------------------------------------------------------------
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

version="${OLYMPOS_E2E_VERSION:-v0.7.0}"

distros=("$@")
[ ${#distros[@]} -gt 0 ] || distros=(ubuntu rocky)
for d in "${distros[@]}"; do
  [ -f "$here/containers/$d/Dockerfile" ] || { echo "unknown distro: $d (ubuntu, rocky)" >&2; exit 2; }
done

# --- scratch space --------------------------------------------------------------------------------
work="$(mktemp -d)"
export DOCKER_CONFIG="$work/docker"
mkdir -p "$DOCKER_CONFIG"
[ -d "$HOME/.docker/cli-plugins" ] && ln -s "$HOME/.docker/cli-plugins" "$DOCKER_CONFIG/cli-plugins"
export AZURE_CONFIG_DIR="$work/azure"
mkdir -p "$AZURE_CONFIG_DIR"

cleanup() {
  local rc=$?
  if [ "${OLYMPOS_E2E_KEEP:-}" = 1 ]; then
    echo "kept: containers olympos-ans-rec-*, logs and files in $work" >&2
    exit $rc
  fi
  for d in "${distros[@]}"; do
    for role in old new ext; do docker rm -f "olympos-ans-rec-$role-$d" >/dev/null 2>&1 || true; done
    docker rmi -f "olympos-ans-rec-$d" >/dev/null 2>&1 || true
  done
  rm -rf "$work"
  exit $rc
}
trap cleanup EXIT

files="$work/files"
mkdir -p "$files"
export OLYMPOS_E2E_DIR="$files"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=olympos.test.invalid -days 30 \
  -keyout "$files/ui.key" -out "$files/ui.crt" >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=olympos-e2e-sp -days 30 \
  -keyout "$files/sp.key" -out "$files/sp.crt" >/dev/null 2>&1
cat "$files/sp.crt" "$files/sp.key" > "$files/sp.pem"
rm -f "$files/sp.key" "$files/sp.crt"

R1=11111111-e2e0-4000-8000-000000000001
R2=22222222-e2e0-4000-8000-000000000002
SELF_DIR=olympos/olympos/olympos-db/postgresql

# --- helpers --------------------------------------------------------------------------------------
fails=0
say() { printf '%s\n' "$*"; }
pass() { say "  PASS  $*"; }
fail() { say "  FAIL  $*"; fails=$((fails + 1)); }
check() {
  local what="$1"; shift
  if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi
}
require() { if [ "$fails" -gt 0 ]; then say "stopping: $fails check(s) failed"; exit 1; fi; }

playbook() { # playbook <container> <step-name> <playbook> <extra ansible-playbook args...>
  local target="$1" step="$2" book="$3"; shift 3
  log="$work/$distro-$step.log"
  set +e
  ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0 ANSIBLE_RETRY_FILES_ENABLED=0 \
    OLYMPOS_E2E_CONTAINER="$target" \
    FAKE_AZ_STATE="$work/$distro-az-state.json" FAKE_AZ_LOG="$work/$distro-az.log" \
    ansible-playbook -i "$here/inventory/containers.yml" "$book" \
      -e "olympos_cosign_bin=$cosign_bin" -e olympos_skip_check_config=true "$@" >"$log" 2>&1
  rc=$?
  set -e
  say "  ansible-playbook $book $* -> rc=$rc ($(grep -E 'ok=[0-9]+ ' "$log" | tail -1 | sed 's/^ *//'))"
}
in_log() { grep -qF -- "$1" "$log"; }
on() { local c="$1"; shift; docker exec "$c" "$@"; }
psql_on() { local c="$1" db="$2"; shift 2; on "$c" runuser -u postgres -- psql -d "$db" -Atc "$*"; }
changed_total() {
  awk '/^PLAY RECAP/ {r=1; next} r && /changed=/ {for (i=1; i<=NF; i++) if ($i ~ /^changed=/) {sub("changed=","",$i); s+=$i}} END {print s+0}' "$log"
}
pg_dumps_on() { # pg_dumps_on <container> <major>...: the pg_dump of each major is installed
  local c="$1" m dir=/usr/lib/postgresql/%s/bin; shift
  [ "$distro" = ubuntu ] || dir=/usr/pgsql-%s/bin
  for m in "$@"; do
    # shellcheck disable=SC2059
    on "$c" test -x "$(printf "$dir" "$m")/pg_dump" || return 1
  done
}
tail_log() { say "--- last lines of $log"; tail -n 40 "$log"; }
writes_since() { # writes_since <line>: Azure write calls in the fake az log after that line
  tail -n +"$(($1 + 1))" "$work/$distro-az.log" | python3 -I -c '
import json, sys
sys.path.insert(0, sys.argv[1])
import azure_cases
print(sum(1 for line in sys.stdin if line.strip() and azure_cases.is_write(json.loads(line))))' "$here"
}
unit_state() { on "$1" systemctl show olympos-server -p ActiveState --value; }

start_vm() { # start_vm <container>
  docker rm -f "$1" >/dev/null 2>&1 || true
  docker run -d --name "$1" --privileged --cgroupns=host \
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw --tmpfs /run --tmpfs /run/lock "$image" >/dev/null
  on "$1" systemctl is-system-running --wait >/dev/null 2>&1 || true
  # --wait alone can return while systemd is still "initializing"; ask again, for at most 60 s.
  local n=0 state
  state="$(on "$1" systemctl is-system-running 2>/dev/null || true)"
  while [ "$state" != running ] && [ "$state" != degraded ]; do
    [ $n -ge 60 ] && { echo "systemd in $1 is '$state' after 60 s" >&2; return 1; }
    sleep 1; n=$((n + 1))
    state="$(on "$1" systemctl is-system-running 2>/dev/null || true)"
  done
}

wait_for_goose() { # wait_for_goose <container>: the service migrated the database olympos
  local n=0
  while [ "$(psql_on "$1" olympos "select to_regclass('goose_db_version')" 2>/dev/null)" != goose_db_version ]; do
    [ $n -ge 60 ] && return 1
    sleep 1; n=$((n + 1))
  done
}

# make_copy <run_id> <finished_at> <member>...: dumps the old VM's database as the olympos-self job would and
# stores the copy in each member (fake storage accounts stolympos<member>, container olympos).
make_copy() {
  local run_id="$1" finished="$2"; shift 2
  local day="${finished:0:10}"; day="${day//-//}"
  # Like the server: the pg_dump of the lowest major that is at least the server's (16), not the newest.
  local pg_dump=/usr/lib/postgresql/16/bin/pg_dump
  [ "$distro" = ubuntu ] || pg_dump=/usr/pgsql-16/bin/pg_dump
  on "$old" runuser -u olympos -- "$pg_dump" -Fc -f /var/lib/olympos/e2e.dump olympos
  docker cp "$old:/var/lib/olympos/e2e.dump" "$work/$run_id.dump" >/dev/null
  on "$old" rm -f /var/lib/olympos/e2e.dump
  local tool server
  tool="$(on "$old" runuser -u olympos -- "$pg_dump" --version)"
  server="$(psql_on "$old" postgres 'show server_version')"
  for member in "$@"; do
    local prefix=""; [ "$member" = a ] && prefix="weu/"
    python3 -I "$here/self_copy.py" "$work/$run_id.dump" "$run_id" "$finished" \
      "${prefix}$SELF_DIR/$day/$run_id.zip" "$work/copies/$member" --destination "$member" \
      --group olympos-group --members a,b --server-version "$server" --tool-version "$tool" >/dev/null
    python3 -I - "$work/$distro-az-state.json" "stolympos$member" "${prefix}$SELF_DIR/$day/$run_id" \
      "$work/copies/$member/$run_id" <<'PY'
import json, sys
path, account, blob, local = sys.argv[1:]
state = json.load(open(path))
cont = state.setdefault("storage_accounts", {}).setdefault(account, {}).setdefault("containers", {}).setdefault("olympos", {})
cont[blob + ".zip"] = {"file": local + ".zip"}
cont[blob + ".manifest.json"] = {"file": local + ".manifest.json"}
json.dump(state, open(path, "w"), indent=2)
PY
  done
}

# --- one distro -----------------------------------------------------------------------------------
run_distro() {
  distro="$1"
  image="olympos-ans-rec-$distro"
  old="olympos-ans-rec-old-$distro"
  new="olympos-ans-rec-new-$distro"
  ext="olympos-ans-rec-ext-$distro"
  say ""
  say "=== $distro ==="
  python3 -I - "$here/azure_cases.json" "$work/$distro-az-state.json" <<'PY'
import json, sys
json.dump(json.load(open(sys.argv[1]))["base_state"], open(sys.argv[2], "w"))
PY
  : > "$work/$distro-az.log"
  docker build -q -t "$image" "$here/containers/$distro" >/dev/null
  cat > "$work/recover-vars.json" <<EOF
{"olympos_pg_dump_majors": [15],
 "olympos_recover_sources": [
   {"type": "azure_blob", "account": "stolymposgone", "container": "olympos"},
   {"type": "azure_blob", "account": "stolymposa", "container": "olympos", "prefix": "weu"},
   {"type": "azure_blob", "account": "stolymposb", "container": "olympos"}]}
EOF

  # 1. the lost server
  say "[$distro 1] old VM: site.yml $version, then two olympos-self copies of its database"
  start_vm "$old"
  playbook "$old" 1-old site.yml -e "olympos_version=$version"
  [ "$rc" -eq 0 ] && pass "site.yml succeeded" || { fail "site.yml failed (rc=$rc)"; tail_log; }
  require
  check "the server migrated the database olympos" wait_for_goose "$old"
  require
  psql_on "$old" olympos "create table e2e_marker (note text primary key); alter table e2e_marker owner to olympos; insert into e2e_marker values ('r1')" >/dev/null
  make_copy "$R1" 2026-11-22T03:00:05.25Z a b
  psql_on "$old" olympos "insert into e2e_marker values ('r2')" >/dev/null
  make_copy "$R2" 2026-11-23T03:00:04Z b
  check "copies of R1 in a and b, R2 in b" test -f "$work/copies/a/$R1.zip" -a -f "$work/copies/b/$R2.zip" -a ! -f "$work/copies/a/$R2.zip"

  # 2. refused on a VM with data
  say "[$distro 2] recover.yml against the old VM is refused"
  playbook "$old" 2-refused recover.yml -e "olympos_version=$version" -e "@$work/recover-vars.json"
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "recover.yml ran over existing data"
  in_log "already has an Olympos database with data" && pass "failed with: already has an Olympos database with data" \
    || { fail "no 'already has an Olympos database with data' in the output"; tail_log; }
  check "no storage call was made (the check comes first)" test -z "$(grep 'storage' "$work/$distro-az.log" || true)"
  check "the old VM has no restore marker" on "$old" test ! -e /var/lib/olympos/recovered-from.json
  require

  # 3. the new VM
  say "[$distro 3] new VM: recover.yml restores R2"
  az_mark="$(wc -l < "$work/$distro-az.log")"
  start_vm "$new"
  playbook "$new" 3-recover recover.yml -e "olympos_version=$version" -e "@$work/recover-vars.json"
  [ "$rc" -eq 0 ] && pass "recover.yml succeeded" || { fail "recover.yml failed (rc=$rc)"; tail_log; }
  require
  in_log "Restoring run $R2" && pass "chose R2, the newest copy over both members" || fail "did not choose R2"
  in_log "Could not read azure_blob stolymposgone/olympos" && pass "the unreachable member was reported and skipped" \
    || fail "no report of the unreachable member"
  check "the restored rows are r1 and r2" test "$(psql_on "$new" olympos 'select string_agg(note, $$,$$ order by note) from e2e_marker')" = r1,r2
  # olympos_pg_dump_majors: [15] adds client 15; the restore still takes pg_restore 16 (15 cannot read the dump,
  # 17 sends SET transaction_timeout), so its success shows the choice held.
  check "the PostgreSQL clients 15, 16 and 17 are installed" pg_dumps_on "$new" 15 16 17
  check "the database olympos is owned by olympos" test "$(psql_on "$new" postgres "select pg_get_userbyid(datdba) from pg_database where datname = 'olympos'")" = olympos
  check "the table e2e_marker is owned by olympos" test "$(psql_on "$new" olympos "select tableowner from pg_tables where tablename = 'e2e_marker'")" = olympos
  check "goose_db_version came with the dump" test "$(psql_on "$new" olympos "select to_regclass('goose_db_version')")" = goose_db_version
  check "no olympos_restored database is left" test -z "$(psql_on "$new" postgres "select 1 from pg_database where datname = 'olympos_restored'")"
  check "the marker names R2" on "$new" grep -q "\"run_id\": \"$R2\"" /var/lib/olympos/recovered-from.json
  check "the dump was removed from the VM" test -z "$(on "$new" sh -c 'ls -A /var/lib/olympos/restore')"
  check "the recover cache on the control node was removed" test ! -e "$root/.cache/recover"
  check "config.yaml keeps the local DSN" on "$new" grep -q 'dsn: postgres:///olympos?host=/var/run/postgresql' /etc/olympos/config.yaml
  check "config.yaml sets auth.mode entra" on "$new" grep -q 'mode: entra' /etc/olympos/config.yaml
  local n=0 journal=""
  while :; do
    journal="$(on "$new" journalctl -u olympos-server --no-pager 2>/dev/null || true)"
    [[ "$journal" == *'load hmac key'* ]] && break
    [ $n -ge 30 ] && break
    sleep 1; n=$((n + 1))
  done
  [[ "$journal" == *'load hmac key'* ]] && pass "the server started on the restored database (log: load hmac key)" \
    || fail "the service log has no 'load hmac key'"
  check "recover.yml made no write call to Azure (the VM is outside Azure: nothing to assign)" \
    test "$(writes_since "$az_mark")" = 0
  require

  # 4. idempotent
  say "[$distro 4] new VM again: nothing to do"
  marker="$(on "$new" sha256sum /var/lib/olympos/recovered-from.json)"
  playbook "$new" 4-again recover.yml -e "olympos_version=$version" -e "@$work/recover-vars.json"
  [ "$rc" -eq 0 ] && pass "recover.yml succeeded" || { fail "recover.yml failed (rc=$rc)"; tail_log; }
  check "PLAY RECAP: changed=0 (got $(changed_total))" test "$(changed_total)" = 0
  check "nothing was restored again (marker unchanged, no storage call)" \
    test "$(on "$new" sha256sum /var/lib/olympos/recovered-from.json)" = "$marker"
  check "the rows are still r1 and r2" test "$(psql_on "$new" olympos 'select string_agg(note, $$,$$ order by note) from e2e_marker')" = r1,r2
  require

  # 5. external database
  say "[$distro 5] another new VM, olympos_database: external"
  python3 -I - "$work/$distro-az-state.json" <<'PY'
import json, sys
state = json.load(open(sys.argv[1]))
state["vaults"]["kv-olympos-test"]["secrets"]["olympos-db-dsn"] = {
    "value": "postgres://olympos:e2e-not-a-password@db.test.invalid:5432/olympos?sslmode=require", "versions": ["v1"]}
json.dump(state, open(sys.argv[1], "w"), indent=2)
PY
  start_vm "$ext"
  playbook "$ext" 5-external recover.yml -e "olympos_version=$version" -e olympos_database=external \
    -e olympos_database_dsn_ref=kv://kv-olympos-test/olympos-db-dsn -e '{"olympos_pg_dump_majors": [15]}'
  [ "$rc" -eq 0 ] && pass "recover.yml succeeded" || { fail "recover.yml failed (rc=$rc)"; tail_log; }
  require
  check "the DSN never shows in the output" test -z "$(grep -F 'e2e-not-a-password' "$log" || true)"
  check "config.yaml has dsnRef" on "$ext" grep -q 'dsnRef: kv://kv-olympos-test/olympos-db-dsn' /etc/olympos/config.yaml
  check "config.yaml has no local dsn" on "$ext" sh -c '! grep -q "dsn: postgres" /etc/olympos/config.yaml'
  if [ "$distro" = ubuntu ]; then
    check "no PostgreSQL server is installed" on "$ext" sh -c '! dpkg-query -W -f "\${db:Status-Status}\n" postgresql-16 2>/dev/null | grep -qx installed'
    check "the PostgreSQL clients 15, 16 and 17 are installed" pg_dumps_on "$ext" 15 16 17
  else
    check "no PostgreSQL server is installed" on "$ext" sh -c '! rpm -q postgresql16-server'
    check "the PostgreSQL clients 15, 16 and 17 are installed" pg_dumps_on "$ext" 15 16 17
  fi
  check "no restore marker" on "$ext" test ! -e /var/lib/olympos/recovered-from.json
  st="$(unit_state "$ext")"
  case "$st" in active | activating) pass "unit is $st (active or restarting)";; *) fail "unit is '$st'";; esac
  # The fake vault does not resolve: the server gets as far as resolving the DSN through dsnRef.
  local m=0
  until on "$ext" journalctl -u olympos-server --no-pager | grep -q 'resolve database dsn: get secret kv-olympos-test/olympos-db-dsn'; do
    [ $m -ge 30 ] && break
    sleep 1; m=$((m + 1))
  done
  check "the server resolves its DSN through dsnRef (log: resolve database dsn)" \
    sh -c "docker exec $ext journalctl -u olympos-server --no-pager | grep -q 'resolve database dsn: get secret kv-olympos-test/olympos-db-dsn'"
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
