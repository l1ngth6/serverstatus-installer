#!/usr/bin/env bash
# ssr.sh：ServerStatus-Rust（stat_server / stat_client）加固安装与管理脚本。
#
# 与上游 scripts/status.sh 的区别：
#   * 默认安装 SSR_REPO 的最新 Release，也可用 --version 指定。只走 HTTPS 并校验证书；
#     每个二进制都要与该 Release 的 SHA256SUMS 一致，SHA256SUMS 始终直接从 github.com 获取
#     （SSR_MIRROR 镜像无法替换二进制）。机器上有已登录的 gh 时，还会校验 GitHub 构建证明。
#   * 只在私有的 mktemp 目录里工作，不信任 /tmp 里已有的文件。
#   * 服务不以 root 运行（client：DynamicUser；server：系统用户 serverstatus），并启用 systemd 沙箱。
#   * 密钥只存放在 root 可读的文件里（/etc/serverstatus/client.env 0600、server.toml 0640），
#     不写进 unit 文件，也不出现在命令行参数里。
#   * 新建的服务端配置没有演示主机和分组，admin 密码和 JWT 密钥随机生成，默认只监听 127.0.0.1。
#   * 原子替换二进制，并保留上一版本用于回滚。
#
# 用法见 `ssr.sh help`；不带参数在终端中运行时打开交互菜单。

set -Eeuo pipefail
umask 077
shopt -s inherit_errexit 2>/dev/null || true

SSR_SCRIPT_VERSION=2026.12.16

# 存放二进制 Release 的仓库（由该仓库的 .github/workflows/build.yml 构建）
SSR_REPO="${SSR_REPO:-l1ngth6/serverstatus-installer}"
# 要安装的版本："latest" 或具体 tag（如 v1.8.2-255ff33），也可用 --version 指定
SSR_VERSION="${SSR_VERSION:-latest}"
# 用 gh 校验构建证明：auto（装了 gh 且已登录时校验）、1（必须校验）、0（不校验）
SSR_ATTEST="${SSR_ATTEST:-auto}"
SSR_MIRROR="${SSR_MIRROR:-}"
SSR_BRANCH="${SSR_BRANCH:-main}"
ASSUME_YES="${SSR_YES:-0}"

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

# 上游 status.sh / one-touch.sh 的安装位置（用于 migrate）
OLD_CLIENT_UNIT="$UNIT_DIR/stat_client.service"
OLD_SERVER_UNIT="$UNIT_DIR/stat_server.service"
OLD_SERVER_CONFS=(/opt/ServerStatus/server/config.toml /opt/ServerStatus/config.toml)

C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'; C_BLD=$'\033[1m'; C_OFF=$'\033[0m'
[ -t 2 ] || { C_RED=; C_GRN=; C_YEL=; C_BLD=; C_OFF=; }
info() { printf '%s[信息]%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
warn() { printf '%s[警告]%s %s\n' "$C_YEL" "$C_OFF" "$*" >&2; }
die()  { printf '%s[错误]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }
trap 'die "第 $LINENO 行执行失败：$BASH_COMMAND"' ERR

SELF=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SELF="$(readlink -f -- "${BASH_SOURCE[0]}")"
fi
ORIG_ARGS=()

WORK=""
DL_FILE=""
cleanup() { if [ -n "$WORK" ]; then rm -rf -- "$WORK"; fi; }
trap cleanup EXIT

usage() {
  cat <<EOF
ssr.sh $SSR_SCRIPT_VERSION：ServerStatus-Rust 安装与管理（二进制来自 github.com/$SSR_REPO）

用法：ssr.sh [-y] [--version TAG] <命令> [参数]
在终端中不带参数运行，会打开交互菜单。缺少的参数会逐项询问。

常用
  ssr.sh                        打开交互菜单
  ssr.sh status                 查看安装状态、服务状态、是否有新版本
  ssr.sh upgrade                升级已安装的组件（默认升到最新版）
  ssr.sh restart                重启已安装的服务
  ssr.sh logs [-n 行数]         查看日志（不带 -n 时持续跟踪，Ctrl-C 退出）

客户端
  client install  [--addr URL] [--user 名字 | --gid 分组 --alias 别名]
                  [--pass-file 文件|-] [--extra "stat_client 参数"]
                                安装客户端。密码可交互输入、--pass-file 文件、
                                --pass-file -（从标准输入读）或环境变量 SSR_PASS
  client migrate                接管上游 status.sh 安装的客户端（沿用原地址和密码）
  client reconfig [同 install 的参数]
                                修改客户端配置，只改给出的项；不带参数时逐项询问
  client test                   测试当前配置能否通过服务端认证
  client upgrade | rollback | restart | start | stop | logs | uninstall [--purge]

服务端
  server install [--http 地址:端口] [--grpc 地址:端口]
                                安装服务端（默认只监听 127.0.0.1，请放在 TLS 反代之后）
  server migrate                接管上游 status.sh 安装的服务端（沿用原配置）
  server add-host [名字] [--alias 别名] [--location 位置]
                                新增一台主机，并打印它的密码（只显示一次）
  server hosts                  列出主机和分组（不显示密码）
  server remove-host 名字       删除用 add-host 添加的主机
  server edit                   用编辑器修改配置，保存前自动检查，失败自动还原
  server show-admin             显示管理后台的账号和密码
  server upgrade | rollback | restart | start | stop | logs | uninstall [--purge]

其他
  upgrade | rollback | restart | start | stop | logs | uninstall
                                不写 client/server 时，作用于本机已安装的组件
  releases                      列出可安装的版本
  version                       显示脚本版本和已安装的版本
  self-update                   从仓库更新 ssr.sh 本身
  help                          显示本帮助

全局选项（可放在任意位置）
  -y, --yes                     跳过确认（用于批量、非交互操作）
  --version TAG                 安装或升级到指定版本，默认 latest

环境变量
  SSR_VERSION   同 --version
  SSR_MIRROR    二进制下载镜像前缀（须为 https://），校验和仍直接从 github.com 获取
  SSR_ATTEST    auto | 1 | 0：是否用 gh 校验构建证明（默认 auto）
  SSR_PASS      客户端密码（不会通过 sudo 传递，建议用 --pass-file -）

权限：help、version、releases、status 普通用户即可运行；其他命令需要 root，
普通用户运行时脚本会自动用 sudo 重新执行自己。
EOF
}

# ----------------------------------------------------------------------------- 交互

TTY_STATE=""
tty_ok() {
  if [ -z "$TTY_STATE" ]; then
    if [ "${SSR_NO_TTY:-0}" != 1 ] && (: </dev/tty) 2>/dev/null; then TTY_STATE=1; else TTY_STATE=0; fi
  fi
  [ "$TTY_STATE" = 1 ]
}

# shellcheck disable=SC2059 # 格式串都来自本脚本
tty_print() { printf "$@" >/dev/tty; }

ask() { # $1 提示, $2 默认值 -> ANSWER
  local p="$1" d="${2:-}"
  tty_ok || die "缺少参数：$p（非交互环境请用命令行参数提供，见 ssr.sh help）"
  if [ -n "$d" ]; then tty_print '%s [%s]: ' "$p" "$d"; else tty_print '%s: ' "$p"; fi
  IFS= read -r ANSWER </dev/tty || ANSWER=""
  [ -n "$ANSWER" ] || ANSWER="$d"
}

ask_required() { # $1 提示, $2 默认值
  while :; do
    ask "$1" "${2:-}"
    [ -n "$ANSWER" ] && return 0
    tty_print '不能为空\n'
  done
}

ask_secret() { # $1 提示, $2=optional 时允许留空 -> ANSWER（输入两次确认）
  local a b
  tty_ok || die "缺少参数：$1（非交互环境请用 --pass-file 提供）"
  while :; do
    tty_print '%s: ' "$1"; IFS= read -rs a </dev/tty || a=""; tty_print '\n'
    if [ -z "$a" ]; then
      if [ "${2:-}" = optional ]; then ANSWER=""; return 0; fi
      tty_print '不能为空\n'; continue
    fi
    tty_print '再输入一次: '; IFS= read -rs b </dev/tty || b=""; tty_print '\n'
    [ "$a" = "$b" ] && break
    tty_print '两次输入不一致，请重新输入\n'
  done
  ANSWER="$a"
}

confirm() { # $1 问题, $2 默认 y|n。-y 时直接同意
  local q="$1" d="${2:-n}" a hint="[y/N]"
  [ "$ASSUME_YES" = 1 ] && return 0
  tty_ok || die "需要确认「$q」，非交互环境请加 -y"
  [ "$d" = y ] && hint="[Y/n]"
  while :; do
    tty_print '%s %s ' "$q" "$hint"
    IFS= read -r a </dev/tty || a=""
    a="${a:-$d}"
    case "$a" in y|Y|yes|YES|是) return 0 ;; n|N|no|NO|否) return 1 ;; esac
  done
}

choose() { # $1 提示, 其余为选项 -> CHOICE（从 1 开始）
  local p="$1" i=1 o; shift
  tty_ok || die "缺少选择：$p"
  for o in "$@"; do tty_print '  %d) %s\n' "$i" "$o"; i=$((i + 1)); done
  while :; do
    ask "$p" 1
    if [[ "$ANSWER" =~ ^[0-9]+$ ]] && [ "$ANSWER" -ge 1 ] && [ "$ANSWER" -le $# ]; then CHOICE="$ANSWER"; return 0; fi
  done
}

# ----------------------------------------------------------------------------- 权限

# 以 root 运行；否则（脚本是普通文件时）通过 sudo 重新执行自己，并带上 SSR_* 设置。
ensure_root() {
  [ "$(id -u)" -eq 0 ] && return 0
  if [ -z "$SELF" ]; then
    die "此操作需要 root。脚本是通过管道运行的，无法自动 sudo。请先下载再运行：
  curl --proto '=https' -fsSLo ssr.sh https://raw.githubusercontent.com/$SSR_REPO/$SSR_BRANCH/ssr.sh
  sudo bash ssr.sh ${ORIG_ARGS[*]:-}"
  fi
  command -v sudo >/dev/null || die "此操作需要 root，但系统没有 sudo。请切换到 root 后运行：su - -c 'bash $SELF ${ORIG_ARGS[*]:-}'"
  if [ -n "${SSR_PASS:-}" ]; then
    die "SSR_PASS 不会通过 sudo 传递（否则密码会出现在进程列表中）。请改用：printf '%s\\n' \"\$SSR_PASS\" | bash $SELF ... --pass-file -"
  fi
  info "此操作需要 root 权限，正在用 sudo 重新运行……"
  if ! sudo -v; then
    die "sudo 验证失败：用户 $(id -un) 可能没有 sudo 权限，或需要输入密码但当前没有终端（ssh 请加 -t）。
请用 root 运行，或让管理员执行：usermod -aG sudo $(id -un)"
  fi
  local envs=() v
  for v in SSR_REPO SSR_VERSION SSR_ATTEST SSR_MIRROR SSR_BRANCH SSR_YES SSR_NO_TTY EDITOR VISUAL; do
    if [ -n "${!v:-}" ]; then envs+=("$v=${!v}"); fi
  done
  exec sudo env "${envs[@]}" bash "$SELF" "${ORIG_ARGS[@]}"
}

# ----------------------------------------------------------------------------- 通用

need_systemd() {
  command -v systemctl >/dev/null && [ -d /run/systemd/system ] || die "需要 systemd"
}

check_repo() {
  [[ "$SSR_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$SSR_REPO" != CHANGE_ME/* ]] \
    || die "请在 ssr.sh 开头设置 SSR_REPO（owner/repo）"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) ARCH=x86_64 ;;
    aarch64|arm64|armv8l|armv8b|aarch64_be) ARCH=aarch64 ;;
    *) die "不支持的架构：$(uname -m)" ;;
  esac
}

mkwork() { [ -n "$WORK" ] || WORK="$(mktemp -d /tmp/ssr.XXXXXXXX)"; }

fetch() { # $1 url, $2 输出文件
  local url="$1" out="$2"
  [[ "$url" == https://* ]] || die "拒绝非 HTTPS 地址：$url"
  if command -v curl >/dev/null; then
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 -o "$out" "$url"
  elif command -v wget >/dev/null; then
    wget --https-only -q --tries=3 --timeout=30 -O "$out" "$url"
  else
    die "需要 curl 或 wget（apt install curl ca-certificates）"
  fi
}

valid_tag() { [[ "$1" =~ ^v[0-9A-Za-z._+-]{1,64}$ ]]; }

# 把 SSR_VERSION 解析为具体 tag（TAG），并载入该版本的校验和（SUMS）。每次运行只做一次。
TAG=""; SUMS=""; UPSTREAM=""
resolve_release() {
  [ -z "$TAG" ] || return 0
  mkwork
  local base="https://github.com/${SSR_REPO}/releases" patches
  if [ "$SSR_VERSION" = latest ]; then
    fetch "$base/latest/download/RELEASE" "$WORK/RELEASE" || die "无法获取 $SSR_REPO 的最新版本"
    TAG="$(sed -n 's/^tag=//p' "$WORK/RELEASE" | head -1)"
  else
    TAG="$SSR_VERSION"
  fi
  valid_tag "$TAG" || die "版本号格式不对：'$TAG'"
  # 校验和始终直接从 github.com 获取，不走 SSR_MIRROR
  fetch "$base/download/$TAG/SHA256SUMS" "$WORK/SHA256SUMS" || die "$SSR_REPO 中没有版本 $TAG（ssr.sh releases 可查看可用版本）"
  fetch "$base/download/$TAG/RELEASE" "$WORK/RELEASE" 2>/dev/null || : >"$WORK/RELEASE"
  UPSTREAM="$(sed -n 's/^upstream=//p' "$WORK/RELEASE" | head -1)"
  patches="$(sed -n 's/^patches=//p' "$WORK/RELEASE" | head -1)"
  SUMS="$WORK/SHA256SUMS"
  info "版本 $TAG${UPSTREAM:+（上游 ${UPSTREAM:0:12}${patches:+，构建补丁：$patches}）}"
}

sha_in_sums() { # $1 组件, $2 SHA256SUMS 文件
  awk -v n="$1-${ARCH}-unknown-linux-musl" '$2 == n || $2 == "*" n { print $1 }' "$2" | head -1
}

expected_sha() { # $1 = stat_client | stat_server
  resolve_release
  local v
  v="$(sha_in_sums "$1" "$SUMS")"
  [[ "$v" =~ ^[0-9a-f]{64}$ ]] || die "版本 $TAG 中没有 $1/$ARCH 的 SHA-256"
  printf '%s' "$v"
}

verify_attestation() { # $1 文件
  [ "$SSR_ATTEST" = 0 ] && return 0
  if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
    gh attestation verify "$1" --repo "$SSR_REPO" --signer-workflow "$SSR_REPO/.github/workflows/build.yml" >/dev/null \
      || die "构建证明校验失败：$1"
    info "构建证明校验通过（$SSR_REPO build.yml）"
  elif [ "$SSR_ATTEST" = 1 ]; then
    die "SSR_ATTEST=1，但没有找到已登录的 gh"
  fi
}

download_verified() { # $1 组件 -> DL_FILE 为校验通过的文件
  local comp="$1" sha url out
  resolve_release
  sha="$(expected_sha "$comp")"
  out="$WORK/$comp"
  case "$SSR_MIRROR" in ""|https://*) ;; *) die "SSR_MIRROR 必须以 https:// 开头" ;; esac
  url="${SSR_MIRROR}https://github.com/${SSR_REPO}/releases/download/${TAG}/${comp}-${ARCH}-unknown-linux-musl"
  info "下载 $comp（$ARCH）$TAG"
  fetch "$url" "$out" || die "下载失败：$url"
  printf '%s  %s\n' "$sha" "$out" | sha256sum -c --status - \
    || die "$comp 的 SHA-256 不匹配：实际 $(sha256sum "$out" | cut -d' ' -f1)，应为 $sha"
  info "SHA-256 校验通过：$sha"
  verify_attestation "$out"
  chmod 0700 "$out" # 仍在 root 私有的临时目录里；便于安装前先用 -t 检查配置
  DL_FILE="$out"
}

installed_matches() { # $1 组件：已安装的二进制是否就是版本 TAG 的那个？
  local f="$BIN_DIR/$1" want
  resolve_release
  want="$(expected_sha "$1")"
  [ -f "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$want" ]
}

install_binary() { # $1 组件, $2 已校验的文件
  local comp="$1" src="$2" dst="$BIN_DIR/$1"
  install -d -o root -g root -m 0755 /opt/serverstatus "$BIN_DIR"
  install -o root -g root -m 0755 "$src" "$BIN_DIR/.$comp.new"
  if [ -f "$dst" ]; then cp -p "$dst" "$BIN_DIR/$comp.prev"; fi
  if [ -f "$BIN_DIR/$comp.version" ]; then cp -p "$BIN_DIR/$comp.version" "$BIN_DIR/$comp.prev.version"; fi
  mv -f "$BIN_DIR/.$comp.new" "$dst"
  printf '%s\n' "$TAG" >"$BIN_DIR/$comp.version"; chmod 0644 "$BIN_DIR/$comp.version"
}

# 能放进 systemd EnvironmentFile 单引号里的值
check_env_value() { # $1 名称, $2 值
  [ -n "$2" ] || die "$1 不能为空"
  case "$2" in *"'"*|*\\*|*$'\n'*|*$'\r'*) die "$1 不能包含单引号、反斜杠或换行，请修改" ;; esac
}

check_name() { # 主机名、gid 等写进 TOML 字符串的值
  [[ "$2" =~ ^[A-Za-z0-9._@:-]{1,64}$ ]] || die "$1 只能包含字母、数字和 ._@:-（1–64 个字符）：'$2'"
}

gen_secret() { head -c 18 /dev/urandom | base64 | tr '+/' '-_'; }

unit_active() { systemctl is-active --quiet "$1"; }

wait_active() { # $1 unit
  local i
  for i in 1 2 3 4 5 6 7 8; do
    sleep 1
    if unit_active "$1"; then
      # 几秒后仍在运行，说明没有启动即崩溃
      sleep 2; unit_active "$1" && return 0
    fi
  done
  return 1
}

backup_dir() {
  local d
  d="$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S)"
  install -d -m 0700 "$BACKUP_ROOT" "$d"
  printf '%s' "$d"
}

state_zh() {
  case "$1" in
    active) echo "运行中" ;; inactive) echo "已停止" ;; failed) echo "失败" ;;
    activating) echo "启动中" ;; deactivating) echo "停止中" ;; *) echo "${1:-未知}" ;;
  esac
}

comp_unit() { if [ "$1" = client ]; then echo "$CLIENT_UNIT"; else echo "$SERVER_UNIT"; fi; }

is_installed() { [ -f "$UNIT_DIR/$(comp_unit "$1")" ]; }

need_installed() { is_installed "$1" || die "$1 尚未安装（ssr.sh $1 install 或 ssr.sh $1 migrate）"; }

# 把 systemd ExecStart= 命令行拆成单词，支持 "双引号" 和 '单引号'。不用 eval，不做通配。
split_words() { # $1 字符串 -> WORDS 数组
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
  [ -z "$q" ] || die "ExecStart 中的引号不配对"
  if [ "$have" = 1 ]; then WORDS+=("$w"); fi
  return 0
}

# ----------------------------------------------------------------------------- unit 文件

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

start_unit() { # $1 client|server
  local unit lines=20; unit="$(comp_unit "$1")"; [ "$1" = client ] || lines=30
  systemctl daemon-reload
  systemctl enable --quiet "$unit"
  systemctl restart "$unit"
  if wait_active "$unit"; then info "$1 已启动（$unit）"
  else
    journalctl -u "$unit" -n "$lines" --no-pager >&2 || true
    return 1
  fi
}

# ----------------------------------------------------------------------------- 客户端

validate_addr() { # $1 地址；返回 0 表示可用。明文且非本机时给出警告
  case "$1" in
    https://*|grpcs://*) ;;
    http://127.0.0.1[:/]*|http://localhost[:/]*|http://\[::1\][:/]*|grpc://127.0.0.1[:/]*|grpc://localhost[:/]*) ;;
    http://*|grpc://*) warn "地址使用明文（$1），密码会以明文传输。建议用 https:// 或 grpcs://" ;;
    *) warn "地址必须以 https://、grpcs://、http:// 或 grpc:// 开头：$1"; return 1 ;;
  esac
  case "$1" in
    http*://*/report) ;;
    http*://*) warn "HTTP 上报地址一般以 /report 结尾，例如 https://status.example.com/report" ;;
  esac
  return 0
}

write_client_env() { # addr user gid alias pass extra
  local addr="$1" user="$2" gid="$3" alias="$4" pass="$5" extra="$6"
  check_env_value 地址 "$addr"
  check_env_value 密码 "$pass"
  install -d -o root -g root -m 0755 "$CONF_DIR"
  {
    echo "# ServerStatus-Rust client settings, read by systemd (root only). Managed by ssr.sh."
    echo "SSR_ADDR='$addr'"
    if [ -n "$gid" ]; then
      check_env_value 分组 "$gid"; check_env_value 别名 "$alias"
      echo "SSR_GID='$gid'"
      echo "SSR_ALIAS='$alias'"
    else
      check_env_value 用户名 "$user"
      echo "SSR_USER='$user'"
    fi
    echo "SSR_PASS='$pass'"
    if [ -n "$extra" ]; then check_env_value "额外参数" "$extra"; fi
    echo "SSR_EXTRA_ARGS='$extra'"
  } >"$CLIENT_ENV.tmp"
  chown root:root "$CLIENT_ENV.tmp"; chmod 0600 "$CLIENT_ENV.tmp"
  mv -f "$CLIENT_ENV.tmp" "$CLIENT_ENV"
}

load_client_env() { # -> E_ADDR E_USER E_GID E_ALIAS E_PASS E_EXTRA
  [ -f "$CLIENT_ENV" ] || die "没有 $CLIENT_ENV"
  local k
  for k in ADDR USER GID ALIAS PASS EXTRA_ARGS; do
    printf -v "E_${k%_ARGS}" '%s' "$(sed -n "s/^SSR_$k='\\(.*\\)'\$/\\1/p" "$CLIENT_ENV" | head -1)"
  done
}

read_password() { # $1 密码文件或 "" -> PASS
  local pf="$1"
  if [ -n "$pf" ]; then
    if [ "$pf" = "-" ]; then IFS= read -r PASS || true
    else [ -r "$pf" ] || die "无法读取 $pf"; IFS= read -r PASS <"$pf" || true; fi
  elif [ -n "${SSR_PASS:-}" ]; then
    PASS="$SSR_PASS"
  else
    ask_secret "客户端密码（输入时不显示）"; PASS="$ANSWER"
  fi
  [ -n "$PASS" ] || die "密码为空"
}

# 用服务端的 /report 测试地址和账号密码：发送一个 text/plain 请求，
# 认证通过时服务端返回 415（不会写入任何数据），认证失败返回 401。
probe_report() { # addr user gid pass；返回 0 表示通过（或无法测试）
  local addr="$1" user="$2" gid="$3" pass="$4" mode=single code
  case "$addr" in grpc*://*) info "gRPC 地址无法预先测试，跳过连接测试"; return 0 ;; esac
  command -v curl >/dev/null || { warn "没有 curl，跳过连接测试"; return 0; }
  if [ -n "$gid" ]; then mode=group; user="$gid"; fi
  mkwork
  code="$(printf 'user = "%s:%s"\n' "${user//\"/\\\"}" "${pass//\"/\\\"}" \
    | curl -sS -o /dev/null -w '%{http_code}' --proto '=http,https' --connect-timeout 8 --max-time 12 -K - \
        -X POST -H 'Content-Type: text/plain' -H "ssr-auth: $mode" --data-binary x -- "$addr" 2>"$WORK/probe.err")" || true
  case "$code" in
    415) info "连接测试通过：$addr 接受了 ${gid:+分组 }$user 的密码"; return 0 ;;
    401) warn "连接测试失败：服务端拒绝了 ${gid:+分组 }$user 的用户名或密码（HTTP 401）" ;;
    404) warn "连接测试失败：$addr 返回 404，地址路径可能不对（一般以 /report 结尾）" ;;
    000|"") warn "连接测试失败：无法连接 $addr（$(tr '\n' ' ' <"$WORK/probe.err" | cut -c1-160)）" ;;
    *) warn "连接测试失败：$addr 返回 HTTP $code" ;;
  esac
  return 1
}

# 解析客户端参数到 O_*；O_SET_* 标记给出了哪些
parse_client_opts() {
  O_ADDR=""; O_USER=""; O_GID=""; O_ALIAS=""; O_PF=""; O_EXTRA=""
  O_SET_ADDR=0; O_SET_USER=0; O_SET_GID=0; O_SET_ALIAS=0; O_SET_PF=0; O_SET_EXTRA=0
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || die "$1 后面缺少值"
    case "$1" in
      --addr|-a) O_ADDR="$2"; O_SET_ADDR=1 ;;
      --user|-u) O_USER="$2"; O_SET_USER=1 ;;
      --gid|-g) O_GID="$2"; O_SET_GID=1 ;;
      --alias) O_ALIAS="$2"; O_SET_ALIAS=1 ;;
      --pass-file|-p) O_PF="$2"; O_SET_PF=1 ;;
      --extra) O_EXTRA="$2"; O_SET_EXTRA=1 ;;
      *) die "未知参数：$1（见 ssr.sh help）" ;;
    esac
    shift 2
  done
  if [ "$O_SET_USER" = 1 ] && [ "$O_SET_GID" = 1 ]; then die "--user 和 --gid 只能二选一"; fi
  return 0
}

ask_addr() { # $1 默认值 -> ANSWER
  while :; do
    ask_required "服务端上报地址（如 https://status.example.com/report）" "${1:-}"
    validate_addr "$ANSWER" && return 0
  done
}

ask_identity() { # $1 当前模式 user|group, $2 当前名字, $3 当前别名 -> I_USER I_GID I_ALIAS
  local def=1 dn=""; [ "$1" = group ] && def=2
  tty_print '认证方式：\n'
  tty_print '  1) 主机：服务端 [[hosts]] 里的名字和密码（ssr.sh server add-host 生成）\n'
  tty_print '  2) 分组：服务端 [[hosts_group]] 的 gid 和密码，主机用别名自动注册\n'
  while :; do ask "请选择" "$def"; if [ "$ANSWER" = 1 ] || [ "$ANSWER" = 2 ]; then break; fi; done
  I_USER=""; I_GID=""; I_ALIAS=""
  if [ "$ANSWER" = 1 ]; then
    if [ "$1" = user ]; then dn="$2"; fi
    ask_required "主机名（--user）" "$dn"; I_USER="$ANSWER"
  else
    if [ "$1" = group ]; then dn="$2"; fi
    ask_required "分组 gid（--gid）" "$dn"; I_GID="$ANSWER"
    ask_required "本机别名（--alias）" "${3:-$(hostname -s 2>/dev/null || true)}"; I_ALIAS="$ANSWER"
  fi
}

print_client_summary() { # addr user gid alias extra
  tty_print '\n%s即将写入的客户端配置%s\n' "$C_BLD" "$C_OFF"
  tty_print '  上报地址：%s\n' "$1"
  if [ -n "$3" ]; then tty_print '  分组：%s，别名：%s\n' "$3" "$4"; else tty_print '  主机名：%s\n' "$2"; fi
  tty_print '  密码：（已隐藏）\n'
  tty_print '  额外参数：%s\n\n' "${5:-无}"
}

client_install() {
  parse_client_opts "$@"
  local addr="$O_ADDR" user="$O_USER" gid="$O_GID" alias="$O_ALIAS" extra="$O_EXTRA" asked=0 missing=()
  [ -n "$addr" ] || missing+=("--addr URL")
  [ -n "$user" ] || [ -n "$gid" ] || missing+=("--user 名字（或 --gid 分组 --alias 别名）")
  if [ -n "$gid" ] && [ -z "$alias" ]; then missing+=("--alias 别名"); fi
  [ "$O_SET_PF" = 1 ] || [ -n "${SSR_PASS:-}" ] || missing+=("--pass-file 文件|-（或 SSR_PASS）")
  if [ ${#missing[@]} -gt 0 ] && ! tty_ok; then die "缺少参数：${missing[*]}"; fi
  if [ -f "$OLD_CLIENT_UNIT" ]; then
    warn "检测到上游安装的 $OLD_CLIENT_UNIT"
    if tty_ok && [ "$ASSUME_YES" != 1 ] && confirm "改为迁移它（沿用原地址和密码）？" y; then client_migrate; return; fi
  fi

  if [ -z "$addr" ]; then ask_addr ""; addr="$ANSWER"; asked=1
  else validate_addr "$addr" || die "地址格式不对"; fi
  if [ -z "$user" ] && [ -z "$gid" ]; then
    ask_identity user "" ""; user="$I_USER"; gid="$I_GID"; alias="$I_ALIAS"; asked=1
  elif [ -n "$gid" ] && [ -z "$alias" ]; then
    ask_required "本机别名（--alias）" "$(hostname -s 2>/dev/null || true)"; alias="$ANSWER"; asked=1
  fi
  if [ "$O_SET_PF" = 0 ] && [ -z "${SSR_PASS:-}" ]; then asked=1; fi
  read_password "$O_PF"
  if [ "$asked" = 1 ] && [ "$O_SET_EXTRA" = 0 ]; then
    ask "额外的 stat_client 参数（如 -n --vnstat-mr 1，回车跳过）" ""; extra="$ANSWER"
  fi
  if [ "$asked" = 1 ]; then
    print_client_summary "$addr" "$user" "$gid" "$alias" "$extra"
    confirm "确认安装？" y || die "已取消"
  fi
  if ! probe_report "$addr" "$user" "$gid" "$PASS"; then
    confirm "连接测试没有通过，仍然继续安装？" n || die "已取消，没有做任何修改"
  fi

  download_verified stat_client
  write_client_env "$addr" "$user" "$gid" "$alias" "$PASS" "$extra"
  install_binary stat_client "$DL_FILE"
  write_client_unit
  start_unit client || die "客户端没能保持运行，请看上面的日志"
}

client_migrate() {
  [ -f "$OLD_CLIENT_UNIT" ] || die "没有找到上游客户端 unit：$OLD_CLIENT_UNIT"
  local line
  line="$(grep -m1 '^ExecStart=' "$OLD_CLIENT_UNIT" || true)"
  [ -n "$line" ] || die "$OLD_CLIENT_UNIT 里没有 ExecStart"
  split_words "${line#ExecStart=}"
  local addr="" user="" gid="" alias="" pass="" xwords=() i=1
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
      *) xwords+=("${WORDS[i]}"); i=$((i+1)) ;;
    esac
  done
  [ -n "$addr" ] && [ -n "$pass" ] || die "无法从 $OLD_CLIENT_UNIT 读出 -a/-p，请改用 client install"
  [ -n "$gid" ] || [ -n "$user" ] || die "无法从 $OLD_CLIENT_UNIT 读出 -u/-g"
  local extra_s="${xwords[*]:-}"
  info "迁移客户端：地址 $addr，${gid:+分组 $gid 别名 $alias}${user:+主机 $user}${extra_s:+，额外参数 [$extra_s]}"
  if ! probe_report "$addr" "$user" "$gid" "$pass"; then
    confirm "连接测试没有通过（旧客户端可能本来就连不上），仍然迁移？" n || die "已取消，没有做任何修改"
  fi

  download_verified stat_client
  local bk; bk="$(backup_dir)"
  cp -p "$OLD_CLIENT_UNIT" "$bk/"
  write_client_env "$addr" "$user" "$gid" "$alias" "$pass" "$extra_s"
  install_binary stat_client "$DL_FILE"
  write_client_unit
  systemctl disable --now stat_client.service >/dev/null 2>&1 || true
  if start_unit client; then
    mv -f "$OLD_CLIENT_UNIT" "$bk/stat_client.service.removed"
    systemctl daemon-reload
    info "迁移完成。旧 unit 备份在 $bk。/opt/ServerStatus/client 保持原样，确认无误后可手动删除。"
    case "$addr" in
      http://127.0.0.1*|http://localhost*|http://\[::1\]*) ;;
      http://*|grpc://*) warn "这个客户端仍在用明文上报（$addr）。服务端配好 TLS 后可执行：ssr.sh client reconfig --addr https://.../report" ;;
    esac
  else
    warn "新客户端启动失败，正在恢复旧服务"
    systemctl disable --now "$CLIENT_UNIT" >/dev/null 2>&1 || true
    systemctl enable --now stat_client.service || true
    die "迁移已回退"
  fi
}

client_reconfig() {
  need_installed client
  parse_client_opts "$@"
  load_client_env
  local addr="$E_ADDR" user="$E_USER" gid="$E_GID" alias="$E_ALIAS" pass="$E_PASS" extra="$E_EXTRA" interactive=0 mode=user
  if [ $# -eq 0 ]; then
    tty_ok || die "没有给出要修改的项（--addr/--user/--gid/--alias/--pass-file/--extra）"
    interactive=1
    tty_print '直接回车保留当前值。\n'
    ask_addr "$addr"; addr="$ANSWER"
    if [ -n "$gid" ]; then mode=group; fi
    ask_identity "$mode" "${gid:-$user}" "$alias"
    user="$I_USER"; gid="$I_GID"; alias="$I_ALIAS"
    ask_secret "新密码（直接回车保留原密码）" optional
    [ -z "$ANSWER" ] || pass="$ANSWER"
    ask "额外的 stat_client 参数（输入 - 清空）" "$extra"; extra="$ANSWER"; [ "$extra" != "-" ] || extra=""
  else
    if [ "$O_SET_ADDR" = 1 ]; then validate_addr "$O_ADDR" || die "地址格式不对"; addr="$O_ADDR"; fi
    if [ "$O_SET_USER" = 1 ]; then user="$O_USER"; gid=""; alias=""; fi
    if [ "$O_SET_GID" = 1 ]; then gid="$O_GID"; user=""; fi
    if [ "$O_SET_ALIAS" = 1 ]; then alias="$O_ALIAS"; fi
    if [ -n "$gid" ] && [ -z "$alias" ]; then die "分组模式需要 --alias"; fi
    if [ "$O_SET_PF" = 1 ]; then read_password "$O_PF"; pass="$PASS"; fi
    if [ "$O_SET_EXTRA" = 1 ]; then extra="$O_EXTRA"; fi
  fi
  if [ "$addr" = "$E_ADDR" ] && [ "$user" = "$E_USER" ] && [ "$gid" = "$E_GID" ] && [ "$alias" = "$E_ALIAS" ] \
     && [ "$pass" = "$E_PASS" ] && [ "$extra" = "$E_EXTRA" ]; then
    info "配置没有变化"; return 0
  fi
  if [ "$interactive" = 1 ]; then
    print_client_summary "$addr" "$user" "$gid" "$alias" "$extra"
    confirm "确认修改？" y || die "已取消"
  fi
  if ! probe_report "$addr" "$user" "$gid" "$pass"; then
    confirm "新配置的连接测试没有通过，仍然应用？" n || die "已取消，配置保持不变"
  fi
  cp -p "$CLIENT_ENV" "$CLIENT_ENV.bak"
  write_client_env "$addr" "$user" "$gid" "$alias" "$pass" "$extra"
  if start_unit client; then
    rm -f "$CLIENT_ENV.bak"
    info "客户端配置已更新"
  else
    warn "客户端用新配置启动失败，正在恢复原配置"
    mv -f "$CLIENT_ENV.bak" "$CLIENT_ENV"
    start_unit client || true
    die "配置已还原"
  fi
}

client_test() {
  need_installed client
  load_client_env
  probe_report "$E_ADDR" "$E_USER" "$E_GID" "$E_PASS" || exit 1
}

# ----------------------------------------------------------------------------- 服务端

need_server_conf() { [ -f "$SERVER_CONF" ] || die "没有 $SERVER_CONF（先执行 ssr.sh server install）"; }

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
  info "已生成新配置 $SERVER_CONF。管理后台账号 admin，密码：$admin_pass（ssr.sh server show-admin 可再次查看）"
}

lint_server_conf() { # 提示已知的危险配置
  local c="$1"
  if grep -Eq '^[[:space:]]*(http_addr|grpc_addr)[[:space:]]*=[[:space:]]*"(0\.0\.0\.0|\[::\])' "$c"; then
    warn "$c 监听所有网卡；在 grpc_tls = 0 且没有 TLS 反代时，客户端密码会以明文传输"
  fi
  if grep -Eq 'password[[:space:]]*=[[:space:]]*"(p[0-9]*|pp)"' "$c"; then
    warn "$c 仍包含上游的演示密码（p1/p2/…/pp），任何人都能用它们上报或注册。请删除或修改（ssr.sh server edit）"
  fi
  if grep -Eq '^[[:space:]]*(jwt_secret|admin_pass)[[:space:]]*=[[:space:]]*""' "$c"; then
    warn "$c 的 admin_pass/jwt_secret 为空：每次重启都会随机生成新的，并打印到日志里"
  fi
}

valid_listen() { [[ "$1" =~ ^[][0-9a-fA-F.:]+:[0-9]+$ ]]; }

server_install() {
  local http="127.0.0.1:8080" grpc="127.0.0.1:9394" given=0
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || die "$1 后面缺少值"
    case "$1" in
      --http) http="$2"; given=1 ;;
      --grpc) grpc="$2"; given=1 ;;
      *) die "未知参数：$1" ;;
    esac
    shift 2
  done
  if [ -f "$OLD_SERVER_UNIT" ]; then
    warn "检测到上游安装的 $OLD_SERVER_UNIT"
    if tty_ok && [ "$ASSUME_YES" != 1 ] && confirm "改为迁移它（沿用原配置）？" y; then server_migrate; return; fi
  fi
  if [ ! -f "$SERVER_CONF" ] && [ "$given" = 0 ] && [ "$ASSUME_YES" != 1 ] && tty_ok; then
    tty_print '默认只监听本机，由 Caddy/nginx 等 TLS 反代对外提供服务（推荐）。\n'
    while :; do ask "HTTP 监听地址" "$http"; valid_listen "$ANSWER" && break; tty_print '格式应为 地址:端口\n'; done; http="$ANSWER"
    while :; do ask "gRPC 监听地址" "$grpc"; valid_listen "$ANSWER" && break; tty_print '格式应为 地址:端口\n'; done; grpc="$ANSWER"
  fi
  valid_listen "$http" && valid_listen "$grpc" || die "--http/--grpc 格式应为 地址:端口"
  case "$http $grpc" in *0.0.0.0*|*"[::]"*) warn "监听在所有网卡上：没有 TLS 时密码会明文传输，请配好 TLS 反代或 grpc_tls" ;; esac
  download_verified stat_server
  ensure_server_user
  if [ -f "$SERVER_CONF" ]; then info "保留已有配置 $SERVER_CONF"; lint_server_conf "$SERVER_CONF"
  else write_new_server_conf "$http" "$grpc"; fi
  install_binary stat_server "$DL_FILE"
  write_server_unit
  start_unit server || die "服务端没能保持运行，请看上面的日志"
  cat >&2 <<EOF

下一步：
  1. 添加主机：sudo bash ssr.sh server add-host <名字>
  2. 配置 TLS 反代，把 https://你的域名 转发到 $http（README 里有 Caddy 示例）
  3. 在客户端机器上：sudo bash ssr.sh client install --addr https://你的域名/report --user <名字>
EOF
}

# 用 stat_server -t 检查配置；输出写到 $WORK/conftest.log（子 shell 吞掉 panic 时 bash 的 "Aborted" 提示）
conf_test() { # $1 stat_server 二进制, $2 配置文件
  mkwork
  ( set +e; trap - ERR; "$1" -t -c "$2"; exit $? ) >"$WORK/conftest.log" 2>&1
}

# 配置刚改过、旧版本在 $SERVER_CONF.bak：检查并重启，失败则还原
apply_server_conf_change() {
  if ! conf_test "$BIN_DIR/stat_server" "$SERVER_CONF"; then
    cat "$WORK/conftest.log" >&2 || true
    mv -f "$SERVER_CONF.bak" "$SERVER_CONF"; die "配置检查没有通过，已还原"
  fi
  if is_installed server; then
    systemctl restart "$SERVER_UNIT"
    if ! wait_active "$SERVER_UNIT"; then
      mv -f "$SERVER_CONF.bak" "$SERVER_CONF"; systemctl restart "$SERVER_UNIT" || true
      die "服务端用新配置启动失败，已还原"
    fi
  fi
  rm -f "$SERVER_CONF.bak"
}

server_add_host() {
  local name="" alias="" loc=""
  if [ $# -gt 0 ] && [[ "$1" != --* ]]; then name="$1"; shift; fi
  while [ $# -gt 0 ]; do
    [ $# -ge 2 ] || die "$1 后面缺少值"
    case "$1" in
      --alias) alias="$2" ;;
      --location) loc="$2" ;;
      *) die "未知参数：$1" ;;
    esac
    shift 2
  done
  need_server_conf
  if [ -z "$name" ]; then
    ask_required "主机名（客户端用 --user 填写）"; name="$ANSWER"
    ask "显示名称（alias，可留空）" ""; alias="$ANSWER"
    ask "位置（location，如 hk、us，可留空）" ""; loc="$ANSWER"
  fi
  check_name 主机名 "$name"
  [ -z "$alias" ] || [[ "$alias" =~ ^[^\"\\]{1,64}$ ]] || die "alias 不能包含引号或反斜杠"
  [ -z "$loc" ] || [[ "$loc" =~ ^[^\"\\]{1,16}$ ]] || die "location 不能包含引号或反斜杠"
  if grep -Eq "^[[:space:]]*hosts[[:space:]]*=" "$SERVER_CONF"; then
    die "$SERVER_CONF 使用内联的 hosts = [...] 写法，请用 ssr.sh server edit 手动添加"
  fi
  if grep -Eq "name[[:space:]]*=[[:space:]]*\"$name\"" "$SERVER_CONF"; then die "主机 '$name' 已存在"; fi
  local pass; pass="$(gen_secret)"
  cp -p "$SERVER_CONF" "$SERVER_CONF.bak"
  {
    printf '\n[[hosts]]\nname = "%s"\npassword = "%s"\n' "$name" "$pass"
    [ -z "$alias" ] || printf 'alias = "%s"\n' "$alias"
    [ -z "$loc" ] || printf 'location = "%s"\n' "$loc"
  } >>"$SERVER_CONF"
  apply_server_conf_change
  info "已添加主机 '$name'。它的密码（只显示这一次）："
  printf '%s\n' "$pass"
  cat >&2 <<EOF
在客户端机器上执行（会提示输入上面的密码）：
  sudo bash ssr.sh client install --addr https://你的域名/report --user $name
EOF
}

# 列出主机和分组：支持 [[hosts]]/[[hosts_group]] 表，以及内联的 hosts = [ {...}, ... ]
server_hosts() {
  need_server_conf
  awk '
    function val(s, k,   m) {
      if (match(s, "(^|[{,[:space:]])" k "[[:space:]]*=[[:space:]]*\"[^\"]*\"")) {
        m = substr(s, RSTART, RLENGTH); sub(/^[^"]*"/, "", m); sub(/"$/, "", m); return m
      }
      return ""
    }
    function out(kind, name, alias, loc, dis) {
      if (name == "") return
      printf "%s  %-20s %-10s %s%s\n", kind, name, (loc == "" ? "-" : loc), (alias == "" ? "-" : alias), (dis ~ /true/ ? "（已停用）" : "")
      n++
    }
    function flush() { if (t != "") out(t, nm, al, lo, ds); t = ""; nm = al = lo = ds = "" }
    BEGIN { print "类型  名字/gid             位置       显示名称" }
    /^[[:space:]]*#/ { next }
    inl != "" {
      if ($0 ~ /^[[:space:]]*\]/) { inl = ""; next }
      if ($0 ~ /\{/) out(inl, val($0, (inl == "主机" ? "name" : "gid")), val($0, "alias"), val($0, "location"), ($0 ~ /disabled[[:space:]]*=[[:space:]]*true/ ? "true" : ""))
      next
    }
    /^[[:space:]]*\[/ {
      flush()
      if ($0 ~ /^[[:space:]]*\[\[hosts\]\]/) t = "主机"
      else if ($0 ~ /^[[:space:]]*\[\[hosts_group\]\]/) t = "分组"
      next
    }
    /^[[:space:]]*hosts[[:space:]]*=[[:space:]]*\[/ { flush(); inl = "主机"; next }
    /^[[:space:]]*hosts_group[[:space:]]*=[[:space:]]*\[/ { flush(); inl = "分组"; next }
    t != "" {
      if ($0 ~ /^[[:space:]]*name[[:space:]]*=/) nm = val($0, "name")
      if ($0 ~ /^[[:space:]]*gid[[:space:]]*=/) nm = val($0, "gid")
      if ($0 ~ /^[[:space:]]*alias[[:space:]]*=/) al = val($0, "alias")
      if ($0 ~ /^[[:space:]]*location[[:space:]]*=/) lo = val($0, "location")
      if ($0 ~ /^[[:space:]]*disabled[[:space:]]*=/) ds = $0
    }
    END { flush(); if (n == 0) print "（还没有主机，用 ssr.sh server add-host 添加）" }
  ' "$SERVER_CONF"
}

server_remove_host() {
  local name="${1:-}"
  need_server_conf
  if [ -z "$name" ]; then
    tty_ok || die "用法：ssr.sh server remove-host 名字"
    server_hosts
    ask_required "要删除的主机名"; name="$ANSWER"
  fi
  check_name 主机名 "$name"
  mkwork
  local rc=0
  awk -v t="$name" '
    function flush(   i) {
      if (n > 0) { if (isT && nm == t) removed = 1; else for (i = 1; i <= n; i++) print buf[i] }
      n = 0; isT = 0; nm = ""
    }
    /^[[:space:]]*\[/ { flush(); if ($0 ~ /^[[:space:]]*\[\[hosts\]\]/) isT = 1 }
    {
      if (isT) {
        buf[++n] = $0
        if (match($0, /^[[:space:]]*name[[:space:]]*=[[:space:]]*"[^"]*"/)) {
          v = substr($0, RSTART, RLENGTH); sub(/^[^"]*"/, "", v); sub(/"$/, "", v); nm = v
        }
      } else print
    }
    END { flush(); if (!removed) exit 3 }
  ' "$SERVER_CONF" >"$WORK/server.toml.new" || rc=$?
  if [ "$rc" = 3 ]; then
    if grep -Eq "name[[:space:]]*=[[:space:]]*\"$name\"" "$SERVER_CONF"; then
      die "主机 '$name' 写在内联的 hosts = [...] 里，请用 ssr.sh server edit 手动删除"
    fi
    die "没有找到主机 '$name'（ssr.sh server hosts 查看列表）"
  fi
  [ "$rc" = 0 ] || die "处理配置失败"
  confirm "删除主机 '$name'？它的客户端将无法再上报" n || die "已取消"
  cp -p "$SERVER_CONF" "$SERVER_CONF.bak"
  install -o root -g "$SERVER_USER" -m 0640 "$WORK/server.toml.new" "$SERVER_CONF"
  apply_server_conf_change
  info "已删除主机 '$name'"
}

server_edit() {
  need_server_conf
  mkwork
  local ed="${VISUAL:-${EDITOR:-}}" e edcmd=()
  if [ -z "$ed" ]; then
    for e in nano vim vi; do if command -v "$e" >/dev/null; then ed="$e"; break; fi; done
  fi
  [ -n "$ed" ] || die "没有找到编辑器，请安装 nano 或设置 EDITOR"
  read -ra edcmd <<<"$ed"
  local tmp="$WORK/server.toml"
  cp "$SERVER_CONF" "$tmp"
  while :; do
    if tty_ok; then "${edcmd[@]}" "$tmp" </dev/tty; else "${edcmd[@]}" "$tmp"; fi
    if cmp -s "$tmp" "$SERVER_CONF"; then info "配置没有修改"; return 0; fi
    if conf_test "$BIN_DIR/stat_server" "$tmp"; then break; fi
    cat "$WORK/conftest.log" >&2
    warn "配置检查没有通过"
    if tty_ok && [ "$ASSUME_YES" != 1 ] && confirm "重新编辑？（选 n 放弃修改）" y; then continue; fi
    die "已放弃修改，原配置未动"
  done
  if tty_ok && command -v diff >/dev/null; then
    diff -u "$SERVER_CONF" "$tmp" | sed -E 's/((password|admin_pass|jwt_secret)[[:space:]]*=[[:space:]]*)"[^"]*"/\1"***"/g' | head -60 >/dev/tty || true
  fi
  confirm "应用修改并重启服务端？" y || die "已放弃修改"
  lint_server_conf "$tmp"
  cp -p "$SERVER_CONF" "$SERVER_CONF.bak"
  install -o root -g "$SERVER_USER" -m 0640 "$tmp" "$SERVER_CONF"
  apply_server_conf_change
  info "配置已更新"
}

server_show_admin() {
  need_server_conf
  local u p
  u="$(sed -nE 's/^[[:space:]]*admin_user[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$SERVER_CONF" | head -1)"
  p="$(sed -nE 's/^[[:space:]]*admin_pass[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$SERVER_CONF" | head -1)"
  printf '管理后台账号：%s\n' "${u:-admin}"
  if [ -n "$p" ]; then printf '管理后台密码：%s\n' "$p"
  else printf '管理后台密码：配置里为空，每次启动随机生成，见 journalctl -u %s | grep admin_pass\n' "$SERVER_UNIT"; fi
}

server_migrate() {
  [ -f "$OLD_SERVER_UNIT" ] || die "没有找到上游服务端 unit：$OLD_SERVER_UNIT"
  local old="" c
  for c in "${OLD_SERVER_CONFS[@]}"; do if [ -f "$c" ]; then old="$c"; break; fi; done
  [ -n "$old" ] || die "没有找到上游配置：${OLD_SERVER_CONFS[*]}"
  [ ! -f "$SERVER_CONF" ] || die "$SERVER_CONF 已存在，请先移走"
  download_verified stat_server
  ensure_server_user
  local bk; bk="$(backup_dir)"
  cp -p "$OLD_SERVER_UNIT" "$old" "$bk/"
  install -d -o root -g root -m 0755 "$CONF_DIR"
  install -o root -g "$SERVER_USER" -m 0640 "$old" "$SERVER_CONF"
  # 旧配置里的相对路径是相对 /opt/ServerStatus 的
  local od; od="$(dirname "$old")"
  if grep -Eq '^[[:space:]]*grpc_tls[[:space:]]*=[[:space:]]*[12]' "$SERVER_CONF"; then
    local td; td="$(sed -nE 's/^[[:space:]]*tls_dir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$SERVER_CONF" | head -1)"; td="${td:-tls}"
    case "$td" in /*) ;; *) td="/opt/ServerStatus/$td"; [ -d "$td" ] || td="$od/${td##*/}" ;; esac
    if [ -d "$td" ]; then
      install -d -o root -g "$SERVER_USER" -m 0750 "$CONF_DIR/tls"
      cp -p "$td"/* "$CONF_DIR/tls/"; chown root:"$SERVER_USER" "$CONF_DIR/tls"/*; chmod 0640 "$CONF_DIR/tls"/*
      if grep -Eq '^[[:space:]]*tls_dir[[:space:]]*=' "$SERVER_CONF"; then
        sed -i -E "s|^([[:space:]]*tls_dir[[:space:]]*=[[:space:]]*).*|\1\"$CONF_DIR/tls\"|" "$SERVER_CONF"
      else
        printf '\ntls_dir = "%s"\n' "$CONF_DIR/tls" >>"$SERVER_CONF"
      fi
      info "已把 TLS 文件从 $td 复制到 $CONF_DIR/tls"
    else
      warn "grpc_tls 已开启，但找不到 TLS 目录 $td；请修改 $SERVER_CONF 里的 tls_dir"
    fi
  fi
  lint_server_conf "$SERVER_CONF"
  install_binary stat_server "$DL_FILE"
  write_server_unit
  systemctl disable --now stat_server.service >/dev/null 2>&1 || true
  if start_unit server; then
    mv -f "$OLD_SERVER_UNIT" "$bk/stat_server.service.removed"
    systemctl daemon-reload
    info "迁移完成。备份在 $bk。/opt/ServerStatus/server 保持原样，确认无误后可手动删除。"
  else
    warn "新服务端启动失败，正在恢复旧服务"
    systemctl disable --now "$SERVER_UNIT" >/dev/null 2>&1 || true
    mv -f "$SERVER_CONF" "$bk/server.toml.failed"
    systemctl enable --now stat_server.service || true
    die "迁移已回退"
  fi
}

# ----------------------------------------------------------------------------- 升级、回滚、卸载等

component_upgrade() { # client|server
  local comp="stat_$1"
  need_installed "$1"
  if installed_matches "$comp"; then
    info "$comp 已是 $TAG"
    return 0
  fi
  download_verified "$comp"
  if [ "$1" = server ] && ! conf_test "$DL_FILE" "$SERVER_CONF"; then
    cat "$WORK/conftest.log" >&2
    die "新的 stat_server 不接受 $SERVER_CONF，未升级"
  fi
  install_binary "$comp" "$DL_FILE"
  if [ "$1" = client ]; then write_client_unit; else write_server_unit; fi
  start_unit "$1" || {
    warn "新版本启动失败，正在回滚"
    component_rollback "$1"
    die "升级已回滚"
  }
}

component_rollback() {
  local comp="stat_$1"
  [ -f "$BIN_DIR/$comp.prev" ] || die "没有可回滚的 $comp 旧版本（只有用本脚本升级过才会保留；迁移前的上游二进制不会复用）"
  install -o root -g root -m 0755 "$BIN_DIR/$comp.prev" "$BIN_DIR/.$comp.new"
  mv -f "$BIN_DIR/.$comp.new" "$BIN_DIR/$comp"
  if [ -f "$BIN_DIR/$comp.prev.version" ]; then cp -p "$BIN_DIR/$comp.prev.version" "$BIN_DIR/$comp.version"; else rm -f "$BIN_DIR/$comp.version"; fi
  start_unit "$1"
  info "$comp 已回滚到 $(cat "$BIN_DIR/$comp.version" 2>/dev/null || sha256sum "$BIN_DIR/$comp" | cut -c1-16)"
}

component_uninstall() { # client|server purge(0|1)
  local comp="stat_$1" unit purge="$2" bk="" f; unit="$(comp_unit "$1")"
  systemctl disable --now "$unit" >/dev/null 2>&1 || true
  rm -f "$UNIT_DIR/$unit"
  systemctl daemon-reload
  rm -f "$BIN_DIR/$comp" "$BIN_DIR/$comp.prev" "$BIN_DIR/$comp.version" "$BIN_DIR/$comp.prev.version"
  if [ "$purge" = 1 ]; then
    bk="$(backup_dir)"
    if [ "$1" = client ]; then
      if [ -f "$CLIENT_ENV" ]; then mv -f "$CLIENT_ENV" "$bk/"; fi
    else
      for f in "$SERVER_CONF" "$SERVER_CONF.bak" "$CONF_DIR/tls"; do if [ -e "$f" ]; then mv -f "$f" "$bk/"; fi; done
    fi
    info "$1 已卸载；配置已移到 $bk（仅 root 可读，确认不需要后可删除）"
  else
    info "$1 已卸载；配置保留在 $CONF_DIR（加 --purge 一并移走）"
  fi
}

component_logs() { # 组件... [-n N]
  local units=() n="" a
  for a in "$@"; do
    case "$a" in
      client|server) units+=(-u "$(comp_unit "$a")") ;;
      -n) n=next ;;
      *) if [ "$n" = next ]; then n="$a"; else die "未知参数：$a"; fi ;;
    esac
  done
  if [ -n "$n" ]; then
    [[ "$n" =~ ^[0-9]+$ ]] || die "-n 后面应为行数"
    journalctl "${units[@]}" -n "$n" --no-pager
  else
    info "持续显示日志，按 Ctrl-C 退出"
    journalctl "${units[@]}" -n 30 -f
  fi
}

# 对单个组件执行子命令
component_cmd() { # client|server 子命令 参数...
  local c="$1" sub="$2"; shift 2
  case "$c:$sub" in
    client:install) client_install "$@" ;;
    client:migrate) client_migrate ;;
    client:reconfig) client_reconfig "$@" ;;
    client:test) client_test ;;
    server:install) server_install "$@" ;;
    server:migrate) server_migrate ;;
    server:add-host) server_add_host "$@" ;;
    server:hosts|server:list-hosts) server_hosts ;;
    server:remove-host|server:del-host) server_remove_host "$@" ;;
    server:edit) server_edit ;;
    server:show-admin|server:admin) server_show_admin ;;
    *:upgrade|*:rollback|*:restart|*:start|*:stop|*:logs|*:uninstall) multi_cmd "$sub" "$c" "$@" ;;
    *) usage; die "未知命令：$c $sub" ;;
  esac
}

# upgrade/rollback/restart/start/stop/logs/uninstall：可指定组件，否则作用于已安装的组件
multi_cmd() { # 命令 [client|server] 参数...
  local cmd="$1" comps=() explicit=0 purge=0 rest=() c q; shift
  if [ $# -gt 0 ] && { [ "$1" = client ] || [ "$1" = server ]; }; then comps=("$1"); explicit=1; shift; fi
  for c in "$@"; do
    case "$c" in --purge) purge=1 ;; *) rest+=("$c") ;; esac
  done
  if [ "$explicit" = 0 ]; then
    for c in client server; do if is_installed "$c"; then comps+=("$c"); fi; done
    [ ${#comps[@]} -gt 0 ] || die "本机还没有安装 client 或 server"
  fi
  case "$cmd" in
    upgrade)
      [ ${#rest[@]} -eq 0 ] || die "未知参数：${rest[*]}"
      for c in "${comps[@]}"; do component_upgrade "$c"; done ;;
    rollback)
      for c in "${comps[@]}"; do need_installed "$c"; done
      confirm "把 ${comps[*]} 回滚到上一个版本？" n || die "已取消"
      for c in "${comps[@]}"; do component_rollback "$c"; done ;;
    restart|start)
      for c in "${comps[@]}"; do need_installed "$c"; start_unit "$c" || die "$c 没能保持运行"; done ;;
    stop)
      for c in "${comps[@]}"; do systemctl stop "$(comp_unit "$c")"; info "$c 已停止"; done ;;
    logs)
      component_logs "${comps[@]}" "${rest[@]}" ;;
    uninstall)
      [ ${#rest[@]} -eq 0 ] || die "未知参数：${rest[*]}"
      if [ "$explicit" = 0 ] && [ ${#comps[@]} -gt 1 ]; then
        [ "$ASSUME_YES" != 1 ] || die "同时装有 client 和 server，请写明：ssr.sh -y uninstall client 或 server"
        choose "卸载哪个" "client" "server" "两个都卸载"
        case "$CHOICE" in 1) comps=(client) ;; 2) comps=(server) ;; esac
      fi
      q="卸载 ${comps[*]}"
      if [ "$purge" = 1 ]; then q+="，并把配置（含密码）移到 $BACKUP_ROOT"; fi
      confirm "$q？" n || die "已取消"
      for c in "${comps[@]}"; do component_uninstall "$c" "$purge"; done ;;
  esac
}

# ----------------------------------------------------------------------------- 状态与信息

show_status() { # [brief]
  local brief="${1:-}" ltag="" lsums="" base="https://github.com/${SSR_REPO}/releases" c u v st have want upd
  mkwork
  if fetch "$base/latest/download/RELEASE" "$WORK/latest.rel" 2>/dev/null; then
    ltag="$(sed -n 's/^tag=//p' "$WORK/latest.rel" | head -1)"
    if valid_tag "$ltag" && fetch "$base/download/$ltag/SHA256SUMS" "$WORK/latest.sums" 2>/dev/null; then lsums="$WORK/latest.sums"; fi
  fi
  [ -n "$brief" ] || echo "脚本：ssr.sh $SSR_SCRIPT_VERSION，仓库 github.com/$SSR_REPO，架构 $ARCH"
  printf '最新版本：%s' "${ltag:-（获取失败）}"
  [ "$SSR_VERSION" = latest ] || printf '，本次指定安装 %s' "$SSR_VERSION"
  printf '\n'
  for c in client server; do
    u="$(comp_unit "$c")"
    if [ -f "$BIN_DIR/stat_$c" ]; then
      v="$(cat "$BIN_DIR/stat_$c.version" 2>/dev/null || echo '?')"
      st="$(systemctl is-active "$u" 2>/dev/null || true)"
      have="$(sha256sum "$BIN_DIR/stat_$c" | cut -d' ' -f1)"
      want=""; [ -z "$lsums" ] || want="$(sha_in_sums "stat_$c" "$lsums")"
      if [ -z "$want" ]; then upd="无法判断是否最新"
      elif [ "$have" = "$want" ]; then upd="已是最新"
      else upd="可升级到 $ltag（ssr.sh upgrade）"; fi
      printf '  %-7s %-20s %-6s %s\n' "$c" "$v" "$(state_zh "$st")" "$upd"
    else
      printf '  %-7s 未安装\n' "$c"
    fi
  done
  [ ! -f "$OLD_CLIENT_UNIT" ] || echo "  检测到上游客户端 $OLD_CLIENT_UNIT，可执行 ssr.sh client migrate"
  [ ! -f "$OLD_SERVER_UNIT" ] || echo "  检测到上游服务端 $OLD_SERVER_UNIT，可执行 ssr.sh server migrate"
  return 0
}

show_version() {
  echo "ssr.sh $SSR_SCRIPT_VERSION（github.com/$SSR_REPO）"
  local c
  for c in client server; do
    if [ -f "$BIN_DIR/stat_$c" ]; then echo "stat_$c：$(cat "$BIN_DIR/stat_$c.version" 2>/dev/null || echo '版本未知')"; fi
  done
}

list_releases() {
  mkwork
  local ltag="" t
  fetch "https://api.github.com/repos/${SSR_REPO}/releases?per_page=20" "$WORK/rel.json" || die "无法获取版本列表"
  if fetch "https://github.com/${SSR_REPO}/releases/latest/download/RELEASE" "$WORK/latest.rel" 2>/dev/null; then
    ltag="$(sed -n 's/^tag=//p' "$WORK/latest.rel" | head -1)"
  fi
  grep -o '"tag_name": *"[^"]*"' "$WORK/rel.json" | sed 's/.*"\([^"]*\)"$/\1/' | while IFS= read -r t; do
    if [ "$t" = "$ltag" ]; then echo "$t  (latest)"; else echo "$t"; fi
  done
}

self_update() {
  [ -n "$SELF" ] || die "无法确定脚本文件的位置（是通过管道运行的吗？）"
  if [ ! -w "$SELF" ] || [ ! -w "$(dirname "$SELF")" ]; then ensure_root; fi
  check_repo; mkwork
  local url="https://raw.githubusercontent.com/$SSR_REPO/$SSR_BRANCH/ssr.sh" new="$WORK/ssr.sh.new" old_sha new_sha nv added removed
  info "从 $url 下载"
  fetch "$url" "$new" || die "下载失败"
  grep -q '^SSR_SCRIPT_VERSION=' "$new" || die "下载的文件看起来不是 ssr.sh"
  bash -n "$new" || die "下载的脚本没有通过语法检查，未更新"
  old_sha="$(sha256sum "$SELF" | cut -d' ' -f1)"; new_sha="$(sha256sum "$new" | cut -d' ' -f1)"
  nv="$(sed -n 's/^SSR_SCRIPT_VERSION=//p' "$new" | head -1)"
  if [ "$old_sha" = "$new_sha" ]; then info "ssr.sh 已是最新（$SSR_SCRIPT_VERSION）"; return 0; fi
  added="$(diff "$SELF" "$new" | grep -c '^>' || true)"; removed="$(diff "$SELF" "$new" | grep -c '^<' || true)"
  echo "当前：$SSR_SCRIPT_VERSION  sha256 $old_sha"
  echo "新版：$nv  sha256 $new_sha"
  echo "变化：新增 $added 行，删除 $removed 行"
  if tty_ok && [ "$ASSUME_YES" != 1 ] && confirm "查看完整差异？" n; then
    diff -u "$SELF" "$new" | if command -v less >/dev/null; then less -R; else cat; fi || true
  fi
  confirm "更新 $SELF？" y || die "已取消"
  cp "$new" "$SELF.new.$$"
  chmod --reference="$SELF" "$SELF.new.$$"
  if [ "$(id -u)" -eq 0 ]; then chown --reference="$SELF" "$SELF.new.$$"; fi
  mv -f "$SELF.new.$$" "$SELF"
  info "ssr.sh 已更新到 $nv"
}

# ----------------------------------------------------------------------------- 菜单

run_self() { # 在子进程里执行一个命令；失败时不退出菜单
  local rc=0
  trap ':' INT
  bash "$SELF" "$@" || rc=$?
  trap - INT
  if [ "$rc" != 0 ]; then warn "操作没有完成（退出码 $rc）"; fi
  return 0
}

pause() { local _x; tty_print '\n按回车返回菜单……'; IFS= read -r _x </dev/tty || true; }

choose_version() {
  tty_print '可用版本：\n'
  list_releases 2>&1 | sed 's/^/  /' >/dev/tty || true
  ask "要安装的版本（latest 表示最新）" "$SSR_VERSION"
  if [ "$ANSWER" != latest ]; then
    valid_tag "$ANSWER" || { warn "版本号格式不对：$ANSWER"; return 0; }
    fetch "https://github.com/${SSR_REPO}/releases/download/$ANSWER/SHA256SUMS" "$WORK/check.sums" 2>/dev/null \
      || { warn "没有版本 $ANSWER"; return 0; }
  fi
  export SSR_VERSION="$ANSWER"
  info "之后的安装和升级将使用 $SSR_VERSION"
  if is_installed client || is_installed server; then
    if confirm "现在就把已安装的组件切换到 $SSR_VERSION？" y; then run_self upgrade; fi
  fi
}

menu() {
  [ -n "$SELF" ] || die "交互菜单需要脚本文件。请先下载：curl --proto '=https' -fsSLo ssr.sh https://raw.githubusercontent.com/$SSR_REPO/$SSR_BRANCH/ssr.sh，再运行 sudo bash ssr.sh"
  local sel
  while :; do
    tty_print '\n%s==== ServerStatus 管理（ssr.sh %s）====%s\n' "$C_BLD" "$SSR_SCRIPT_VERSION" "$C_OFF"
    show_status brief >/dev/tty 2>&1 || true
    cat >/dev/tty <<'EOF'

 客户端                            服务端
  1) 安装客户端                      5) 安装服务端
  2) 从上游 status.sh 迁移客户端     6) 从上游 status.sh 迁移服务端
  3) 修改客户端配置                  7) 添加主机
  4) 测试上报连接                    8) 主机列表
                                     9) 删除主机
 维护                               10) 编辑服务端配置
 12) 升级                           11) 查看管理后台账号
 13) 选择安装版本                   17) 查看日志
 14) 回滚到上一版本                 18) 重启服务
 15) 查看详细状态                   19) 更新 ssr.sh 本身
 16) 卸载                            0) 退出
EOF
    ask "请选择" ""; sel="$ANSWER"
    case "$sel" in
      1) run_self client install ;;
      2) run_self client migrate ;;
      3) run_self client reconfig ;;
      4) run_self client test ;;
      5) run_self server install ;;
      6) run_self server migrate ;;
      7) run_self server add-host ;;
      8) run_self server hosts ;;
      9) run_self server remove-host ;;
      10) run_self server edit ;;
      11) run_self server show-admin ;;
      12) run_self upgrade ;;
      13) choose_version ;;
      14) run_self rollback ;;
      15) run_self status ;;
      16) run_self uninstall ;;
      17) run_self logs; continue ;;
      18) run_self restart ;;
      19) if bash "$SELF" self-update; then exec bash "$SELF"; fi ;;
      0|q|Q|exit) return 0 ;;
      "") continue ;;
      *) tty_print '没有这个选项：%s\n' "$sel"; continue ;;
    esac
    pause
  done
}

# ----------------------------------------------------------------------------- 入口

main() {
  ORIG_ARGS=("$@")
  local args=() a
  # 全局选项可以放在任意位置
  while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
      -y|--yes) ASSUME_YES=1 ;;
      --version|--tag) [ $# -gt 0 ] || die "$a 后面需要版本号或 latest"; SSR_VERSION="$1"; shift ;;
      --version=*|--tag=*) SSR_VERSION="${a#*=}" ;;
      -h|--help) usage; return 0 ;;
      *) args+=("$a") ;;
    esac
  done
  [ "$SSR_VERSION" = latest ] || valid_tag "$SSR_VERSION" || die "版本号格式不对：$SSR_VERSION"
  set -- "${args[@]}"
  local cmd="${1:-}"
  if [ $# -gt 0 ]; then shift; fi

  if [ -z "$cmd" ]; then
    if tty_ok && [ -t 1 ]; then cmd=menu; else usage; return 0; fi
  fi
  case "$cmd" in
    help) usage; return 0 ;;
    version|-V) show_version; return 0 ;;
    releases) check_repo; list_releases; return 0 ;;
    self-update) self_update; return 0 ;;
    status) need_systemd; detect_arch; check_repo; show_status; return 0 ;;
  esac
  ensure_root; need_systemd; detect_arch; check_repo; mkwork
  case "$cmd" in
    menu) menu ;;
    client|server)
      [ $# -gt 0 ] || { usage; die "请写明 $cmd 的子命令，例如 ssr.sh $cmd install"; }
      component_cmd "$cmd" "$@" ;;
    upgrade|rollback|restart|start|stop|logs|uninstall) multi_cmd "$cmd" "$@" ;;
    *) usage; die "未知命令：$cmd" ;;
  esac
}

main "$@"
