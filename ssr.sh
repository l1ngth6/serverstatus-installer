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

SSR_SCRIPT_VERSION=2026.12.19

# 存放二进制 Release 的仓库（由该仓库的 .github/workflows/build.yml 构建）
SSR_REPO="${SSR_REPO:-l1ngth6/serverstatus-installer}"
# 要安装的版本："latest" 或具体 tag（如 v1.8.2-255ff33），也可用 --version 指定
VERSION_PIN=/etc/serverstatus/version.pin
if [ -z "${SSR_VERSION:-}" ] && [ -f "$VERSION_PIN" ]; then
  SSR_VERSION="$(cat "$VERSION_PIN")" || { echo "无法读取 $VERSION_PIN" >&2; exit 1; }
  [ -n "$SSR_VERSION" ] || { echo "$VERSION_PIN 不能为空" >&2; exit 1; }
fi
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

# Docker 部署的服务端（ssr.sh docker …）。默认目录 ~/docker/serverstatus（用 sudo 时是执行 sudo 的
# 那个用户的家目录），也可用 SSR_DOCKER_DIR 或 docker init 的参数指定；部署后目录记在
# /etc/serverstatus/docker.dir 里，之后的命令自动找到它。
DOCKER_DIR_FILE="$CONF_DIR/docker.dir"
docker_default_dir() {
  local h=""
  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then h="$(getent passwd "$SUDO_USER" 2>/dev/null | cut -d: -f6)"; fi
  [ -n "$h" ] || h="${HOME:-/root}"
  printf '%s/docker/serverstatus' "${h%/}"
}
if [ -n "${SSR_DOCKER_DIR:-}" ]; then DOCKER_DIR="$SSR_DOCKER_DIR"
elif [ -r "$DOCKER_DIR_FILE" ]; then DOCKER_DIR="$(head -1 "$DOCKER_DIR_FILE")"
else DOCKER_DIR="$(docker_default_dir)"; fi
SSR_IMAGE="${SSR_IMAGE:-ghcr.io/${SSR_REPO%%/*}/serverstatus-server}"; SSR_IMAGE="${SSR_IMAGE,,}"
DOCKER_UID=65532
DOCKER_CTR=serverstatus

# server 子命令操作的对象：native（systemd 服务）或 docker（容器）
SRV_MODE=native
SRV_CONF="$SERVER_CONF"
SRV_GROUP="$SERVER_USER"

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
  client migrate [--skip-probe] 接管上游 status.sh 安装的客户端（沿用原地址和密码）
  client reconfig [同 install 的参数]
                                修改客户端配置，只改给出的项；不带参数时逐项询问
  --skip-probe                  仅 install/migrate/reconfig 可用，明确跳过 HTTP 认证测试
  client test                   测试当前 HTTP 配置能否通过服务端认证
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

Docker 服务端（Docker Compose，适合放在 Nginx Proxy Manager / Cloudflare 之后）
  docker init [目录] [--from 配置文件] [--network 网络 | --port [地址:]端口] [--tz 时区]
                                部署服务端容器（默认目录 ~/docker/serverstatus，容器名
                                serverstatus）。--from 导入已有配置（主机和密码不变）；
                                --network 加入反代所在网络（默认 dockernetwork，不映射端口）；
                                --port 改为只映射到本机 127.0.0.1；--tz 默认 Asia/Singapore
  docker add-host | hosts | remove-host | edit | show-admin
                                同 server 的对应命令，作用于容器的配置
  docker status | logs [-n 行数] | up | down | restart
  docker upgrade | rollback     升级镜像（先用新镜像检查配置），或回到上一个镜像
  docker uninstall [--purge]    删除容器；--purge 把目录（含配置）移到备份目录并删除镜像

其他
  upgrade | rollback | restart | start | stop | logs | uninstall
                                不写组件时，作用于本机已安装的组件（client/server/docker）
  releases                      列出可安装的版本
  version                       显示脚本版本和已安装的版本
  self-update                   从仓库更新 ssr.sh 本身
  help                          显示本帮助

全局选项（可放在任意位置）
  -y, --yes                     跳过确认，不跳过连接测试
  --version TAG                 安装或升级到指定版本，默认 latest

环境变量
  SSR_VERSION   同 --version，优先级高于 /etc/serverstatus/version.pin
  SSR_MIRROR    二进制下载镜像前缀（须为 https://），校验和仍直接从 github.com 获取
  SSR_ATTEST    auto | 1 | 0：是否用 gh 校验构建证明（默认 auto）
  SSR_PASS      客户端密码（不会通过 sudo 传递，建议用 --pass-file -）
  SSR_DOCKER_DIR  Docker 部署目录（默认 ~/docker/serverstatus）
  SSR_IMAGE     服务端镜像（默认 ghcr.io/<仓库所有者>/serverstatus-server）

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
  # 先试免密（NOPASSWD 用户同时属于 %sudo 时，sudo -v 仍会要密码），不行再验证密码
  if ! sudo -n true 2>/dev/null && ! sudo -v; then
    die "sudo 验证失败：用户 $(id -un) 可能没有 sudo 权限，或需要输入密码但当前没有终端（ssh 请加 -t）。
请用 root 运行，或让管理员执行：usermod -aG sudo $(id -un)"
  fi
  local envs=() v
  for v in SSR_REPO SSR_VERSION SSR_ATTEST SSR_MIRROR SSR_BRANCH SSR_YES SSR_NO_TTY SSR_DOCKER_DIR SSR_IMAGE EDITOR VISUAL; do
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

gen_secret() { head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n'; } # 48 位 hex，同 openssl rand -hex 24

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
  install -d -m 0700 "$BACKUP_ROOT"
  mktemp -d "$BACKUP_ROOT/$(date +%Y%m%d-%H%M%S).XXXXXXXX"
}

state_zh() {
  case "$1" in
    active|running) echo "运行中" ;; inactive|exited|created) echo "已停止" ;; failed) echo "失败" ;;
    restarting) echo "反复重启" ;; paused) echo "已暂停" ;;
    activating) echo "启动中" ;; deactivating) echo "停止中" ;; *) echo "${1:-未知}" ;;
  esac
}

comp_unit() { if [ "$1" = client ]; then echo "$CLIENT_UNIT"; else echo "$SERVER_UNIT"; fi; }

is_installed() { if [ "$1" = docker ]; then docker_installed; else [ -f "$UNIT_DIR/$(comp_unit "$1")" ]; fi; }

need_installed() {
  is_installed "$1" && return 0
  if [ "$1" = docker ]; then die "还没有用 Docker 部署服务端（ssr.sh docker init）"; fi
  die "$1 尚未安装（ssr.sh $1 install 或 ssr.sh $1 migrate）"
}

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
  systemctl daemon-reload || return 1
  systemctl enable --quiet "$unit" || return 1
  systemctl restart "$unit" || return 1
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
probe_report() { # addr user gid pass；只在 HTTP 认证通过时返回 0
  local addr="$1" user="$2" gid="$3" pass="$4" mode=single code
  case "$addr" in grpc*://*) warn "client test 仅支持 HTTP/HTTPS"; return 1 ;; esac
  command -v curl >/dev/null || { warn "HTTP 连接测试需要 curl"; return 1; }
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

# -y 只代替交互确认，不能把失效的凭据当作有效配置。
SKIP_PROBE=0
check_client_connection() {
  local addr="$1" identity="${3:-$2}"
  validate_addr "$addr" || die "地址格式不对"
  check_env_value 用户名或分组 "$identity"
  check_env_value 密码 "$4"
  case "$addr" in grpc*://*) info "gRPC 地址不支持预检，跳过连接测试"; return 0 ;; esac
  [[ "$identity" != *:* ]] || die "HTTP 用户名或分组不能包含冒号"
  if [ "$SKIP_PROBE" = 1 ]; then warn "已明确跳过连接测试"; return 0; fi
  probe_report "$@" || die "连接测试失败，未应用更改。确认需要离线配置时请显式使用 --skip-probe"
}

# 解析客户端参数到 O_*；O_SET_* 标记给出了哪些
parse_client_opts() {
  O_ADDR=""; O_USER=""; O_GID=""; O_ALIAS=""; O_PF=""; O_EXTRA=""
  O_SET_ADDR=0; O_SET_USER=0; O_SET_GID=0; O_SET_ALIAS=0; O_SET_PF=0; O_SET_EXTRA=0
  while [ $# -gt 0 ]; do
    if [ "$1" = --skip-probe ]; then SKIP_PROBE=1; shift; continue; fi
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

  if [ -z "$addr" ]; then ask_addr ""; addr="$ANSWER"; asked=1; fi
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
  check_client_connection "$addr" "$user" "$gid" "$PASS"

  download_verified stat_client
  write_client_env "$addr" "$user" "$gid" "$alias" "$PASS" "$extra"
  install_binary stat_client "$DL_FILE"
  write_client_unit
  start_unit client || die "客户端没能保持运行，请看上面的日志"
}

client_migrate() {
  if is_installed client; then die "已安装客户端，请使用 client reconfig"; fi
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
  check_client_connection "$addr" "$user" "$gid" "$pass"

  download_verified stat_client
  local bk; bk="$(backup_dir)"
  cp -p "$OLD_CLIENT_UNIT" "$bk/"
  write_client_env "$addr" "$user" "$gid" "$alias" "$pass" "$extra_s"
  install_binary stat_client "$DL_FILE"
  write_client_unit
  if systemctl stop stat_client.service && start_unit client; then
    systemctl disable stat_client.service
    mv -f "$OLD_CLIENT_UNIT" "$bk/stat_client.service.removed"
    systemctl daemon-reload
    info "迁移完成。旧 unit 备份在 $bk。/opt/ServerStatus/client 保持原样，确认无误后可手动删除。"
    case "$addr" in
      http://127.0.0.1*|http://localhost*|http://\[::1\]*) ;;
      http://*|grpc://*) warn "这个客户端仍在用明文上报（$addr）。服务端配好 TLS 后可执行：ssr.sh client reconfig --addr https://.../report" ;;
    esac
  else
    warn "新客户端启动失败，正在恢复旧服务"
    systemctl disable --now "$CLIENT_UNIT" || die "无法停用新客户端，请检查服务状态"
    mv -f "$UNIT_DIR/$CLIENT_UNIT" "$bk/$CLIENT_UNIT.failed"
    systemctl daemon-reload
    systemctl start stat_client.service && wait_active stat_client.service || die "旧客户端恢复失败，备份在 $bk"
    die "迁移已回退"
  fi
}

client_reconfig() {
  need_installed client
  parse_client_opts "$@"
  load_client_env
  local addr="$E_ADDR" user="$E_USER" gid="$E_GID" alias="$E_ALIAS" pass="$E_PASS" extra="$E_EXTRA" interactive=0 mode=user
  if [ $# -eq 0 ] || { [ $# -eq 1 ] && [ "$SKIP_PROBE" = 1 ]; }; then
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
    if [ "$O_SET_ADDR" = 1 ]; then addr="$O_ADDR"; fi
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
  check_client_connection "$addr" "$user" "$gid" "$pass"
  cp -p "$CLIENT_ENV" "$CLIENT_ENV.bak"
  write_client_env "$addr" "$user" "$gid" "$alias" "$pass" "$extra"
  if start_unit client; then
    rm -f "$CLIENT_ENV.bak"
    info "客户端配置已更新"
  else
    warn "客户端用新配置启动失败，正在恢复原配置"
    mv -f "$CLIENT_ENV.bak" "$CLIENT_ENV"
    start_unit client || die "原配置已还原，但客户端仍未启动，请检查日志"
    die "配置已还原"
  fi
}

client_test() {
  need_installed client
  load_client_env
  probe_report "$E_ADDR" "$E_USER" "$E_GID" "$E_PASS" || exit 1
}

# ----------------------------------------------------------------------------- 服务端

need_server_conf() {
  [ -f "$SRV_CONF" ] && return 0
  if [ "$SRV_MODE" = docker ]; then die "没有 $SRV_CONF（先执行 ssr.sh docker init）"; fi
  die "没有 $SRV_CONF（先执行 ssr.sh server install 或 ssr.sh docker init）"
}

# server 的配置类子命令：本机没有原生服务端、但有 Docker 部署时，自动操作容器的配置
select_server_mode() {
  [ "$SRV_MODE" = native ] || return 0
  if [ ! -f "$SERVER_CONF" ] && docker_installed; then
    use_docker_server
    info "本机的服务端是 Docker 部署（$DOCKER_DIR）"
  fi
}

ensure_server_user() {
  if ! id "$SERVER_USER" >/dev/null 2>&1; then
    useradd --system --home-dir "$STATE_DIR" --no-create-home --shell /usr/sbin/nologin "$SERVER_USER"
  fi
}

write_new_server_conf() { # 文件 属组 http grpc native|docker
  local f="$1" grp="$2" http="$3" grpc="$4" mode="$5" admin_pass jwt note extra="" show="server"
  admin_pass="$(gen_secret)"; jwt="$(gen_secret)$(gen_secret)"
  if [ "$mode" = docker ]; then
    show=docker
    note="# Runs inside the container. http_addr is reachable only through the reverse-proxy network
# (or 127.0.0.1 on the host, see compose.yaml); gRPC stays inside the container."
  else
    note="# Listens on loopback only; publish it through a TLS reverse proxy (Caddy/nginx)."
    extra="tls_dir = \"$CONF_DIR/tls\"
workspace = \"/opt/serverstatus\""
  fi
  if [ "$mode" = native ]; then install -d -o root -g root -m 0755 "$(dirname "$f")"; fi
  cat >"$f.tmp" <<EOF
# ServerStatus-Rust server config, generated by ssr.sh on $(date -u +%Y-%m-%dT%H:%M:%SZ).
# Full reference: https://github.com/zdz/ServerStatus-Rust/blob/master/config.toml
$note
http_addr = "$http"
grpc_addr = "$grpc"
offline_threshold = 30
grpc_tls = 0
$extra

admin_user = "admin"
admin_pass = "$admin_pass"
jwt_secret = "$jwt"

notify_interval = 30
group_gc = 30

# Hosts are added below as [[hosts]] tables by 'ssr.sh $show add-host NAME'.
# Groups (dynamic registration) use [[hosts_group]] tables, e.g.
# [[hosts_group]]
# gid = "g1"
# password = "<long random password>"
# location = "cn"
EOF
  chown root:"$grp" "$f.tmp"; chmod 0640 "$f.tmp"
  mv -f "$f.tmp" "$f"
  info "已生成新配置 $f。管理后台账号 admin，密码：$admin_pass（ssr.sh $show show-admin 可再次查看）"
}

lint_server_conf() { # 提示已知的危险配置
  local c="$1"
  if [ "$SRV_MODE" != docker ] && grep -Eq '^[[:space:]]*(http_addr|grpc_addr)[[:space:]]*=[[:space:]]*"(0\.0\.0\.0|\[::\])' "$c"; then
    warn "$c 监听所有网卡；在 grpc_tls = 0 且没有 TLS 反代时，客户端密码会以明文传输"
  fi
  if grep -Eq 'password[[:space:]]*=[[:space:]]*"(p[0-9]*|pp)"' "$c"; then
    warn "$c 仍包含上游的演示密码（p1/p2/…/pp），任何人都能用它们上报或注册。请删除或修改（ssr.sh $([ "$SRV_MODE" = docker ] && echo docker || echo server) edit）"
  fi
  if [ "$SRV_MODE" = docker ] && awk '/^[[:space:]]*\[/ { s = ($0 ~ /^[[:space:]]*\[log\]/) } s && /^[[:space:]]*enabled[[:space:]]*=[[:space:]]*true/ { f = 1 } END { exit !f }' "$c"; then
    warn "$c 开启了 [log] 通知：它把事件写进容器里的 log_dir，而容器根文件系统只读，服务端会启动失败。请关闭它，或把 log_dir 改成 /data/logs"
  fi
  if grep -Eq '^[[:space:]]*(jwt_secret|admin_pass)[[:space:]]*=[[:space:]]*""' "$c"; then
    warn "$c 的 admin_pass/jwt_secret 为空，每次重启都会随机生成。请设置固定的随机值，新版不会记录管理密码"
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
  else write_new_server_conf "$SERVER_CONF" "$SERVER_USER" "$http" "$grpc" native; fi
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

# 改写配置时保留原属主（手动部署的 Docker 配置可能属于普通用户）；原生服务端始终是 root
conf_owner() { if [ "$SRV_MODE" = docker ] && [ -f "$SRV_CONF" ]; then stat -c %u "$SRV_CONF"; else echo root; fi; }

# 检查配置文件：原生用已安装的 stat_server，Docker 用当前镜像
srv_conf_test() { # $1 配置文件
  if [ "$SRV_MODE" = docker ]; then docker_conf_test "$(compose_image "$DOCKER_DIR/compose.yaml")" "$1"
  else conf_test "$BIN_DIR/stat_server" "$1"; fi
}

srv_restart() {
  if [ "$SRV_MODE" = docker ]; then docker_restart
  else systemctl restart "$SERVER_UNIT" && wait_active "$SERVER_UNIT"; fi
}

# 配置刚改过、旧版本在 $SRV_CONF.bak：检查并重启，失败则还原
apply_server_conf_change() {
  if ! srv_conf_test "$SRV_CONF"; then
    cat "$WORK/conftest.log" >&2 || true
    mv -f "$SRV_CONF.bak" "$SRV_CONF"; die "配置检查没有通过，已还原"
  fi
  if { [ "$SRV_MODE" = docker ] && docker_installed; } || { [ "$SRV_MODE" = native ] && is_installed server; }; then
    if ! srv_restart; then
      mv -f "$SRV_CONF.bak" "$SRV_CONF"
      srv_restart || die "原配置已还原，但重启失败，请检查服务状态"
      die "服务端用新配置启动失败，已还原"
    fi
  fi
  rm -f "$SRV_CONF.bak"
}

# 按字符串比较，避免主机名中的点号被解释为正则通配符。
has_host_name() {
  awk -v name="$1" '
    /^[[:space:]]*\[/ { host = ($0 ~ /^[[:space:]]*\[\[hosts\]\]/) }
    host && /^[[:space:]]*name[[:space:]]*=/ {
      sub(/^[^=]*=[[:space:]]*/, "")
      if (index($0, "\"" name "\"") == 1 || index($0, "\047" name "\047") == 1) found=1
    }
    END { exit !found }
  ' "$SRV_CONF"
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
  [[ "$name" != *:* ]] || die "HTTP 主机名不能包含冒号"
  [ -z "$alias" ] || [[ "$alias" =~ ^[^\"\\]{1,64}$ ]] || die "alias 不能包含引号或反斜杠"
  [ -z "$loc" ] || [[ "$loc" =~ ^[^\"\\]{1,16}$ ]] || die "location 不能包含引号或反斜杠"
  if grep -Eq "^[[:space:]]*hosts[[:space:]]*=" "$SRV_CONF"; then
    die "$SRV_CONF 使用内联的 hosts = [...] 写法，请用 ssr.sh server edit 手动添加"
  fi
  if has_host_name "$name"; then die "主机 '$name' 已存在"; fi
  local pass; pass="$(gen_secret)"
  cp -p "$SRV_CONF" "$SRV_CONF.bak"
  {
    printf '\n[[hosts]]\nname = "%s"\npassword = "%s"\n' "$name" "$pass"
    [ -z "$alias" ] || printf 'alias = "%s"\n' "$alias"
    [ -z "$loc" ] || printf 'location = "%s"\n' "$loc"
  } >>"$SRV_CONF"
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
  ' "$SRV_CONF"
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
  ' "$SRV_CONF" >"$WORK/server.toml.new" || rc=$?
  if [ "$rc" = 3 ]; then
    if grep -Eq "^[[:space:]]*hosts[[:space:]]*=" "$SRV_CONF"; then
      die "主机 '$name' 写在内联的 hosts = [...] 里，请用 ssr.sh server edit 手动删除"
    fi
    die "没有找到主机 '$name'（ssr.sh server hosts 查看列表）"
  fi
  [ "$rc" = 0 ] || die "处理配置失败"
  confirm "删除主机 '$name'？它的客户端将无法再上报" n || die "已取消"
  cp -p "$SRV_CONF" "$SRV_CONF.bak"
  install -o "$(conf_owner)" -g "$SRV_GROUP" -m 0640 "$WORK/server.toml.new" "$SRV_CONF"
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
  cp "$SRV_CONF" "$tmp"
  while :; do
    if tty_ok; then "${edcmd[@]}" "$tmp" </dev/tty; else "${edcmd[@]}" "$tmp"; fi
    if cmp -s "$tmp" "$SRV_CONF"; then info "配置没有修改"; return 0; fi
    if srv_conf_test "$tmp"; then break; fi
    cat "$WORK/conftest.log" >&2
    warn "配置检查没有通过"
    if tty_ok && [ "$ASSUME_YES" != 1 ] && confirm "重新编辑？（选 n 放弃修改）" y; then continue; fi
    die "已放弃修改，原配置未动"
  done
  if tty_ok && command -v diff >/dev/null; then
    diff -u "$SRV_CONF" "$tmp" | sed -E 's/((password|admin_pass|jwt_secret)[[:space:]]*=[[:space:]]*)"[^"]*"/\1"***"/g' | head -60 >/dev/tty || true
  fi
  confirm "应用修改并重启服务端？" y || die "已放弃修改"
  lint_server_conf "$tmp"
  cp -p "$SRV_CONF" "$SRV_CONF.bak"
  install -o "$(conf_owner)" -g "$SRV_GROUP" -m 0640 "$tmp" "$SRV_CONF"
  apply_server_conf_change
  info "配置已更新"
}

server_show_admin() {
  need_server_conf
  local u p cmd=server
  if [ "$SRV_MODE" = docker ]; then cmd=docker; fi
  u="$(sed -nE 's/^[[:space:]]*admin_user[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$SRV_CONF" | head -1)"
  p="$(sed -nE 's/^[[:space:]]*admin_pass[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$SRV_CONF" | head -1)"
  printf '管理后台账号：%s\n' "${u:-admin}"
  if [ -n "$p" ]; then printf '管理后台密码：%s\n' "$p"
  else warn "没有读到固定的 admin_pass，请用 ssr.sh $cmd edit 设置管理密码"; fi
}

server_migrate() {
  if is_installed server; then die "已安装服务端，请使用 server edit"; fi
  [ -f "$OLD_SERVER_UNIT" ] || die "没有找到上游服务端 unit：$OLD_SERVER_UNIT"
  local old="" c stats=""
  for c in "${OLD_SERVER_CONFS[@]}"; do if [ -f "$c" ]; then old="$c"; break; fi; done
  [ -n "$old" ] || die "没有找到上游配置：${OLD_SERVER_CONFS[*]}"
  [ ! -f "$SERVER_CONF" ] || die "$SERVER_CONF 已存在，请先移走"
  download_verified stat_server
  ensure_server_user
  local bk; bk="$(backup_dir)"
  cp -p "$OLD_SERVER_UNIT" "$old" "$bk/"
  install -d -o root -g root -m 0755 "$CONF_DIR"
  local staged="$WORK/migrate.toml" od td
  cp "$old" "$staged"
  od="$(dirname "$old")"
  if grep -Eq '^[[:space:]]*grpc_tls[[:space:]]*=[[:space:]]*[12]' "$staged"; then
    td="$(toml_top_value "$staged" tls_dir)"; td="${td:-tls}"
    case "$td" in /*) ;; *) if [ -d "/opt/ServerStatus/$td" ]; then td="/opt/ServerStatus/$td"; else td="$od/$td"; fi ;; esac
    local certs=(server.pem server.key)
    if [ "$(toml_top_value "$staged" grpc_tls)" = 2 ]; then certs+=(ca.pem); fi
    for c in "${certs[@]}"; do [ -s "$td/$c" ] || die "缺少 TLS 文件 $td/$c，旧服务保持不变"; done
    install -d -o root -g "$SERVER_USER" -m 0750 "$CONF_DIR/tls"
    for c in "${certs[@]}"; do
      if ! [ "$td/$c" -ef "$CONF_DIR/tls/$c" ]; then
        install -o root -g "$SERVER_USER" -m 0640 "$td/$c" "$CONF_DIR/tls/$c"
      fi
    done
    set_toml_top "$staged" tls_dir "\"$CONF_DIR/tls\""
  fi
  conf_test "$DL_FILE" "$staged" || die "旧配置未通过新版检查，未停止旧服务"
  # status.sh 的工作目录是 /opt/ServerStatus，配置可能放在其 server 子目录。
  for c in /opt/ServerStatus/stats.json "$od/stats.json"; do
    if [ -f "$c" ]; then stats="$c"; break; fi
  done
  install -d -o "$SERVER_USER" -g "$SERVER_USER" -m 0750 "$STATE_DIR"
  if [ -e "$STATE_DIR/stats.json" ]; then cp -p "$STATE_DIR/stats.json" "$bk/stats.json.prev"; fi
  install -o root -g "$SERVER_USER" -m 0640 "$staged" "$SERVER_CONF"
  lint_server_conf "$SERVER_CONF"
  install_binary stat_server "$DL_FILE"
  write_server_unit
  # 停止旧进程后才复制，避免读到写了一半的 JSON。
  if systemctl stop stat_server.service &&
     { [ -z "$stats" ] || install -o "$SERVER_USER" -g "$SERVER_USER" -m 0600 "$stats" "$STATE_DIR/stats.json"; } &&
     start_unit server; then
    if [ -n "$stats" ]; then info "已迁移流量统计 $stats"; fi
    systemctl disable stat_server.service
    mv -f "$OLD_SERVER_UNIT" "$bk/stat_server.service.removed"
    systemctl daemon-reload
    info "迁移完成。备份在 $bk。/opt/ServerStatus/server 保持原样，确认无误后可手动删除。"
  else
    warn "新服务端启动失败，正在恢复旧服务"
    systemctl disable --now "$SERVER_UNIT" || die "无法停用新服务端，请检查服务状态"
    mv -f "$UNIT_DIR/$SERVER_UNIT" "$bk/$SERVER_UNIT.failed"
    systemctl daemon-reload
    mv -f "$SERVER_CONF" "$bk/server.toml.failed"
    if [ -f "$bk/stats.json.prev" ]; then cp -p "$bk/stats.json.prev" "$STATE_DIR/stats.json"
    elif [ -f "$STATE_DIR/stats.json" ]; then mv "$STATE_DIR/stats.json" "$bk/stats.json.failed"; fi
    systemctl start stat_server.service && wait_active stat_server.service || die "旧服务端恢复失败，备份在 $bk"
    die "迁移已回退"
  fi
}

# ----------------------------------------------------------------------------- Docker 服务端

DC=()
need_docker() {
  [ ${#DC[@]} -eq 0 ] || return 0
  command -v docker >/dev/null || die "没有找到 docker。Debian：apt install docker.io docker-compose（或按 docs.docker.com 安装 Docker Engine）"
  docker info >/dev/null 2>&1 || die "无法连接 Docker 服务（systemctl start docker？）"
  if docker compose version >/dev/null 2>&1; then DC=(docker compose)
  elif command -v docker-compose >/dev/null && grep -Eq 'version v?2\.' <<<"$(docker-compose version 2>/dev/null)"; then DC=(docker-compose)
  else die "没有 Docker Compose v2（Debian：apt install docker-compose；Docker 官方源：apt install docker-compose-plugin）"; fi
  [[ "$SSR_IMAGE" =~ ^[a-z0-9.-]+(:[0-9]+)?(/[a-z0-9._-]+)+$ ]] || die "SSR_IMAGE 格式不对：$SSR_IMAGE"
  valid_docker_dir "$DOCKER_DIR" || die "Docker 部署目录不合适：$DOCKER_DIR"
}

valid_docker_dir() { [[ "$1" =~ ^/[A-Za-z0-9._/-]+$ ]] && [[ "$1" != *..* ]] && [ "$1" != / ]; }

docker_installed() { [ -f "$DOCKER_DIR/compose.yaml" ]; }

use_docker_server() { need_docker; SRV_MODE=docker; SRV_CONF="$DOCKER_DIR/config.toml"; SRV_GROUP="$DOCKER_UID"; }

dc() { "${DC[@]}" --project-directory "$DOCKER_DIR" -f "$DOCKER_DIR/compose.yaml" "$@"; }

compose_image() { sed -nE 's/^[[:space:]]*image:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' "$1" | head -1; }

image_tag() { local r="${1%@*}"; printf '%s' "${r##*:}"; }

ctr_state() { docker inspect -f '{{.State.Status}}' "$DOCKER_CTR" 2>/dev/null || echo "未创建"; }

# 镜像里的 stat_server 必须与该 Release 的 SHA256SUMS 一致（SHA256SUMS 直接取自 github.com）；
# 有已登录的 gh 时再校验镜像的构建证明。
verify_image() { # $1 仓库:tag@sha256:…, $2 sha256:…
  local ref="$1" digest="$2" cid want have
  want="$(expected_sha stat_server)"
  cid="$(docker create --pull never "$ref")"
  if ! docker cp "$cid:/usr/local/bin/stat_server" "$WORK/image.stat_server" >/dev/null 2>&1; then
    docker rm -f "$cid" >/dev/null 2>&1 || true
    die "无法从镜像中取出 /usr/local/bin/stat_server"
  fi
  docker rm -f "$cid" >/dev/null
  have="$(sha256sum "$WORK/image.stat_server" | cut -d' ' -f1)"; rm -f "$WORK/image.stat_server"
  [ "$have" = "$want" ] || die "镜像里的 stat_server 与 $TAG 的 SHA256SUMS 不一致（$have，应为 $want）"
  info "镜像内 stat_server 的 SHA-256 与 Release 校验和一致：$want"
  [ "$SSR_ATTEST" = 0 ] && return 0
  if command -v gh >/dev/null && gh auth status >/dev/null 2>&1; then
    gh attestation verify "oci://$SSR_IMAGE@$digest" --repo "$SSR_REPO" \
        --signer-workflow "$SSR_REPO/.github/workflows/build.yml" >/dev/null 2>"$WORK/attest.err" \
      || { cat "$WORK/attest.err" >&2; die "镜像构建证明校验失败：$SSR_IMAGE@$digest"; }
    info "镜像构建证明校验通过（$SSR_REPO build.yml）"
  elif [ "$SSR_ATTEST" = 1 ]; then
    die "SSR_ATTEST=1，但没有找到已登录的 gh"
  fi
}

# 拉取 SSR_VERSION 对应的镜像，校验后返回固定到 digest 的引用 -> D_REF
D_REF=""
docker_pull_release() {
  resolve_release
  local ref="$SSR_IMAGE:$TAG" digest
  info "拉取镜像 $ref"
  docker pull -q "$ref" >/dev/null \
    || die "拉取 $ref 失败。镜像是否公开？早于镜像发布的版本没有镜像（ssr.sh releases 查看版本）"
  digest="$(docker image inspect -f '{{range .RepoDigests}}{{println .}}{{end}}' "$ref" \
    | awk -v p="$SSR_IMAGE@" 'index($0, p) == 1 { print substr($0, length(p) + 1); exit }')"
  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || die "无法取得 $ref 的 digest"
  verify_image "$ref@$digest" "$digest"
  D_REF="$ref@$digest"
}

# 用指定镜像检查配置：与正式运行相同的用户和限制，不联网
docker_conf_test() { # $1 镜像, $2 配置文件
  local t="$DOCKER_DIR/.conftest.toml" rc=0
  mkwork
  # 正在使用的配置直接挂载（连权限一起检查）；编辑中的临时文件复制一份再挂载
  if [ "$2" -ef "$DOCKER_DIR/config.toml" ]; then t="$2"
  else install -o root -g "$DOCKER_UID" -m 0640 "$2" "$t"; fi
  ( set +e; trap - ERR
    docker run --rm --pull never --network none --read-only --cap-drop ALL \
      --security-opt no-new-privileges --user "$DOCKER_UID:$DOCKER_UID" \
      -v "$t:/config/config.toml:ro" "$1" -t -c /config/config.toml
    exit $? ) >"$WORK/conftest.log" 2>&1 || rc=$?
  rm -f "$DOCKER_DIR/.conftest.toml"
  return "$rc"
}

docker_wait_running() {
  local i s1 s2
  for i in 1 2 3 4 5 6 7 8 9 10; do
    sleep 1
    s1="$(docker inspect -f '{{.State.Status}} {{.State.StartedAt}}' "$DOCKER_CTR" 2>/dev/null || true)"
    if [ "${s1%% *}" = running ]; then
      # 几秒后仍是同一次启动，说明没有启动即崩溃
      sleep 3
      s2="$(docker inspect -f '{{.State.Status}} {{.State.StartedAt}}' "$DOCKER_CTR" 2>/dev/null || true)"
      [ "$s1" = "$s2" ] && return 0
    fi
  done
  return 1
}

docker_show_fail() { docker logs --tail 30 "$DOCKER_CTR" >&2 2>&1 || true; }

docker_start() { # 按 compose.yaml 创建/更新容器并等待它稳定运行
  dc up -d --remove-orphans || { docker_show_fail; return 1; }
  if docker_wait_running; then info "Docker 服务端已运行（容器 $DOCKER_CTR，$(image_tag "$(compose_image "$DOCKER_DIR/compose.yaml")")）"
  else docker_show_fail; return 1; fi
}

docker_restart() { dc restart >/dev/null 2>&1 && docker_wait_running; }

# 修改 TOML 顶层（第一个 [表] 之前）的键；没有就加上
set_toml_top() { # 文件 键 值（已带引号）
  local f="$1" k="$2" v="$3"
  awk -v k="$k" -v v="$v" '
    !intab && /^[[:space:]]*\[/ { intab = 1; if (!done) { print k " = " v; done = 1 } }
    !intab && $0 ~ ("^[[:space:]]*" k "[[:space:]]*=") { if (!done) { print k " = " v; done = 1 }; next }
    { print }
    END { if (!done) print k " = " v }
  ' "$f" >"$f.tmp"
  cat "$f.tmp" >"$f"; rm -f "$f.tmp"
}

toml_top_value() { # 文件 键 -> 顶层键的值（去掉引号）
  awk -v k="$2" '
    /^[[:space:]]*\[/ { exit }
    $0 ~ ("^[[:space:]]*" k "[[:space:]]*=") { v = $0; sub(/^[^=]*=[[:space:]]*/, "", v); sub(/[[:space:]]*(#.*)?$/, "", v); gsub(/"/, "", v); print v; exit }
  ' "$1"
}

# 导入已有配置：主机、分组、密码、通知等保持不变，只改监听方式
docker_import_conf() { # $1 来源配置
  local src="$1" dst="$DOCKER_DIR/config.toml" t="$DOCKER_DIR/.config.toml.new" og ot
  og="$(toml_top_value "$src" grpc_addr)"; ot="$(toml_top_value "$src" grpc_tls)"
  install -o root -g "$DOCKER_UID" -m 0640 "$src" "$t"
  set_toml_top "$t" http_addr '"0.0.0.0:8080"'
  set_toml_top "$t" grpc_addr '"127.0.0.1:9394"'
  set_toml_top "$t" grpc_tls 0
  mv -f "$t" "$dst"
  info "已导入 $src → $dst（http_addr 改为容器内的 0.0.0.0:8080；gRPC 只在容器内监听；grpc_tls 关闭）"
  case "${og:-0.0.0.0:9394}" in
    127.0.0.1:*|localhost:*|"[::1]:"*) ;;
    *) warn "原配置的 gRPC 对外提供服务（${og:-0.0.0.0:9394}${ot:+，grpc_tls=$ot}）。Docker 部署只经反代提供 HTTP，用 grpc:// 或 grpcs:// 上报的客户端需要改地址：
  sudo bash ssr.sh client reconfig --addr https://你的域名/report" ;;
  esac
}

docker_import_stats() {
  local d st
  d="$(dirname "$1")"
  local sources=("$d/stats.json")
  case "$1" in
    "$SERVER_CONF") sources+=("$STATE_DIR/stats.json") ;;
    /opt/ServerStatus/server/config.toml) sources+=(/opt/ServerStatus/stats.json) ;;
  esac
  for st in "${sources[@]}"; do
    if [ -f "$st" ]; then
      install -o "$DOCKER_UID" -g "$DOCKER_UID" -m 0600 "$st" "$DOCKER_DIR/data/stats.json"
      info "已复制流量统计 $st"
      break
    fi
  done
}

docker_proxy_networks() { # 候选网络：约定的 dockernetwork/safernet，以及 NPM 容器所在的自定义网络
  local id n
  {
    for n in dockernetwork safernet; do
      if docker network inspect "$n" >/dev/null 2>&1; then echo "$n"; fi
    done
    docker ps --format '{{.ID}} {{.Image}}' | awk '$2 ~ /nginx-proxy-manager/ { print $1 }' | while read -r id; do
      docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$id"
    done
  } | grep -Ev '^(bridge|host|none)?$' | awk '!seen[$0]++' || true
}

net_hint() { # 网络的说明
  case "$1" in
    dockernetwork) echo "普通服务网络（推荐）" ;;
    safernet) echo "敏感服务网络：与其他被反代的容器隔离" ;;
    *) echo "Nginx Proxy Manager 所在的网络" ;;
  esac
}

port_busy() { # $1 端口
  command -v ss >/dev/null || return 1
  [ -n "$(ss -Hltn "( sport = :$1 )" 2>/dev/null)" ]
}

valid_tz() { [[ "$1" =~ ^[A-Za-z0-9_+/-]{1,64}$ ]]; }

write_compose() { # $1 镜像引用, $2 网络名（或空）, $3 端口绑定（或空）, $4 时区
  local f="$DOCKER_DIR/compose.yaml"
  {
    cat <<YAML
# ServerStatus-Rust 服务端。由 ssr.sh 生成（github.com/$SSR_REPO），也可以手动修改。
#   配置 ./config.toml（含密码：root:$DOCKER_UID 0640，只读挂载）；数据 ./data（stats.json，月流量基数）
#   升级：ssr.sh docker upgrade（先用新镜像检查配置）；或改下面的 tag 后 docker compose pull && docker compose up -d
#   gRPC 不对外；客户端上报地址 https://<你的域名>/report
name: serverstatus

x-logging: &default-logging
  driver: local
  options:
    max-size: "10m"
    max-file: "3"

services:
  server:
    # 固定到具体版本，不跟随 latest；Watchtower 不会自动更新它（见下方 labels）
    image: $1
    container_name: $DOCKER_CTR
    restart: unless-stopped
    user: "$DOCKER_UID:$DOCKER_UID"
    working_dir: /data
    read_only: true
    cap_drop: [ALL]
    security_opt: ["no-new-privileges:true"]
    tmpfs: ["/tmp:size=16m,mode=1777"]
    pids_limit: 128
    mem_limit: 256m
    environment:
      TZ: $4 # 改成你的时区
    volumes:
      - ./config.toml:/config/config.toml:ro
      - ./data:/data
    labels:
      - "com.centurylinklabs.watchtower.enable=false"
    logging: *default-logging
YAML
    if [ -n "$2" ]; then
      printf '    networks:\n      - %s\n\nnetworks:\n  %s:\n    external: true\n' "$2" "$2"
    else
      printf '    ports:\n      - "%s:8080"\n' "$3"
    fi
  } >"$f.tmp"
  chmod 0644 "$f.tmp"
  mv -f "$f.tmp" "$f"
}

docker_smoke() { # 从宿主机直接访问容器，确认 HTTP 服务正常
  local ip code
  command -v curl >/dev/null || return 0
  ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' "$DOCKER_CTR" 2>/dev/null | awk '{ print $1 }')"
  [ -n "$ip" ] || return 0
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$ip:8080/" || true)"
  if [ "$code" = 200 ]; then info "容器的 HTTP 服务正常（$ip:8080）"
  else warn "访问容器 http://$ip:8080/ 返回 ${code:-无响应}"; fi
}

docker_init() {
  local dir="" from="" net="" port="" tz="Asia/Singapore" nets=() c opts=() bind="" created_dir=0 hp owner=root npm_ip
  while [ $# -gt 0 ]; do
    case "$1" in
      --from|--network|--port|--tz)
        [ $# -ge 2 ] || die "$1 后面缺少值"
        case "$1" in --from) from="$2" ;; --network) net="$2" ;; --port) port="$2" ;; --tz) tz="$2" ;; esac
        shift 2 ;;
      --*) die "未知参数：$1" ;;
      *) [ -z "$dir" ] || die "多余的参数：$1"; dir="$1"; shift ;;
    esac
  done
  [ -z "$net" ] || [ -z "$port" ] || die "--network 和 --port 只能二选一"
  valid_tz "$tz" || die "时区格式不对：$tz"
  if [ -n "$dir" ]; then
    case "$dir" in /*) ;; *) dir="$(pwd -P)/$dir" ;; esac
    DOCKER_DIR="${dir%/}"
  fi
  need_docker
  use_docker_server
  if docker_installed; then die "$DOCKER_DIR 已经有部署（ssr.sh docker status / upgrade）"; fi
  if [ -e "$DOCKER_DIR/config.toml" ] || [ -L "$DOCKER_DIR/config.toml" ]; then die "$DOCKER_DIR/config.toml 已存在，请先移走或改用空目录"; fi
  if [ -L "$DOCKER_DIR/data" ] || [ -e "$DOCKER_DIR/data/stats.json" ] || [ -L "$DOCKER_DIR/data/stats.json" ]; then
    die "$DOCKER_DIR/data 是符号链接或已有 stats.json，请先备份并改用空目录"
  fi
  if docker inspect "$DOCKER_CTR" >/dev/null 2>&1; then die "已有名为 $DOCKER_CTR 的容器，请先删除它"; fi
  info "部署目录：$DOCKER_DIR"

  # 配置来源
  if [ -z "$from" ] && tty_ok && [ "$ASSUME_YES" != 1 ]; then
    for c in "$SERVER_CONF" "${OLD_SERVER_CONFS[@]}"; do
      if [ -f "$c" ]; then
        if confirm "检测到本机已有服务端配置 $c，导入它（主机和密码保持不变）？" y; then from="$c"; fi
        break
      fi
    done
  fi
  if [ -n "$from" ]; then
    [ -f "$from" ] || die "找不到 $from"
    from="$(readlink -f -- "$from")"
  fi

  # 反代方式：默认加入已有的 dockernetwork，由 NPM 用容器名反代，不映射端口
  if [ -z "$net" ] && [ -z "$port" ]; then
    mapfile -t nets < <(docker_proxy_networks)
    if tty_ok && [ "$ASSUME_YES" != 1 ]; then
      tty_print '反代方式（Nginx Proxy Manager 用容器名 %s 访问它）：\n' "$DOCKER_CTR"
      for c in "${nets[@]}"; do opts+=("加入网络 $c（$(net_hint "$c")）"); done
      opts+=("加入其他已有的 Docker 网络")
      opts+=("不加入网络，只映射到宿主机 127.0.0.1（由宿主机上的 nginx/Caddy/aaPanel 反代）")
      choose "请选择" "${opts[@]}"
      if [ "$CHOICE" -le ${#nets[@]} ]; then net="${nets[CHOICE-1]}"
      elif [ "$CHOICE" -eq $((${#nets[@]} + 1)) ]; then
        docker network ls --format '  {{.Name}}' | grep -Ev '^  (bridge|host|none)$' >/dev/tty || true
        ask_required "网络名"; net="$ANSWER"
      else
        ask "映射到宿主机的端口" 8080; port="$ANSWER"
      fi
    elif [ ${#nets[@]} -gt 0 ]; then
      net="${nets[0]}"; info "使用 Docker 网络 $net"
    else
      die "没有找到 dockernetwork 或 Nginx Proxy Manager 所在的网络。请用 --network 网络名 指定，或用 --port 8080 只映射到本机"
    fi
  fi
  if [ -n "$net" ]; then
    [[ "$net" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$ ]] || die "网络名不合法：$net"
    docker network inspect "$net" >/dev/null 2>&1 || die "Docker 网络 $net 不存在（docker network ls 查看）"
  else
    if [[ "$port" =~ ^[0-9]+$ ]]; then bind="127.0.0.1:$port"; else bind="$port"; fi
    valid_listen "$bind" || die "--port 应为 端口 或 地址:端口"
    hp="${bind##*:}"
    [ "$hp" -ge 1 ] && [ "$hp" -le 65535 ] || die "端口不对：$hp"
    case "$bind" in 127.0.0.1:*|"[::1]:"*) ;;
      *) warn "端口映射到 $bind：Docker 发布的端口会绕过 ufw/firewalld，能访问这个地址的人都能直连（明文 HTTP）。一般只应映射到 127.0.0.1" ;;
    esac
    if port_busy "$hp"; then die "端口 $hp 已被占用（本机的原生服务端？）。换一个：--port 8081"; fi
  fi

  docker_pull_release

  if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && id "$SUDO_USER" >/dev/null 2>&1; then owner="$SUDO_USER"; fi
  if [ ! -d "$DOCKER_DIR" ]; then created_dir=1; fi
  if [ "$created_dir" = 1 ]; then
    # 上一级（通常是 ~/docker）也归该用户，之后可以在里面放其他项目
    if [ ! -d "$(dirname "$DOCKER_DIR")" ]; then install -d -o "$owner" -g "$(id -gn "$owner")" -m 0755 "$(dirname "$DOCKER_DIR")"; fi
    install -d -o "$owner" -g "$(id -gn "$owner")" -m 0755 "$DOCKER_DIR"
  fi
  if [ -n "$from" ]; then docker_import_conf "$from"
  else write_new_server_conf "$SRV_CONF" "$DOCKER_UID" "0.0.0.0:8080" "127.0.0.1:9394" docker; fi
  lint_server_conf "$SRV_CONF"
  if ! docker_conf_test "$D_REF" "$SRV_CONF"; then
    cat "$WORK/conftest.log" >&2 || true
    rm -f "$SRV_CONF"
    if [ "$created_dir" = 1 ]; then rmdir "$DOCKER_DIR" 2>/dev/null || true; fi
    die "配置检查没有通过（${from:+导入的 }$SRV_CONF），没有启动容器"
  fi
  # 配置验证完成后才允许修改数据目录。
  install -d -o "$DOCKER_UID" -g "$DOCKER_UID" -m 0700 "$DOCKER_DIR/data"
  if [ -n "$from" ]; then docker_import_stats "$from"; fi
  write_compose "$D_REF" "$net" "$bind" "$tz"
  chown "$owner":"$(id -gn "$owner")" "$DOCKER_DIR/compose.yaml"
  install -d -o root -g root -m 0755 "$CONF_DIR"
  printf '%s\n' "$DOCKER_DIR" >"$DOCKER_DIR_FILE"; chmod 0644 "$DOCKER_DIR_FILE"
  docker_start || die "容器没能保持运行，请看上面的日志（配置在 $DOCKER_DIR）"
  docker_smoke
  if [ -n "$net" ]; then
    npm_ip="$(docker network inspect "$net" -f '{{range .Containers}}{{.Name}} {{.IPv4Address}}{{"\n"}}{{end}}' 2>/dev/null \
      | awk '$1 ~ /npm|nginx-proxy-manager|proxy/ { sub(/\/.*/, "", $2); print $1 " " $2; exit }')"
    cat >&2 <<TXT

下一步：
  1. Nginx Proxy Manager${npm_ip:+（$npm_ip）} → Proxy Hosts → Add Proxy Host：
     Domain 填你的域名；Scheme http，Forward Hostname $DOCKER_CTR，Forward Port 8080；
     Websockets 不用开；打开 Block Common Exploits；
     SSL 页选 Cloudflare 源站证书（Custom），打开 Force SSL 和 HTTP/2。
  2. Cloudflare：橙云，SSL/TLS 设为 Full (strict)；Bot Fight Mode 可能拦截客户端对 /report 的上报，
     需要为 /report 加 WAF 跳过规则（见 deploy/docker/README.md）。
TXT
  else
    cat >&2 <<TXT

下一步：
  1. 让宿主机上的反代（nginx/Caddy/aaPanel）把 https://你的域名 转发到 http://$bind 。
  2. 经过 Cloudflare 时：SSL/TLS 设为 Full (strict)；为 /report 加 WAF 跳过规则（见 deploy/docker/README.md）。
TXT
  fi
  cat >&2 <<TXT
  3. 添加主机：sudo bash ssr.sh docker add-host <名字>${from:+（导入的主机已经在配置里：ssr.sh docker hosts）}
  4. 客户端上报地址：https://你的域名/report
     新客户端：sudo bash ssr.sh client install --addr https://你的域名/report --user <名字>
     已有客户端：sudo bash ssr.sh client reconfig --addr https://你的域名/report
  管理后台账号：sudo bash ssr.sh docker show-admin
  日常命令：cd $DOCKER_DIR && docker compose logs（或 ssr.sh docker status / logs / upgrade）
TXT
  if is_installed server; then
    warn "本机还装着原生服务端（$SERVER_UNIT）。确认 Docker 版正常、客户端都已切换后，可执行：sudo bash ssr.sh server uninstall"
  fi
}

docker_upgrade() {
  local f="$DOCKER_DIR/compose.yaml" cur
  cur="$(compose_image "$f")"
  docker_pull_release
  if [ "${cur#*@}" = "${D_REF#*@}" ]; then info "Docker 服务端已是 $TAG"; return 0; fi
  if ! docker_conf_test "$D_REF" "$SRV_CONF"; then
    cat "$WORK/conftest.log" >&2 || true
    die "新镜像（$TAG）不接受 $SRV_CONF，没有升级"
  fi
  cp -p "$f" "$f.prev"
  sed -i -E "s|^([[:space:]]*image:[[:space:]]*).*|\\1$D_REF|" "$f"
  if docker_start; then
    info "Docker 服务端已从 $(image_tag "$cur") 升级到 $TAG（ssr.sh docker rollback 可回到上一版）"
  else
    warn "新版本启动失败，正在回滚"
    mv -f "$f.prev" "$f"
    docker_start || die "升级失败，回到 $(image_tag "$cur") 后也没能启动，请检查配置和上面的日志"
    die "升级失败，已回滚到 $(image_tag "$cur")"
  fi
}

docker_rollback() {
  local f="$DOCKER_DIR/compose.yaml" prev cur
  [ -f "$f.prev" ] || die "没有可回滚的旧版本（ssr.sh docker upgrade 之后才会有 compose.yaml.prev）"
  prev="$(compose_image "$f.prev")"; cur="$(compose_image "$f")"
  docker image inspect "$prev" >/dev/null 2>&1 || docker pull -q "$prev" >/dev/null || die "无法获取旧镜像 $prev"
  if ! docker_conf_test "$prev" "$SRV_CONF"; then
    cat "$WORK/conftest.log" >&2 || true
    die "旧镜像（$(image_tag "$prev")）不接受当前配置，没有回滚"
  fi
  # 交换 compose.yaml 与 compose.yaml.prev：再回滚一次就回到新版本
  mv -f "$f" "$f.tmp"; mv -f "$f.prev" "$f"; mv -f "$f.tmp" "$f.prev"
  docker_start || die "旧版本没能保持运行（可再执行一次 ssr.sh docker rollback 回到 $(image_tag "$cur")）"
  info "Docker 服务端已回滚到 $(image_tag "$prev")"
}

docker_status() {
  local f="$DOCKER_DIR/compose.yaml" net ports
  echo "部署目录：$DOCKER_DIR"
  echo "镜像：$(compose_image "$f")"
  [ ! -f "$f.prev" ] || echo "上一版本：$(compose_image "$f.prev")（ssr.sh docker rollback）"
  net="$(awk '/^networks:/ { n = 1; next } n && /^  [A-Za-z0-9]/ { sub(/:.*/, ""); sub(/^ +/, ""); print; exit }' "$f")"
  ports="$(awk '/^[[:space:]]*ports:/ { p = 1; next } p && /- / { gsub(/[" -]/, ""); print; exit }' "$f")"
  if [ -n "$net" ]; then echo "反代：加入 Docker 网络 $net，反代目标 http://$DOCKER_CTR:8080"
  else echo "反代：映射到宿主机 ${ports%:8080}"; fi
  echo "容器：$(state_zh "$(ctr_state)")"
  docker inspect -f '加固：用户 {{.Config.User}}，只读根文件系统 {{.HostConfig.ReadonlyRootfs}}，去掉的权限 {{.HostConfig.CapDrop}}，{{.HostConfig.SecurityOpt}}，内存上限 {{.HostConfig.Memory}}，进程数上限 {{.HostConfig.PidsLimit}}' "$DOCKER_CTR" 2>/dev/null || true
  docker ps -a --filter "name=^/${DOCKER_CTR}\$" --format '运行：{{.Status}}' || true
}

docker_logs() { # [-n N]
  local n=""
  if [ $# -gt 0 ]; then
    [ "$1" = -n ] && [ $# -eq 2 ] && [[ "$2" =~ ^[0-9]+$ ]] || die "用法：ssr.sh docker logs [-n 行数]"
    n="$2"
  fi
  if [ -n "$n" ]; then docker logs --tail "$n" "$DOCKER_CTR" 2>&1
  else info "持续显示日志，按 Ctrl-C 退出"; docker logs -f --tail 30 "$DOCKER_CTR" 2>&1; fi
}

docker_uninstall() { # purge(0|1)
  local bk ids
  dc down --remove-orphans || true
  if [ "$1" = 1 ]; then
    bk="$(backup_dir)"
    mv -f "$DOCKER_DIR" "$bk/docker"
    rm -f "$DOCKER_DIR_FILE"
    ids="$(docker image ls -q "$SSR_IMAGE" | sort -u)"
    if [ -n "$ids" ]; then
      # shellcheck disable=SC2086 # 镜像 ID 列表
      docker image rm -f $ids >/dev/null || warn "部分镜像没能删除（docker image ls $SSR_IMAGE）"
    fi
    info "Docker 服务端已删除；部署目录（含配置和密码）已移到 $bk/docker（仅 root 可读，确认不需要后可删除）"
  else
    info "容器已删除；配置保留在 $DOCKER_DIR（ssr.sh docker up 可重新启动，加 --purge 一并移走）"
  fi
}

docker_cmd() { # 子命令 参数...
  local sub="${1:-}"; [ $# -eq 0 ] || shift
  case "$sub" in
    init|install) docker_init "$@"; return ;;
    "") usage; die "请写明 docker 的子命令，例如 ssr.sh docker init" ;;
  esac
  use_docker_server
  case "$sub" in
    add-host|hosts|list-hosts|remove-host|del-host|edit|show-admin|admin) component_cmd server "$sub" "$@" ;;
    status) need_installed docker; docker_status ;;
    up) need_installed docker; docker_start || die "容器没能保持运行" ;;
    down) need_installed docker; dc down --remove-orphans; info "容器已停止并删除（配置保留，ssr.sh docker up 可再次启动）" ;;
    upgrade|rollback|restart|start|stop|logs|uninstall) multi_cmd "$sub" docker "$@" ;;
    *) usage; die "未知命令：docker $sub" ;;
  esac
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
  start_unit "$1" || die "已恢复旧二进制，但 $1 未能启动，请检查日志"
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
    client:migrate)
      if [ "${1:-}" = --skip-probe ]; then SKIP_PROBE=1; shift; fi
      [ $# -eq 0 ] || die "用法：client migrate [--skip-probe]"
      client_migrate ;;
    client:reconfig) client_reconfig "$@" ;;
    client:test) client_test ;;
    server:install) server_install "$@" ;;
    server:migrate) server_migrate ;;
    server:add-host) select_server_mode; server_add_host "$@" ;;
    server:hosts|server:list-hosts) select_server_mode; server_hosts ;;
    server:remove-host|server:del-host) select_server_mode; server_remove_host "$@" ;;
    server:edit) select_server_mode; server_edit ;;
    server:show-admin|server:admin) select_server_mode; server_show_admin ;;
    *:upgrade|*:rollback|*:restart|*:start|*:stop|*:logs|*:uninstall) multi_cmd "$sub" "$c" "$@" ;;
    *) usage; die "未知命令：$c $sub" ;;
  esac
}

# upgrade/rollback/restart/start/stop/logs/uninstall：可指定组件，否则作用于已安装的组件
multi_cmd() { # 命令 [client|server|docker] 参数...
  local cmd="$1" comps=() explicit=0 purge=0 rest=() natives=() c q; shift
  if [ $# -gt 0 ] && { [ "$1" = client ] || [ "$1" = server ] || [ "$1" = docker ]; }; then comps=("$1"); explicit=1; shift; fi
  for c in "$@"; do
    case "$c" in --purge) purge=1 ;; *) rest+=("$c") ;; esac
  done
  if [ "$explicit" = 0 ]; then
    for c in client server docker; do if is_installed "$c"; then comps+=("$c"); fi; done
    [ ${#comps[@]} -gt 0 ] || die "本机还没有安装 client、server，也没有 Docker 部署的服务端"
  fi
  for c in "${comps[@]}"; do if [ "$c" = docker ]; then use_docker_server; fi; done
  case "$cmd" in
    upgrade)
      [ ${#rest[@]} -eq 0 ] || die "未知参数：${rest[*]}"
      for c in "${comps[@]}"; do
        if [ "$c" = docker ]; then need_installed docker; docker_upgrade; else component_upgrade "$c"; fi
      done ;;
    rollback)
      for c in "${comps[@]}"; do need_installed "$c"; done
      confirm "把 ${comps[*]} 回滚到上一个版本？" n || die "已取消"
      for c in "${comps[@]}"; do
        if [ "$c" = docker ]; then docker_rollback; else component_rollback "$c"; fi
      done ;;
    restart|start)
      for c in "${comps[@]}"; do
        need_installed "$c"
        if [ "$c" = docker ]; then
          if [ "$cmd" = restart ] && [ "$(ctr_state)" = running ]; then dc restart || die "Docker 服务端重启失败"; fi
          docker_start || die "Docker 服务端没能保持运行"
        else start_unit "$c" || die "$c 没能保持运行"; fi
      done ;;
    stop)
      for c in "${comps[@]}"; do
        if [ "$c" = docker ]; then need_installed docker; dc stop; else systemctl stop "$(comp_unit "$c")"; fi
        info "$c 已停止"
      done ;;
    logs)
      if [ ${#comps[@]} -eq 1 ] && [ "${comps[0]}" = docker ]; then need_installed docker; docker_logs "${rest[@]}"; return; fi
      for c in "${comps[@]}"; do if [ "$c" != docker ]; then natives+=("$c"); fi; done
      if [ ${#natives[@]} -lt ${#comps[@]} ]; then info "Docker 服务端的日志请用：ssr.sh docker logs"; fi
      component_logs "${natives[@]}" "${rest[@]}" ;;
    uninstall)
      [ ${#rest[@]} -eq 0 ] || die "未知参数：${rest[*]}"
      if [ "$explicit" = 0 ] && [ ${#comps[@]} -gt 1 ]; then
        [ "$ASSUME_YES" != 1 ] || die "本机装有多个组件（${comps[*]}），请写明：ssr.sh -y uninstall client|server|docker"
        choose "卸载哪个" "${comps[@]}" "全部"
        if [ "$CHOICE" -le ${#comps[@]} ]; then comps=("${comps[CHOICE-1]}"); fi
      fi
      for c in "${comps[@]}"; do need_installed "$c"; done
      q="卸载 ${comps[*]}"
      if [ "$purge" = 1 ]; then q+="，并把配置（含密码）移到 $BACKUP_ROOT"; fi
      confirm "$q？" n || die "已取消"
      for c in "${comps[@]}"; do
        if [ "$c" = docker ]; then docker_uninstall "$purge"; else component_uninstall "$c" "$purge"; fi
      done ;;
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
      elif [ "$v" = "$ltag" ]; then upd="与 $ltag 当前的发布文件不同（该版本被重新构建过，ssr.sh upgrade 可更新）"
      else upd="可升级到 $ltag（ssr.sh upgrade）"; fi
      printf '  %-7s %-20s %-6s %s\n' "$c" "$v" "$(state_zh "$st")" "$upd"
    else
      printf '  %-7s 未安装\n' "$c"
    fi
  done
  if docker_installed; then
    v="$(image_tag "$(compose_image "$DOCKER_DIR/compose.yaml")")"
    if command -v docker >/dev/null && st="$(docker inspect -f '{{.State.Status}}' "$DOCKER_CTR" 2>/dev/null)"; then st="$(state_zh "$st")"
    elif [ "$(id -u)" -ne 0 ]; then st="需 root 查看"; else st="未创建"; fi
    if [ -z "$ltag" ]; then upd="无法判断是否最新"
    elif [ "$v" = "$ltag" ]; then upd="已是最新"
    else upd="可升级到 $ltag（ssr.sh docker upgrade）"; fi
    printf '  %-7s %-20s %-6s %s\n' docker "$v" "$st" "$upd"
    [ -n "$brief" ] || printf '          部署目录 %s，容器 %s（详情：ssr.sh docker status）\n' "$DOCKER_DIR" "$DOCKER_CTR"
  fi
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
  if docker_installed; then echo "Docker 服务端：$(image_tag "$(compose_image "$DOCKER_DIR/compose.yaml")")（$DOCKER_DIR）"; fi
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
  if is_installed client || is_installed server || is_installed docker; then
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
 16) 卸载

 Docker 服务端（7–11 在本机没有原生服务端时作用于容器）
 20) 用 Docker Compose 部署服务端   22) 查看容器日志
 21) 查看 Docker 部署详情            0) 退出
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
      20) run_self docker init ;;
      21) run_self docker status ;;
      22) run_self docker logs; continue ;;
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
  export SSR_VERSION # 菜单通过子进程执行操作，保留命令行指定的版本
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
  ensure_root
  if [ "$cmd" != docker ]; then need_systemd; fi
  detect_arch; check_repo; mkwork
  case "$cmd" in
    menu) menu ;;
    docker) docker_cmd "$@" ;;
    client|server)
      [ $# -gt 0 ] || { usage; die "请写明 $cmd 的子命令，例如 ssr.sh $cmd install"; }
      component_cmd "$cmd" "$@" ;;
    upgrade|rollback|restart|start|stop|logs|uninstall) multi_cmd "$cmd" "$@" ;;
    *) usage; die "未知命令：$cmd" ;;
  esac
}

main "$@"
