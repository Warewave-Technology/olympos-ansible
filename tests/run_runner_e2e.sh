#!/usr/bin/env bash
# End to end for restore runners (DESIGN.md › Restore runners): site.yml's runner play against a new OrbStack
# machine per distro, enrolled in the Olympos e2e lab (the kind cluster olympos-lab of the Olympos repository's
# test/e2e, with its dev sign-in). A loop device stands in for the Azure data disk.
#   tests/run_runner_e2e.sh              Ubuntu 24.04 and Rocky 9, one after the other
#   tests/run_runner_e2e.sh rocky        only these
#   OLYMPOS_E2E_VERSION=v0.7.0           the release whose runner package is installed (default v0.7.0)
# Needs orb (OrbStack), docker (to read the lab node's address), ansible, cosign, curl, python3 and network access
# (GitHub releases, download.docker.com, Docker Hub). The lab must answer on OLYMPOS_LAB_URL
# (default http://127.0.0.1:28080) and its gateway on the node's NodePort OLYMPOS_LAB_GATEWAY_PORT (30443).
#
# Per distro, machine olympos-ans-runner-<distro> (made new, deleted at the end):
#   1  the data disk is a loop device with ext4 on it: the run stops ("has a ext4 signature"), the disk keeps
#      its ext4, and nothing is installed
#   2  the empty data disk, no token and no terminal: Docker's data root is XFS with prjquota on it, daemon.json
#      has userns-remap and no containerd image store, docker info says userns and overlay2, the verified
#      package is installed, runner.yaml is the playbook's; the run then stops for the token; not enrolled,
#      the service is not running
#   3  the runner added through the lab's API (as Add runner does), its token in a vars file: enrolled, the service
#      runs, and the lab lists it online with a working disk quota, userns and the release's version; the token
#      is nowhere in the output
#   4  olympos_runner_limits_share=0.5: runner.yaml changes, the runner restarts and connects again
#   5  the same again: PLAY RECAP changed=0
# At the end (also on failure) each runner is revoked and deleted in the lab and its machine deleted;
# OLYMPOS_E2E_KEEP=1 keeps them.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
cd "$root"

# --- guards ---------------------------------------------------------------------------------------
# site.yml's Azure plays find no host here, but only the fake az may ever run.
export PATH="$here/fake_az:$PATH"
resolved="$(command -v az || true)"
if [ "$resolved" != "$here/fake_az/az" ] || ! grep -q 'FAKE_AZ_MARKER' "$resolved"; then
  echo "refusing to run: az resolves to '${resolved}', which is not the fake az" >&2
  exit 2
fi
for tool in orb docker ansible-playbook curl python3; do
  command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }
done
cosign_bin="${OLYMPOS_COSIGN_BIN:-cosign}"
"$cosign_bin" version >/dev/null 2>&1 || { echo "cannot run cosign ($cosign_bin)" >&2; exit 2; }

version="${OLYMPOS_E2E_VERSION:-v0.7.0}"
lab="${OLYMPOS_LAB_URL:-http://127.0.0.1:28080}"
gw_port="${OLYMPOS_LAB_GATEWAY_PORT:-30443}"
gw_name=olympos-gateway.olympos.svc
node="${OLYMPOS_LAB_NODE:-$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' olympos-lab-control-plane 2>/dev/null || true)}"
[ -n "$node" ] || { echo "cannot find the lab's node address (docker inspect olympos-lab-control-plane); set OLYMPOS_LAB_NODE" >&2; exit 2; }
pkg_ver="${version#v}"; pkg_ver="${pkg_ver/-rc/~rc}-1"

distros=("$@")
[ ${#distros[@]} -gt 0 ] || distros=(ubuntu rocky)
image_of() { case "$1" in ubuntu) echo ubuntu:noble ;; rocky) echo rocky:9 ;; *) return 1 ;; esac; }
for d in "${distros[@]}"; do image_of "$d" >/dev/null || { echo "unknown distro: $d (ubuntu, rocky)" >&2; exit 2; }; done

work="$(mktemp -d)"
chmod 700 "$work"
export AZURE_CONFIG_DIR="$work/azure"
mkdir -p "$AZURE_CONFIG_DIR"

# --- the lab's API --------------------------------------------------------------------------------
jar="$work/cookies"
curl -sf -m 30 -c "$jar" -o /dev/null "$lab/auth/dev-login?oid=00000000-0000-0000-0000-00000000ad01&name=Lab%20Admin" \
  || { echo "cannot sign in to the lab at $lab (dev sign-in)" >&2; exit 2; }
csrf="$(awk '$6 == "olympos_csrf" {print $7}' "$jar")"
[ -n "$csrf" ] || { echo "the lab's dev sign-in set no olympos_csrf cookie" >&2; exit 2; }
api() { # api <method> <path> [json]: the body on stdout, fails on a status >= 300
  local out code
  out="$(curl -s -m 60 -b "$jar" -H "X-CSRF-Token: $csrf" -H 'Content-Type: application/json' -X "$1" \
    ${3:+--data "$3"} -w '\n%{http_code}' "$lab/api/v1$2")"
  code="${out##*$'\n'}"
  [ "$code" -lt 300 ] || { echo "lab API $1 $2: HTTP $code: ${out%$'\n'*}" >&2; return 1; }
  printf '%s' "${out%$'\n'*}"
}
runner_json() { api GET /restore-runners | python3 -I -c '
import json, sys
for r in json.load(sys.stdin)["items"]:
    if r["name"] == sys.argv[1]:
        print(json.dumps(r))' "$1"; }
remove_runner() { # remove_runner <name>: revoke and delete it in the lab, if it is there
  local r id status
  r="$(runner_json "$1" || true)"
  [ -n "$r" ] || return 0
  id="$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["id"])' "$r")"
  status="$(python3 -I -c 'import json,sys; print(json.loads(sys.argv[1])["status"])' "$r")"
  [ "$status" = revoked ] || api POST "/restore-runners/$id/revoke" >/dev/null
  api DELETE "/restore-runners/$id" >/dev/null
}

cleanup() {
  local rc=$?
  if [ "${OLYMPOS_E2E_KEEP:-}" = 1 ]; then
    echo "kept: machines olympos-ans-runner-*, lab runners ans-e2e-*, files in $work" >&2
    exit $rc
  fi
  for d in "${distros[@]}"; do
    remove_runner "ans-e2e-$d" || echo "could not remove the lab runner ans-e2e-$d" >&2
    # Loop devices belong to the kernel all machines share: detach them before the machine goes.
    orb -m "olympos-ans-runner-$d" -u root sh -c 'systemctl stop olympos-runner docker docker.socket 2>/dev/null
      umount /var/lib/docker 2>/dev/null
      for f in /var/lib/olympos-e2e/data.img /var/lib/olympos-e2e/other.img; do
        for l in $(losetup -j "$f" -O NAME -n); do losetup -d "$l"; done
      done' >/dev/null 2>&1 || true
    orb delete -f "olympos-ans-runner-$d" >/dev/null 2>&1 || true
  done
  rm -rf "$work"
  exit $rc
}
trap cleanup EXIT

# --- helpers --------------------------------------------------------------------------------------
fails=0
say() { printf '%s\n' "$*"; }
pass() { say "  PASS  $*"; }
fail() { say "  FAIL  $*"; fails=$((fails + 1)); }
check() { local what="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$what"; else fail "$what"; fi; }
require() { if [ "$fails" -gt 0 ]; then say "stopping: $fails check(s) failed"; exit 1; fi; }
vm() { orb -m "$machine" -u root "$@"; }
playbook() { # playbook <step> <extra args...>: site.yml without a terminal, output in $log, exit code in $rc
  log="$work/$distro-$1.log"; shift
  set +e
  ANSIBLE_NOCOLOR=1 ANSIBLE_FORCE_COLOR=0 ANSIBLE_RETRY_FILES_ENABLED=0 FAKE_AZ_STATE="$work/az-state.json" \
    FAKE_AZ_LOG="$work/az.log" ansible-playbook -i "$inv" site.yml -e "olympos_cosign_bin=$cosign_bin" "$@" \
    </dev/null >"$log" 2>&1
  rc=$?
  set -e
  say "  ansible-playbook $* -> rc=$rc ($(grep -E 'ok=[0-9]+ ' "$log" | tail -1 | sed 's/^ *//'))"
}
in_log() { grep -qF -- "$1" "$log"; }
tail_log() { say "--- last lines of $log"; tail -n 30 "$log"; }
changed_total() {
  awk '/^PLAY RECAP/ {r=1; next} r && /changed=/ {for (i=1; i<=NF; i++) if ($i ~ /^changed=/) {sub("changed=","",$i); s+=$i}} END {print s+0}' "$log"
}
pkg_version() {
  if [ "$distro" = ubuntu ]; then vm dpkg-query -W -f='${Version}' olympos-runner; else vm rpm -q --qf '%{VERSION}-%{RELEASE}' olympos-runner; fi
}
field() { python3 -I -c 'import json,sys; v=json.loads(sys.argv[1]).get(sys.argv[2]); print(str(v).lower() if isinstance(v, bool) else v)' "$1" "$2"; }
echo '{}' > "$work/az-state.json"

# --- one distro -----------------------------------------------------------------------------------
run_distro() {
  distro="$1"
  machine="olympos-ans-runner-$distro"
  local name="ans-e2e-$distro"
  say ""
  say "=== $distro ($(image_of "$distro"), runner $name, lab $lab, gateway $node:$gw_port) ==="
  remove_runner "$name"
  orb delete -f "$machine" >/dev/null 2>&1 || true
  orb create "$(image_of "$distro")" "$machine" >/dev/null
  # What an Azure image has and an OrbStack machine may not: Python for Ansible (and mkfs.ext4 for step 1's disk). The gateway's in-cluster name points
  # at the lab's node, whose NodePort is the gateway (its certificate names olympos-gateway.olympos.svc).
  if [ "$distro" = rocky ]; then vm dnf -y -q install python3 e2fsprogs >/dev/null; fi
  vm sh -c "echo '$node $gw_name' >> /etc/hosts"
  # Two disks: an empty one, and one with ext4 that the playbook must never touch.
  vm sh -c 'mkdir -p /var/lib/olympos-e2e && truncate -s 8G /var/lib/olympos-e2e/data.img && truncate -s 256M /var/lib/olympos-e2e/other.img'
  disk="$(vm losetup --show -f /var/lib/olympos-e2e/data.img)"
  other="$(vm losetup --show -f /var/lib/olympos-e2e/other.img)"
  vm mkfs.ext4 -q "$other"
  say "  data disk $disk, ext4 disk $other"

  inv="$work/$distro-inventory.yml"
  cat > "$inv" <<EOF
all:
  children:
    olympos_runners:
      hosts:
        runner-$distro:
          ansible_host: orb
          ansible_user: root@$machine
          ansible_ssh_common_args: -F $HOME/.orbstack/ssh/config
          olympos_version: $version
          olympos_runner_name: $name
          olympos_runner_gateway: $gw_name:$gw_port
          olympos_runner_data_disk: $disk
EOF

  # 1. a disk with a filesystem is refused
  say "[$distro 1] the data disk has ext4: refused"
  playbook 1-ext4 -e "olympos_runner_data_disk=$other"
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "the run succeeded on a disk with ext4"
  in_log "has a ext4 signature" && pass "failed with: has a ext4 signature" || { fail "no 'has a ext4 signature'"; tail_log; }
  check "the disk still has ext4" test "$(vm blkid -p -s TYPE -o value "$other")" = ext4
  check "Docker was not installed" vm test ! -e /usr/bin/docker
  require

  # 2. everything up to the token
  say "[$distro 2] the empty disk, no token, no terminal"
  playbook 2-no-token
  [ "$rc" -ne 0 ] && pass "the run failed (rc=$rc)" || fail "the run succeeded without a token"
  in_log "got no install token" && pass "failed with: got no install token" || { fail "no 'got no install token'"; tail_log; }
  require
  mnt="$(vm findmnt -no FSTYPE,OPTIONS /var/lib/docker || true)"
  say "  /var/lib/docker: $mnt"
  check "Docker's data root is XFS" test "${mnt%% *}" = xfs
  check "with project quotas (prjquota)" grep -q prjquota <<<"$mnt"
  check "mounted from the data disk" test "$(vm findmnt -no SOURCE /var/lib/docker)" = "$disk"
  check "fstab mounts it by UUID with pquota" vm grep -Eq "^UUID=$(vm blkid -p -s UUID -o value "$disk") /var/lib/docker xfs defaults,pquota,nofail" /etc/fstab
  check "docker.service requires the mount" vm grep -qx 'RequiresMountsFor=/var/lib/docker' /etc/systemd/system/docker.service.d/olympos-runner.conf
  daemon="$(vm cat /etc/docker/daemon.json)"
  check "daemon.json: userns-remap default" python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["userns-remap"] == "default"' "$daemon"
  check "daemon.json: no containerd image store" python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["features"]["containerd-snapshotter"] is False' "$daemon"
  info="$(vm docker info --format json)"
  check "docker info: userns" python3 -I -c 'import json,sys; assert any("name=userns" in o for o in json.loads(sys.argv[1])["SecurityOptions"])' "$info"
  check "docker info: overlay2" python3 -I -c 'import json,sys; assert json.loads(sys.argv[1])["Driver"] == "overlay2"' "$info"
  check "the package is $pkg_ver (got $(pkg_version 2>&1))" test "$(pkg_version)" = "$pkg_ver"
  check "the runner's user is in the docker group" vm sh -c 'id -nG olympos-runner | grep -qw docker'
  yaml="$(vm cat /etc/olympos-runner/runner.yaml)"
  check "runner.yaml: server is the gateway" grep -qx "server: \"$gw_name:$gw_port\"" <<<"$yaml"
  check "runner.yaml: no limits, no ingest" bash -c '! grep -Eq "^(limits|ingest):" <<<"$1"' _ "$yaml"
  check "runner.yaml is 640 olympos-runner" test "$(vm stat -c '%a %U:%G' /etc/olympos-runner/runner.yaml)" = "640 olympos-runner:olympos-runner"
  check "not enrolled" bash -c 'grep -qx "enrolled: no" <<<"$1"' _ "$(vm sudo -u olympos-runner olympos-runner status 2>&1 || true)"
  check "the service is not running" test "$(vm systemctl is-active olympos-runner 2>&1 || true)" != active
  require

  # 3. enroll with a token the lab's API gives, as Add runner does
  say "[$distro 3] added in the lab, enrolled with its token"
  local install ca token
  install="$(api POST /restore-runners "{\"name\": \"$name\"}")"
  ca="$(python3 -I -c 'import json,re,sys; print(re.search(r"--ca (\S+)", json.loads(sys.argv[1])["command"]).group(1))' "$install")"
  token="$(python3 -I -c 'import json,re,sys; print(re.search(r"<<< .(olyr_[A-Za-z0-9_-]+).", json.loads(sys.argv[1])["command"]).group(1))' "$install")"
  ( umask 077; printf 'olympos_runner_token: %s\nolympos_runner_ca: %s\n' "$token" "$ca" > "$work/$distro-token.yml" )
  playbook 3-enroll -e "@$work/$distro-token.yml"
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  require
  check "the token is not in the output" bash -c '! grep -qF "$1" "$2"' _ "$token" "$log"
  check "no olyr_ token at all in the output" bash -c '! grep -q "olyr_[A-Za-z0-9]" "$1"' _ "$log"
  in_log "enrolled as runner" && pass "the output shows the enrollment" || fail "no 'enrolled as runner' in the output"
  check "enrolled" bash -c 'grep -qx "enrolled: yes" <<<"$1"' _ "$(vm sudo -u olympos-runner olympos-runner status 2>&1 || true)"
  check "the service is active and enabled" test "$(vm systemctl is-active olympos-runner) $(vm systemctl is-enabled olympos-runner)" = "active enabled"
  local r="" n=0
  while :; do
    r="$(runner_json "$name" || true)"
    [ -n "$r" ] && [ "$(field "$r" status)" = online ] && [ "$(field "$r" quota_ok)" = true ] && break
    [ $n -ge 36 ] && break
    sleep 5; n=$((n + 1))
  done
  say "  lab: status $(field "$r" status), quota_ok $(field "$r" quota_ok), docker_userns $(field "$r" docker_userns), version $(field "$r" version), arch $(field "$r" arch)"
  check "the lab lists the runner online" test "$(field "$r" status)" = online
  check "with a working disk quota (quota_ok)" test "$(field "$r" quota_ok)" = true
  check "with Docker's user namespaces (docker_userns)" test "$(field "$r" docker_userns)" = true
  check "running $version" test "$(field "$r" version)" = "$version"
  require

  # 4. a changed runner.yaml restarts the runner
  say "[$distro 4] olympos_runner_limits_share=0.5: runner.yaml changes, the runner reconnects"
  playbook 4-share -e olympos_runner_limits_share=0.5
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  check "runner.yaml has limits.share 0.5" vm grep -qx '  share: 0.5' /etc/olympos-runner/runner.yaml
  in_log "TASK [runner : Restart the runner for its new settings]" && pass "the runner was restarted" || fail "no restart"
  in_log "TASK [runner : Wait until the runner is connected to Olympos]" && pass "and the run waited for its connection" || fail "no wait"
  require

  # 5. idempotency
  say "[$distro 5] the same again: nothing changes"
  playbook 5-idempotent -e olympos_runner_limits_share=0.5
  [ "$rc" -eq 0 ] && pass "the run succeeded" || { fail "the run failed (rc=$rc)"; tail_log; }
  check "PLAY RECAP: changed=0 (got $(changed_total))" test "$(changed_total)" = 0
  r="$(runner_json "$name" || true)"
  check "the lab still lists the runner online" test "$(field "$r" status)" = online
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
