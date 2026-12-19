#!/usr/bin/env bash
# Run as root inside a disposable Linux container. All paths are redirected.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d)"
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{etc/systemd/system,etc/serverstatus,opt/ServerStatus/server,release}
sed -e '$d' -e "s|/etc/serverstatus|$root/etc/serverstatus|g; s|/etc/systemd/system|$root/etc/systemd/system|g" \
    -e "s|/opt/|$root/opt/|g; s|/var/lib/serverstatus|$root/state|g; s|/var/backups/serverstatus|$root/backups|g" \
    -e 's/^SERVER_USER=serverstatus$/SERVER_USER=root/' ssr.sh > "$root/fixture"
cat >> "$root/fixture" <<'EOF'
fetch() { cp "$root/release/${1##*/}" "$2"; }
need_systemd() { :; }
sleep() { :; }
systemctl() {
  echo "$*" >> "$root/calls"
  if [ "$1" = "${FAIL_STEP:-}" ] && [ -f "$root/fail-once" ]; then
    rm "$root/fail-once"
    return 1
  fi
  return 0 # is-active succeeds even if the old process never restarted
}
curl() { cat >/dev/null; echo "${HTTP_CODE:-415}"; }
need_docker() { :; }
docker() { return 1; }
docker_pull_release() { D_REF=test; }
docker_conf_test() { echo 'invalid test config' > "$WORK/conftest.log"; return 1; }
main "$@"
EOF
export root SSR_NO_TTY=1 SSR_ATTEST=0
unset SSR_VERSION SSR_PASS SUDO_USER
run() { bash "$root/fixture" -y "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
reject() { if run "$@" >"$root/out" 2>"$root/err"; then fail "unexpected success: $*"; fi; }
conf="$root/etc/serverstatus"
old="$root/opt/ServerStatus"
units="$root/etc/systemd/system"
echo v1-test > "$conf/version.pin"
(
  cd "$root/release"
  for comp in server client; do
    printf '#!/bin/sh\nexit 0\n' > "stat_$comp-$(uname -m)-unknown-linux-musl"
  done
  sha256sum stat_* > SHA256SUMS
  echo tag=v2-test > RELEASE
)

run server install 2>"$root/install.log" || { cat "$root/install.log"; exit 1; }
grep -qx v1-test "$root/opt/serverstatus/bin/stat_server.version"
run server add-host hkX1 >"$root/pass1"
run server add-host hk.1 >"$root/pass2"
reject server add-host hk.1
reject server add-host hk:1
cp "$conf/server.toml" "$root/original"
for step in daemon-reload enable restart; do
  touch "$root/fail-once"
  FAIL_STEP="$step" reject restart server
done
touch "$root/fail-once"
FAIL_STEP=restart reject server add-host failed
cmp "$conf/server.toml" "$root/original"
test ! -s "$root/out"
run server remove-host hk.1
grep -q 'name = "hkX1"' "$conf/server.toml"
echo "service failures, rollback and host names OK"

opts=(--addr https://example.invalid/report --user hkX1 --pass-file "$root/pass1")
HTTP_CODE=401 reject client install "${opts[@]}"
test ! -e "$conf/client.env"
run client install "${opts[@]}" --version v2-test
grep -qx v2-test "$root/opt/serverstatus/bin/stat_client.version"
cp "$conf/client.env" "$root/good"
HTTP_CODE=401 reject client reconfig --pass-file "$root/pass2"
cmp "$conf/client.env" "$root/good"
HTTP_CODE=401 run client reconfig --skip-probe --pass-file "$root/pass2"
if cmp -s "$conf/client.env" "$root/good"; then fail '--skip-probe ignored'; fi
touch "$root/fail-once"
FAIL_STEP=restart reject client reconfig --pass-file "$root/pass1"
if cmp -s "$conf/client.env" "$root/good"; then fail 'client rollback failed'; fi
echo "HTTP probe enforcement and explicit override OK"

run client uninstall --purge
echo 'ExecStart=/opt/ServerStatus/client/stat_client -a "https://example.invalid/report" -u hk1 -p dummy' > "$units/stat_client.service"
HTTP_CODE=401 reject client migrate
test -f "$units/stat_client.service"
run client migrate
test ! -e "$units/stat_client.service"
cp "$conf/server.toml" "$old/server/config.toml"
run server uninstall --purge
touch "$units/stat_server.service"
mkdir -p "$root/state"
echo 'previous' > "$root/state/stats.json"
echo '{"servers":[]}' > "$old/stats.json"
touch "$root/fail-once"
FAIL_STEP=restart reject server migrate
grep -qx previous "$root/state/stats.json"
test -f "$units/stat_server.service"
test ! -e "$units/ssr-server.service"
run server migrate
cmp "$old/stats.json" "$root/state/stats.json"
test "$(stat -c %a "$root/state/stats.json")" = 600
echo "client/server migration and stats rollback OK"

mkdir -p "$root/docker/data"
echo keep > "$root/docker/data/stats.json"
reject docker init "$root/docker" --from "$old/server/config.toml" --port 8088
grep -qx keep "$root/docker/data/stats.json"
reject docker init "$root/new" --from "$old/server/config.toml" --port 8088
grep -q 'invalid test config' "$root/err"
test ! -e "$root/new/config.toml"
test ! -e "$root/new/data/stats.json"
echo "Docker import failure preserves data OK"
