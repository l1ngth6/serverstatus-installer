#!/usr/bin/env bash
# Run as root inside a disposable Linux container. All paths are redirected.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$(mktemp -d)"
trap 'rm -rf -- "$root"' EXIT
mkdir -p "$root"/{etc/systemd/system,etc/serverstatus,opt/ServerStatus/server,release}
for script in ssr ssr-client; do
  sed -e '$d' -e "s|/etc/serverstatus|$root/etc/serverstatus|g; s|/etc/systemd/system|$root/etc/systemd/system|g" \
    -e "s|/opt/|$root/opt/|g; s|/var/lib/serverstatus|$root/state|g; s|/var/backups/serverstatus|$root/backups|g" \
    -e 's/^SERVER_USER=serverstatus$/SERVER_USER=root/' "$script.sh" > "$root/$script"
  cat >> "$root/$script" <<'EOF'
fetch() { echo fetch >>"$root/network"; cp "$root/release/${1##*/}" "$2"; }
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
journalctl() { echo "$*" >>"$root/calls"; }
curl() { echo "$*" >>"$root/network"; cat >"$root/auth"; echo "${HTTP_CODE:-415}"; }
need_docker() { :; }
docker() { return 1; }
docker_pull_release() { D_REF=test; }
docker_conf_test() { echo 'invalid test config' > "$WORK/conftest.log"; return 1; }
main "$@"
EOF
done
export root SSR_NO_TTY=1 SSR_ATTEST=0
unset SSR_VERSION SSR_PASS SUDO_USER
script=ssr
run() { bash "$root/$script" -y "$@"; }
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

# Standalone script can take over the installed client without touching the server.
script=ssr-client
cp "$conf/server.toml" "$root/server-copy"
run status | grep -q hk1
run test
run uninstall --purge
reject install <<< 'invalid paste'
reject install <<< 'https://hk:secret@host:65536'
HTTP_CODE=401 reject install <<< 'https://hk:secret@host'
test ! -f "$conf/client.env"
touch "$root/fail-once"
FAIL_STEP=restart reject install <<< 'https://hk:secret@host'
test ! -f "$units/ssr-client.service"
run <<< 'https://hk:secret:word@status.example.com' >"$root/out" 2>&1
grep -q 'https://hk1:password@status.example.com' "$root/out"
grep -Fxq "SSR_ADDR='https://status.example.com/report'" "$conf/client.env"
grep -Fxq 'user = "hk:secret:word"' "$root/auth"
test "$(stat -c %a "$conf/client.env")" = 600
: >"$root/network"
for action in start stop restart status; do run "$action" >>"$root/out"; done
run logs -n 15
run <<< '0' >>"$root/out"
grep -q '请选择' "$root/out"
grep -qx 'restart ssr-client.service' "$root/calls"
grep -qx -- '-u ssr-client.service --no-pager -n 15' "$root/calls"
test ! -s "$root/network"
if grep -q 'secret:word' "$root/out" "$units/ssr-client.service"; then fail 'password exposed'; fi
reject restart server
reject docker
reject install
cp "$conf/client.env" "$root/good"
HTTP_CODE=401 reject config <<< 'hk:wrong@status.example.com'
touch "$root/fail-once"
FAIL_STEP=restart reject config <<< 'hk:new@status.example.com'
cmp "$conf/client.env" "$root/good"
run config <<< 'grpc://hk:secret@127.0.0.1:9394'
grep -Fxq "SSR_ADDR='grpc://127.0.0.1:9394'" "$conf/client.env"
reject test
run config <<< 'hk:secret@status.example.com:443/report'
grep -Fxq "SSR_ADDR='https://status.example.com:443/report'" "$conf/client.env"
run config --extra '-n --vnstat-mr 15'
run config --addr new.example.com
grep -Fxq "SSR_EXTRA_ARGS='-n --vnstat-mr 15'" "$conf/client.env"
echo "standalone client install, menu, direct commands and config rollback OK"

bin="$root/opt/serverstatus/bin/stat_client"
asset="$root/release/stat_client-$(uname -m)-unknown-linux-musl"
cp "$bin" "$root/orig"
echo '# v2' >> "$asset"
(cd "$root/release"; sha256sum stat_* > SHA256SUMS)
cp "$asset" "$root/verified"
echo '# corrupted' >> "$asset"
reject upgrade --version v2-test
grep -q 'SHA-256 校验失败' "$root/err"
cmp "$root/orig" "$bin"
cp "$root/verified" "$asset"
touch "$root/fail-once"
FAIL_STEP=restart reject upgrade --version v2-test
cmp "$root/orig" "$bin"
grep -qx v1-test "$bin.version"
run upgrade --version v2-test
cmp "$asset" "$bin"
grep -qx v2-test "$bin.version"
run rollback
cmp "$root/orig" "$bin"
run uninstall
test -f "$conf/client.env"
echo 'p@ss/word' | run install --addr status.example.com --user hk --pass-file -
grep -Fxq "SSR_PASS='p@ss/word'" "$conf/client.env"
run uninstall --purge
run install --addr status.example.com --gid group1 --alias hk --pass-file "$root/pass1"
grep -Fxq "SSR_GID='group1'" "$conf/client.env"
run uninstall --purge
echo 'ExecStart=/opt/ServerStatus/client/stat_client -a "https://example.invalid/report" -u hk1 -p dummy' > "$units/stat_client.service"
reject install
run migrate
test ! -e "$units/stat_client.service"
run test
cmp "$conf/server.toml" "$root/server-copy"
echo "standalone client verification, version rollback and migration OK"
