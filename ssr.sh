#!/usr/bin/env bash
# ssr.sh: hardened installer and manager for ServerStatus-Rust (stat_server / stat_client).
#
# What it does differently from upstream scripts/status.sh:
#   * Installs the latest release of SSR_REPO by default, or the one given by --version/SSR_VERSION.
#     HTTPS only, certificate checks on. Every binary is checked against the release's SHA256SUMS,
#     fetched straight from github.com (so a mirror set with SSR_MIRROR cannot swap binaries).
#     If an authenticated `gh` is present, the GitHub build attestation is verified too.
#   * Works in a private mktemp directory; never trusts files already sitting in /tmp.
#   * Services run without root (client: DynamicUser, server: system user "serverstatus")
#     with systemd sandboxing.
#   * Secrets live in root-only files (/etc/serverstatus/client.env 0600,
#     /etc/serverstatus/server.toml 0640 root:serverstatus), never in unit files or argv.
#   * A fresh server config has no demo hosts/groups, random admin password and JWT secret,
#     and listens on 127.0.0.1 only (put a TLS reverse proxy in front).
#   * Atomic binary replacement, previous binary kept for rollback.
#
# Usage: see `ssr.sh help`.

set -Eeuo pipefail
umask 077
shopt -s inherit_errexit 2>/dev/null || true

# Repository whose GitHub Releases hold the binaries (built by its .github/workflows/build.yml).
SSR_REPO="${SSR_REPO:-l1ngth6/serverstatus-installer}"
# Release to install: "latest" or a tag such as v1.8.2-255ff33. Also settable with --version.
SSR_VERSION="${SSR_VERSION:-latest}"
# Build attestation check with gh: auto (if gh is installed and logged in), 1 (required), 0 (off).
SSR_ATTEST="${SSR_ATTEST:-auto}"

BIN_DIR=/opt/serverstatus/bin
CONF_DIR=/etc/serverstatus
CLIENT_ENV="$CONF_DIR/client.env"
SERVER_CONF="$CONF_DIR/server.toml"
STATE_DIR=/var/lib/serverstatus
UNIT_DIR=/etc/systemd/system
CLIENT_UNIT=ssr-client.service
SERVER_UNIT=ssr-server.service
SERVER_USER=serverstatus
BACKUP_ROOT=/var/backups/serverstatus

# Upstream status.sh / one-touch.sh locations (for `migrate`)
OLD_CLIENT_UNIT="$UNIT_DIR/stat_client.service"
OLD_SERVER_UNIT="$UNIT_DIR/stat_server.service"
OLD_SERVER_CONFS=(/opt/ServerStatus/server/config.toml /opt/ServerStatus/config.toml)

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_OFF=$'\033[0m'
[ -t 2 ] || { C_RED=; C_GRN=; C_YEL=; C_OFF=; }
info() { printf '%s[info]%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
warn() { printf '%s[warn]%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '%s[error]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }
trap 'die "failed at line $LINENO: $BASH_COMMAND"' ERR

WORK=""
DL_FILE=""
cleanup() { [ -n "$WORK" ] && rm -rf -- "$WORK"; }
trap cleanup EXIT

usage() {
  cat <<EOF
ssr.sh: ServerStatus-Rust installer (binaries from github.com/$SSR_REPO)

Global option (before the command): --version TAG   install that release instead of the latest

Client:
  ssr.sh client install --addr URL (--user NAME | --gid GID --alias ALIAS)
                        [--pass-file FILE|-] [--extra "ARGS"]
        Password: --pass-file FILE, --pass-file - (stdin), env SSR_PASS, or an interactive prompt.
        URL examples: https://status.example.com/report   grpcs://status.example.com:9394
        --extra: extra stat_client flags, e.g. "-n --vnstat-mr 1 --disable-ping"
  ssr.sh client migrate      take over a client installed by upstream status.sh/one-touch.sh
  ssr.sh client upgrade      install the latest (or --version) release; no-op if already there
  ssr.sh client rollback     go back to the previous binary
  ssr.sh client uninstall [--purge]

Server:
  ssr.sh server install [--http 127.0.0.1:8080] [--grpc 127.0.0.1:9394]
  ssr.sh server add-host NAME [--alias ALIAS] [--location LOC]   prints the new host's password
  ssr.sh server migrate      take over a server installed by upstream status.sh/one-touch.sh
  ssr.sh server upgrade | rollback | uninstall [--purge]

Other:
  ssr.sh status              show installed and latest release, and service state
  ssr.sh releases            list recent releases (needs nothing but curl/wget)

Environment:
  SSR_VERSION  same as --version (default: latest)
  SSR_MIRROR   optional HTTPS prefix for binary downloads, e.g. https://gh-proxy.com/
               (safe: SHA256SUMS always comes from github.com and every binary is checked)
  SSR_ATTEST   auto | 1 | 0: verify GitHub build attestations with gh (default auto)
EOF
}

# ----------------------------------------------------------------------------- helpers

need_root() { [ "$(id -u)" -eq 0 ] || die "run as root (sudo bash ssr.sh ...)"; }

need_systemd() {
  command -v systemctl >/dev/null && [ -d /run/systemd/system ] || die "systemd is required"
}

check_repo() {
  [[ "$SSR_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$SSR_REPO" != CHANGE_ME/* ]] \
    || die "set SSR_REPO (owner/repo) at the top of ssr.sh"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) ARCH=x86_64 ;;
    aarch64|arm64|armv8l|armv8b|aarch64_be) ARCH=aarch64 ;;
    *) die "unsupported architecture: $(uname -m)" ;;
  esac
}

# Resolve SSR_VERSION to a concrete tag (TAG) and load that release's checksums (SUMS file).
# Done once per run, so every component comes from the same release.
TAG=""; SUMS=""; UPSTREAM=""
resolve_release() {
  [ -z "$TAG" ] || return 0
  mkwork
  local base="https://github.com/${SSR_REPO}/releases"
  if [ "$SSR_VERSION" = latest ]; then
    fetch "$base/latest/download/RELEASE" "$WORK/RELEASE" || die "cannot read the latest release of $SSR_REPO"
    TAG="$(sed -n 's/^tag=//p' "$WORK/RELEASE" | head -1)"
  else
    TAG="$SSR_VERSION"
  fi
  [[ "$TAG" =~ ^v[0-9A-Za-z._+-]{1,64}$ ]] || die "bad release tag: '$TAG'"
  # Checksums always straight from github.com, never through SSR_MIRROR.
  fetch "$base/download/$TAG/SHA256SUMS" "$WORK/SHA256SUMS" || die "release $TAG not found in $SSR_REPO"
  fetch "$base/download/$TAG/RELEASE" "$WORK/RELEASE" 2>/dev/null || : >"$WORK/RELEASE"
  UPSTREAM="$(sed -n 's/^upstream=//p' "$WORK/RELEASE" | head -1)"
  local patches; patches="$(sed -n 's/^patches=//p' "$WORK/RELEASE" | head -1)"
  SUMS="$WORK/SHA256SUMS"
  info "release $TAG${UPSTREAM:+ (upstream ${UPSTREAM:0:12}${patches:+, build patches: $patches})}"
}

expected_sha() { # $1 = stat_client | stat_server
  resolve_release
  local v
  v="$(awk -v n="$1-${ARCH}-unknown-linux-musl" '$2 == n || $2 == "*" n { print $1 }' "$SUMS" | head -1)"
  [[ "$v" =~ ^[0-9a-f]{64}$ ]] || die "no SHA-256 for $1/$ARCH in release $TAG"
  printf '%s' "$v"
}

verify_attestation() { # $1 file
  [ "$SSR_ATTEST" = 0 ] && return 0
  if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
    gh attestation verify "$1" --repo "$SSR_REPO" --signer-workflow "$SSR_REPO/.github/workflows/build.yml" >/dev/null \
      || die "build attestation check failed for $1"
    info "build attestation ok ($SSR_REPO build.yml)"
  elif [ "$SSR_ATTEST" = 1 ]; then
    die "SSR_ATTEST=1 but no logged-in gh found"
  fi
}

mkwork() { [ -n "$WORK" ] || WORK="$(mktemp -d /tmp/ssr.XXXXXXXX)"; }

fetch() { # $1 url, $2 out
  local url="$1" out="$2"
  [[ "$url" == https://* ]] || die "refusing non-HTTPS URL: $url"
  if command -v curl >/dev/null; then
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 -o "$out" "$url"
  elif command -v wget >/dev/null; then
    wget --https-only -q --tries=3 --timeout=30 -O "$out" "$url"
  else
    die "need curl or wget (apt install curl ca-certificates)"
  fi
}

download_verified() { # $1 component -> sets DL_FILE to the verified file
  local comp="$1" sha url out
  resolve_release
  sha="$(expected_sha "$comp")"
  out="$WORK/$comp"
  case "${SSR_MIRROR:-}" in ""|https://*) ;; *) die "SSR_MIRROR must start with https://";; esac
  url="${SSR_MIRROR:-}https://github.com/${SSR_REPO}/releases/download/${TAG}/${comp}-${ARCH}-unknown-linux-musl"
  info "downloading $comp ($ARCH) $TAG"
  fetch "$url" "$out" || die "download failed: $url"
  printf '%s  %s\n' "$sha" "$out" | sha256sum -c --status - \
    || die "SHA-256 mismatch for $comp: got $(sha256sum "$out" | cut -d' ' -f1), want $sha"
  info "SHA-256 ok: $sha"
  verify_attestation "$out"
  chmod 0700 "$out"   # still inside the root-only work dir; lets us run '-t' on it before installing
  DL_FILE="$out"
}

installed_matches() { # $1 component: is the installed binary the one in release TAG?
  local f="$BIN_DIR/$1" want
  resolve_release
  want="$(expected_sha "$1")"
  [ -f "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$want" ]
}

install_binary() { # $1 component, $2 verified file
  local comp="$1" src="$2" dst="$BIN_DIR/$1"
  install -d -o root -g root -m 0755 /opt/serverstatus "$BIN_DIR"
  install -o root -g root -m 0755 "$src" "$BIN_DIR/.$comp.new"
  if [ -f "$dst" ]; then cp -p "$dst" "$BIN_DIR/$comp.prev"; fi
  if [ -f "$BIN_DIR/$comp.version" ]; then cp -p "$BIN_DIR/$comp.version" "$BIN_DIR/$comp.prev.version"; fi
  mv -f "$BIN_DIR/.$comp.new" "$dst"
  printf '%s\n' "$TAG" >"$BIN_DIR/$comp.version"; chmod 0644 "$BIN_DIR/$comp.version"
}

# A value we are willing to put inside single quotes in a systemd EnvironmentFile.
check_env_value() { # $1 name, $2 value
  [ -n "$2" ] || die "$1 is empty"
  case "$2" in *"'"*|*\\*|*$'\n'*|*$'\r'*) die "$1 contains a quote, backslash or newline; please change it";; esac
}

check_name() { # host names / gids / aliases used in TOML strings
  [[ "$2" =~ ^[A-Za-z0-9._@:-]{1,64}$ ]] || die "$1 must match [A-Za-z0-9._@:-]{1,64}: '$2'"
}

gen_secret() { head -c 18 /dev/urandom | base64 | tr '+/' '-_'; }

unit_active() { systemctl is-active --quiet "$1"; }

wait_active() { # $1 unit
  local i
  for i in 1 2 3 4 5 6 7 8; do
    sleep 1
    if unit_active "$1"; then
      # still up a few seconds later = it did not crash on start
      sleep 2; unit_active "$1" && return 0
    fi
  done
  return 1
}

backup_dir() {
  local d
  d="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  install -d -m 0700 "$d"
  printf '%s' "$d"
}

# Split a systemd ExecStart= command line into words. Handles "double" and 'single' quotes.
# No eval, no globbing.
split_words() { # $1 string -> WORDS array
  local s="$1" w="" c q=""
  WORDS=()
  local i n=${#s} have=0
  for ((i = 0; i < n; i++)); do
    c="${s:i:1}"
    if [ -n "$q" ]; then
      if [ "$c" = "$q" ]; then q=""; else w+="$c"; fi
    elif [ "$c" = '"' ] || [ "$c" = "'" ]; then
      q="$c"; have=1
    elif [ "$c" = ' ' ] || [ "$c" = $'\t' ]; then
        if [ "$have" = 1 ]; then WORDS+=("$w"); w=""; have=0; fi
    else
      w+="$c"; have=1
    fi
  done
  [ -z "$q" ] || die "unbalanced quote in ExecStart"
  if [ "$have" = 1 ]; then WORDS+=("$w"); fi
  return 0
}

# ----------------------------------------------------------------------------- units

HARDENING='NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=read-only
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
MemoryDenyWriteExecute=yes
CapabilityBoundingSet=
AmbientCapabilities=
SystemCallArchitectures=native
SystemCallFilter=@system-service
SystemCallFilter=~@privileged @resources
SystemCallErrorNumber=EPERM
UMask=0077'

write_client_unit() {
  cat >"$UNIT_DIR/$CLIENT_UNIT.tmp" <<EOF
# Managed by ssr.sh (github.com/$SSR_REPO). Secrets are in $CLIENT_ENV.
[Unit]
Description=ServerStatus-Rust client
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
DynamicUser=yes
EnvironmentFile=$CLIENT_ENV
ExecStart=$BIN_DIR/stat_client \$SSR_EXTRA_ARGS
Restart=always
RestartSec=5
# ss(8) needs netlink; ps/df read /proc and mounted filesystems read-only.
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
$HARDENING

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$UNIT_DIR/$CLIENT_UNIT.tmp"
  mv -f "$UNIT_DIR/$CLIENT_UNIT.tmp" "$UNIT_DIR/$CLIENT_UNIT"
}

write_server_unit() {
  cat >"$UNIT_DIR/$SERVER_UNIT.tmp" <<EOF
# Managed by ssr.sh (github.com/$SSR_REPO). Config: $SERVER_CONF
[Unit]
Description=ServerStatus-Rust server
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=$SERVER_USER
Group=$SERVER_USER
StateDirectory=serverstatus
WorkingDirectory=$STATE_DIR
ExecStartPre=$BIN_DIR/stat_server -t -c $SERVER_CONF
ExecStart=$BIN_DIR/stat_server -c $SERVER_CONF
Restart=on-failure
RestartSec=5
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
$HARDENING
# server only: it needs neither /home nor other processes
ProtectHome=yes
ProtectProc=invisible
ProcSubset=pid
PrivateUsers=yes
RemoveIPC=yes

[Install]
WantedBy=multi-user.target
EOF
  chmod 0644 "$UNIT_DIR/$SERVER_UNIT.tmp"
  mv -f "$UNIT_DIR/$SERVER_UNIT.tmp" "$UNIT_DIR/$SERVER_UNIT"
}

# ----------------------------------------------------------------------------- client

write_client_env() { # addr user gid alias pass extra
  local addr="$1" user="$2" gid="$3" alias="$4" pass="$5" extra="$6"
  check_env_value addr "$addr"
  check_env_value password "$pass"
  case "$addr" in
    http://127.0.0.1*|http://localhost*|http://\[::1\]*) ;;
    http://*|grpc://*) warn "addr uses plain text ($addr): the password is sent unencrypted. Prefer https:// or grpcs://." ;;
    https://*|grpcs://*) ;;
    *) die "addr must start with https://, grpcs://, http:// or grpc://" ;;
  esac
  install -d -o root -g root -m 0755 "$CONF_DIR"
  {
    echo "# ServerStatus-Rust client settings, read by systemd (root only). Managed by ssr.sh."
    echo "SSR_ADDR='$addr'"
    if [ -n "$gid" ]; then
      check_env_value gid "$gid"; check_env_value alias "$alias"
      echo "SSR_GID='$gid'"
      echo "SSR_ALIAS='$alias'"
    else
      check_env_value user "$user"
      echo "SSR_USER='$user'"
    fi
    echo "SSR_PASS='$pass'"
    if [ -n "$extra" ]; then check_env_value extra "$extra"; fi
    echo "SSR_EXTRA_ARGS='$extra'"
  } >"$CLIENT_ENV.tmp"
  chown root:root "$CLIENT_ENV.tmp"; chmod 0600 "$CLIENT_ENV.tmp"
  mv -f "$CLIENT_ENV.tmp" "$CLIENT_ENV"
}

read_password() { # $1 pass-file or "" -> PASS
  local pf="$1"
  if [ -n "$pf" ]; then
    if [ "$pf" = "-" ]; then IFS= read -r PASS || true
    else [ -r "$pf" ] || die "cannot read $pf"; IFS= read -r PASS <"$pf" || true; fi
  elif [ -n "${SSR_PASS:-}" ]; then
    PASS="$SSR_PASS"
  elif [ -t 0 ]; then
    IFS= read -rs -p "client password: " PASS; echo >&2
  else
    die "no password: use --pass-file, SSR_PASS, or run interactively"
  fi
  [ -n "$PASS" ] || die "empty password"
}

start_client() {
  systemctl daemon-reload
  systemctl enable --quiet "$CLIENT_UNIT"
  systemctl restart "$CLIENT_UNIT"
  if wait_active "$CLIENT_UNIT"; then info "client running ($CLIENT_UNIT)"
  else
    journalctl -u "$CLIENT_UNIT" -n 20 --no-pager >&2 || true
    return 1
  fi
}

client_install() {
  local addr="" user="" gid="" alias="" pf="" extra=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --addr) addr="${2:?}"; shift 2 ;;
      --user|-u) user="${2:?}"; shift 2 ;;
      --gid|-g) gid="${2:?}"; shift 2 ;;
      --alias) alias="${2:?}"; shift 2 ;;
      --pass-file) pf="${2:?}"; shift 2 ;;
      --extra) extra="${2:?}"; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  [ -n "$addr" ] || die "--addr is required"
  if [ -n "$gid" ]; then [ -n "$alias" ] || die "--gid needs --alias"; else [ -n "$user" ] || die "--user or --gid is required"; fi
  if [ -f "$OLD_CLIENT_UNIT" ]; then warn "found upstream $OLD_CLIENT_UNIT; consider 'ssr.sh client migrate' instead"; fi
  read_password "$pf"
  download_verified stat_client
  write_client_env "$addr" "$user" "$gid" "$alias" "$PASS" "$extra"
  install_binary stat_client "$DL_FILE"
  write_client_unit
  start_client || die "client did not stay up; see the log above"
}

client_migrate() {
  [ -f "$OLD_CLIENT_UNIT" ] || die "no upstream client unit at $OLD_CLIENT_UNIT"
  local line
  line="$(grep -m1 '^ExecStart=' "$OLD_CLIENT_UNIT" || true)"
  [ -n "$line" ] || die "no ExecStart in $OLD_CLIENT_UNIT"
  split_words "${line#ExecStart=}"
  local addr="" user="" gid="" alias="" pass="" extra=() i=1
  while [ $i -lt ${#WORDS[@]} ]; do
    case "${WORDS[i]}" in
      -a|--addr) addr="${WORDS[i+1]:-}"; i=$((i+2)) ;;
      -u|--user) user="${WORDS[i+1]:-}"; i=$((i+2)) ;;
      -p|--pass) pass="${WORDS[i+1]:-}"; i=$((i+2)) ;;
      -g|--gid)  gid="${WORDS[i+1]:-}"; i=$((i+2)) ;;
      --alias)   alias="${WORDS[i+1]:-}"; i=$((i+2)) ;;
      --addr=*) addr="${WORDS[i]#*=}"; i=$((i+1)) ;;
      --user=*) user="${WORDS[i]#*=}"; i=$((i+1)) ;;
      --pass=*) pass="${WORDS[i]#*=}"; i=$((i+1)) ;;
      --gid=*)  gid="${WORDS[i]#*=}"; i=$((i+1)) ;;
      --alias=*) alias="${WORDS[i]#*=}"; i=$((i+1)) ;;
      *) extra+=("${WORDS[i]}"); i=$((i+1)) ;;
    esac
  done
  [ -n "$addr" ] && [ -n "$pass" ] || die "could not read -a/-p from $OLD_CLIENT_UNIT; use 'client install' instead"
  [ -n "$gid" ] || [ -n "$user" ] || die "could not read -u/-g from $OLD_CLIENT_UNIT"
  local extra_s="${extra[*]:-}"
  info "migrating client: addr=$addr ${gid:+gid=$gid alias=$alias}${user:+user=$user}${extra_s:+ extra=[$extra_s]}"

  download_verified stat_client
  local bk; bk="$(backup_dir)"
  cp -p "$OLD_CLIENT_UNIT" "$bk/"
  write_client_env "$addr" "$user" "$gid" "$alias" "$pass" "$extra_s"
  install_binary stat_client "$DL_FILE"
  write_client_unit
  systemctl disable --now stat_client.service >/dev/null 2>&1 || true
  if start_client; then
    mv -f "$OLD_CLIENT_UNIT" "$bk/stat_client.service.removed"
    systemctl daemon-reload
    info "migrated. Old unit saved in $bk. /opt/ServerStatus/client was left in place; delete it when you are happy."
    case "$addr" in
      http://127.0.0.1*|http://localhost*|http://\[::1\]*) ;;
      http://*|grpc://*) warn "this client still reports over plain text ($addr)";;
    esac
  else
    warn "new client failed; restoring the old service"
    systemctl disable --now "$CLIENT_UNIT" >/dev/null 2>&1 || true
    systemctl enable --now stat_client.service || true
    die "migration rolled back"
  fi
}

# ----------------------------------------------------------------------------- server

ensure_server_user() {
  if ! id "$SERVER_USER" >/dev/null 2>&1; then
    useradd --system --home-dir "$STATE_DIR" --no-create-home --shell /usr/sbin/nologin "$SERVER_USER"
  fi
}

write_new_server_conf() { # http grpc
  local http="$1" grpc="$2" admin_pass jwt
  admin_pass="$(gen_secret)"; jwt="$(gen_secret)$(gen_secret)"
  install -d -o root -g root -m 0755 "$CONF_DIR"
  cat >"$SERVER_CONF.tmp" <<EOF
# ServerStatus-Rust server config, generated by ssr.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ).
# Full reference: https://github.com/zdz/ServerStatus-Rust/blob/master/config.toml
# Listens on loopback only; publish it through a TLS reverse proxy (Caddy/nginx).
http_addr = "$http"
grpc_addr = "$grpc"
offline_threshold = 30
grpc_tls = 0
tls_dir = "$CONF_DIR/tls"
workspace = "/opt/serverstatus"

admin_user = "admin"
admin_pass = "$admin_pass"
jwt_secret = "$jwt"

notify_interval = 30
group_gc = 30

# Hosts are added below as [[hosts]] tables by 'ssr.sh server add-host NAME'.
# Groups (dynamic registration) use [[hosts_group]] tables, e.g.
# [[hosts_group]]
# gid = "g1"
# password = "<long random password>"
# location = "cn"
EOF
  chown root:"$SERVER_USER" "$SERVER_CONF.tmp"; chmod 0640 "$SERVER_CONF.tmp"
  mv -f "$SERVER_CONF.tmp" "$SERVER_CONF"
  info "new config $SERVER_CONF; admin user 'admin', password: $admin_pass"
}

lint_server_conf() { # warn about known-dangerous settings
  local c="$1"
  if grep -Eq '^[[:space:]]*(http_addr|grpc_addr)[[:space:]]*=[[:space:]]*"(0\.0\.0\.0|\[::\])' "$c"; then
    warn "$c listens on all interfaces; with grpc_tls = 0 and no TLS proxy, client passwords travel in clear text"
  fi
  if grep -Eq 'password[[:space:]]*=[[:space:]]*"(p[0-9]*|pp)"' "$c"; then
    warn "$c still contains upstream demo passwords (p1/p2/.../pp). Anyone can report or register with them. Remove or change them."
  fi
  if grep -Eq '^[[:space:]]*(jwt_secret|admin_pass)[[:space:]]*=[[:space:]]*""' "$c"; then
    warn "$c has an empty admin_pass/jwt_secret: a new random one is made on every restart and printed to the journal"
  fi
}

start_server() {
  systemctl daemon-reload
  systemctl enable --quiet "$SERVER_UNIT"
  systemctl restart "$SERVER_UNIT"
  if wait_active "$SERVER_UNIT"; then info "server running ($SERVER_UNIT)"
  else
    journalctl -u "$SERVER_UNIT" -n 30 --no-pager >&2 || true
    return 1
  fi
}

server_install() {
  local http="127.0.0.1:8080" grpc="127.0.0.1:9394"
  while [ $# -gt 0 ]; do
    case "$1" in
      --http) http="${2:?}"; shift 2 ;;
      --grpc) grpc="${2:?}"; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  [[ "$http" =~ ^[][0-9a-fA-F.:]+:[0-9]+$ && "$grpc" =~ ^[][0-9a-fA-F.:]+:[0-9]+$ ]] || die "--http/--grpc must be ADDR:PORT"
  if [ -f "$OLD_SERVER_UNIT" ]; then warn "found upstream $OLD_SERVER_UNIT; consider 'ssr.sh server migrate' instead"; fi
  download_verified stat_server
  ensure_server_user
  if [ -f "$SERVER_CONF" ]; then info "keeping existing $SERVER_CONF"; lint_server_conf "$SERVER_CONF"
  else write_new_server_conf "$http" "$grpc"; fi
  install_binary stat_server "$DL_FILE"
  write_server_unit
  start_server || die "server did not stay up; see the log above"
}

server_add_host() {
  local name="${1:-}" alias="" loc=""
  [ -n "$name" ] || die "usage: ssr.sh server add-host NAME [--alias A] [--location L]"
  shift
  while [ $# -gt 0 ]; do
    case "$1" in
      --alias) alias="${2:?}"; shift 2 ;;
      --location) loc="${2:?}"; shift 2 ;;
      *) die "unknown option: $1" ;;
    esac
  done
  check_name name "$name"
  [ -z "$alias" ] || [[ "$alias" =~ ^[^\"\\]{1,64}$ ]] || die "alias must not contain quotes or backslashes"
  [ -z "$loc" ] || [[ "$loc" =~ ^[^\"\\]{1,16}$ ]] || die "location must not contain quotes or backslashes"
  [ -f "$SERVER_CONF" ] || die "no $SERVER_CONF (run 'ssr.sh server install' first)"
  if grep -Eq "^[[:space:]]*hosts[[:space:]]*=" "$SERVER_CONF"; then
    die "$SERVER_CONF uses the inline 'hosts = [...]' form; add the host there by hand"
  fi
  if grep -Eq "name[[:space:]]*=[[:space:]]*\"$name\"" "$SERVER_CONF"; then die "host '$name' already exists"; fi
  local pass; pass="$(gen_secret)"
  cp -p "$SERVER_CONF" "$SERVER_CONF.bak"
  {
    printf '\n[[hosts]]\nname = "%s"\npassword = "%s"\n' "$name" "$pass"
    [ -z "$alias" ] || printf 'alias = "%s"\n' "$alias"
    [ -z "$loc" ] || printf 'location = "%s"\n' "$loc"
  } >>"$SERVER_CONF"
  if ! "$BIN_DIR/stat_server" -t -c "$SERVER_CONF" >/dev/null 2>&1; then
    mv -f "$SERVER_CONF.bak" "$SERVER_CONF"; die "config test failed; change reverted"
  fi
  systemctl restart "$SERVER_UNIT"
  wait_active "$SERVER_UNIT" || { mv -f "$SERVER_CONF.bak" "$SERVER_CONF"; systemctl restart "$SERVER_UNIT"; die "server failed after adding host; reverted"; }
  info "host '$name' added. Its password (shown once):"
  printf '%s\n' "$pass"
}

server_migrate() {
  [ -f "$OLD_SERVER_UNIT" ] || die "no upstream server unit at $OLD_SERVER_UNIT"
  local old="" c
  for c in "${OLD_SERVER_CONFS[@]}"; do [ -f "$c" ] && { old="$c"; break; }; done
  [ -n "$old" ] || die "no upstream config found in: ${OLD_SERVER_CONFS[*]}"
  [ ! -f "$SERVER_CONF" ] || die "$SERVER_CONF already exists; move it away first"
  download_verified stat_server
  ensure_server_user
  local bk; bk="$(backup_dir)"
  cp -p "$OLD_SERVER_UNIT" "$old" "$bk/"
  install -d -o root -g root -m 0755 "$CONF_DIR"
  install -o root -g "$SERVER_USER" -m 0640 "$old" "$SERVER_CONF"
  # relative paths in the old config were relative to /opt/ServerStatus
  local od; od="$(dirname "$old")"
  if grep -Eq '^[[:space:]]*grpc_tls[[:space:]]*=[[:space:]]*[12]' "$SERVER_CONF"; then
    local td; td="$(sed -nE 's/^[[:space:]]*tls_dir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$SERVER_CONF" | head -1)"; td="${td:-tls}"
    case "$td" in /*) ;; *) td="/opt/ServerStatus/$td"; [ -d "$td" ] || td="$od/${td##*/}";; esac
    if [ -d "$td" ]; then
      install -d -o root -g "$SERVER_USER" -m 0750 "$CONF_DIR/tls"
      cp -p "$td"/* "$CONF_DIR/tls/"; chown root:"$SERVER_USER" "$CONF_DIR/tls"/*; chmod 0640 "$CONF_DIR/tls"/*
      if grep -Eq '^[[:space:]]*tls_dir[[:space:]]*=' "$SERVER_CONF"; then
        sed -i -E "s|^([[:space:]]*tls_dir[[:space:]]*=[[:space:]]*).*|\1\"$CONF_DIR/tls\"|" "$SERVER_CONF"
      else
        printf '\ntls_dir = "%s"\n' "$CONF_DIR/tls" >>"$SERVER_CONF"
      fi
      info "copied TLS files from $td to $CONF_DIR/tls"
    else
      warn "grpc_tls is on but the TLS dir $td was not found; fix tls_dir in $SERVER_CONF"
    fi
  fi
  lint_server_conf "$SERVER_CONF"
  install_binary stat_server "$DL_FILE"
  write_server_unit
  systemctl disable --now stat_server.service >/dev/null 2>&1 || true
  if start_server; then
    mv -f "$OLD_SERVER_UNIT" "$bk/stat_server.service.removed"
    systemctl daemon-reload
    info "migrated. Backups in $bk. /opt/ServerStatus/server was left in place; delete it when you are happy."
  else
    warn "new server failed; restoring the old service"
    systemctl disable --now "$SERVER_UNIT" >/dev/null 2>&1 || true
    mv -f "$SERVER_CONF" "$bk/server.toml.failed"
    systemctl enable --now stat_server.service || true
    die "migration rolled back"
  fi
}

# ----------------------------------------------------------------------------- common

component_upgrade() { # client|server
  local comp="stat_$1" unit; [ "$1" = client ] && unit=$CLIENT_UNIT || unit=$SERVER_UNIT
  [ -f "$UNIT_DIR/$unit" ] || die "$unit is not installed (use '$1 install' or '$1 migrate')"
  if installed_matches "$comp"; then
    info "$comp already at $TAG"
    return 0
  fi
  download_verified "$comp"
  if [ "$1" = server ] && ! "$DL_FILE" -t -c "$SERVER_CONF" >"$WORK/conftest.log" 2>&1; then
    cat "$WORK/conftest.log" >&2
    die "new stat_server rejects $SERVER_CONF; not upgrading"
  fi
  install_binary "$comp" "$DL_FILE"
  if [ "$1" = client ]; then write_client_unit; else write_server_unit; fi
  if [ "$1" = client ]; then start_client; else start_server; fi || {
    warn "new version failed to start; rolling back"
    component_rollback "$1"
    die "upgrade rolled back"
  }
}

component_rollback() {
  local comp="stat_$1"
  [ -f "$BIN_DIR/$comp.prev" ] || die "no previous $comp binary to roll back to (ssr.sh keeps one only after an upgrade; a migrated upstream binary is not reused)"
  install -o root -g root -m 0755 "$BIN_DIR/$comp.prev" "$BIN_DIR/.$comp.new"
  mv -f "$BIN_DIR/.$comp.new" "$BIN_DIR/$comp"
  if [ -f "$BIN_DIR/$comp.prev.version" ]; then cp -p "$BIN_DIR/$comp.prev.version" "$BIN_DIR/$comp.version"; else rm -f "$BIN_DIR/$comp.version"; fi
  if [ "$1" = client ]; then start_client; else start_server; fi
  info "$comp rolled back to $(sha256sum "$BIN_DIR/$comp" | cut -c1-16)…"
}

component_uninstall() { # client|server [--purge]
  local comp="stat_$1" unit purge=0; [ "$1" = client ] && unit=$CLIENT_UNIT || unit=$SERVER_UNIT
  [ "${2:-}" = "--purge" ] && purge=1
  systemctl disable --now "$unit" >/dev/null 2>&1 || true
  rm -f "$UNIT_DIR/$unit"
  systemctl daemon-reload
  rm -f "$BIN_DIR/$comp" "$BIN_DIR/$comp.prev" "$BIN_DIR/$comp.version" "$BIN_DIR/$comp.prev.version"
  if [ $purge = 1 ]; then
    if [ "$1" = client ]; then rm -f "$CLIENT_ENV"; else rm -f "$SERVER_CONF" "$SERVER_CONF.bak"; rm -rf "$CONF_DIR/tls"; fi
    info "$1 removed, including its config"
  else
    info "$1 removed; config kept in $CONF_DIR (use --purge to delete it)"
  fi
}

show_status() {
  echo "repo: github.com/$SSR_REPO, arch $ARCH"
  local latest="?"
  if fetch "https://github.com/${SSR_REPO}/releases/latest/download/RELEASE" "$WORK/L" 2>/dev/null; then
    latest="$(sed -n 's/^tag=//p' "$WORK/L" | head -1)"
  fi
  echo "latest release: $latest"
  local c u v
  for c in client server; do
    [ "$c" = client ] && u=$CLIENT_UNIT || u=$SERVER_UNIT
    if [ -f "$BIN_DIR/stat_$c" ]; then
      v="$(cat "$BIN_DIR/stat_$c.version" 2>/dev/null || echo '?')"
      printf '%-7s %-24s %-10s %s\n' "$c" "$v" "$(systemctl is-active "$u" 2>/dev/null || true)" \
        "$( [ "$v" = "$latest" ] && echo up-to-date || echo "upgrade: ssr.sh $c upgrade")"
    fi
  done
  [ ! -f "$OLD_CLIENT_UNIT" ] || echo "upstream client unit still present: $OLD_CLIENT_UNIT (ssr.sh client migrate)"
  [ ! -f "$OLD_SERVER_UNIT" ] || echo "upstream server unit still present: $OLD_SERVER_UNIT (ssr.sh server migrate)"
  return 0
}

list_releases() {
  mkwork
  fetch "https://api.github.com/repos/${SSR_REPO}/releases?per_page=15" "$WORK/rel.json" || die "cannot list releases"
  grep -o '"tag_name": *"[^"]*"' "$WORK/rel.json" | sed 's/.*"\([^"]*\)"$/\1/'
}

# ----------------------------------------------------------------------------- main

main() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --version) SSR_VERSION="${2:?--version needs a tag or 'latest'}"; shift 2 ;;
      --version=*) SSR_VERSION="${1#*=}"; shift ;;
      *) break ;;
    esac
  done
  local cmd="${1:-help}"; shift || true
  mkwork
  case "$cmd" in
    help|-h|--help) usage; return 0 ;;
    releases) check_repo; list_releases; return 0 ;;
  esac
  need_root; need_systemd; detect_arch; check_repo
  case "$cmd" in
    status) show_status ;;
    client|server)
      local sub="${1:-}"; shift || true
      case "$cmd:$sub" in
        client:install) client_install "$@" ;;
        client:migrate) client_migrate ;;
        server:install) server_install "$@" ;;
        server:migrate) server_migrate ;;
        server:add-host) server_add_host "$@" ;;
        *:upgrade) component_upgrade "$cmd" ;;
        *:rollback) component_rollback "$cmd" ;;
        *:uninstall) component_uninstall "$cmd" "${1:-}" ;;
        *) usage; return 1 ;;
      esac ;;
    *) usage; return 1 ;;
  esac
}

main "$@"
