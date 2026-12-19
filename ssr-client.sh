#!/usr/bin/env bash
# ServerStatus-Rust 独立客户端管理脚本。与 ssr.sh 共用客户端文件布局。
set -Eeuo pipefail
umask 077

SSR_REPO="${SSR_REPO:-l1ngth6/serverstatus-installer}"
SSR_ATTEST="${SSR_ATTEST:-auto}"
SSR_MIRROR="${SSR_MIRROR:-}"
BIN_DIR=/opt/serverstatus/bin
CONF_DIR=/etc/serverstatus
CLIENT_ENV="$CONF_DIR/client.env"
UNIT_DIR=/etc/systemd/system
CLIENT_UNIT=ssr-client.service
OLD_CLIENT_UNIT="$UNIT_DIR/stat_client.service"
BACKUP_ROOT=/var/backups/serverstatus
BIN="$BIN_DIR/stat_client"
SELF="${BASH_SOURCE[0]}"
WORK=""
ASSUME_YES=0
SKIP_PROBE=0

info() { printf '[信息] %s\n' "$*" >&2; }
warn() { printf '[警告] %s\n' "$*" >&2; }
die() { printf '[错误] %s\n' "$*" >&2; exit 1; }
cleanup() { if [ -n "$WORK" ]; then rm -rf -- "$WORK"; fi; }
trap cleanup EXIT

usage() {
  cat <<'EOF'
用法：bash ssr-client.sh [命令] [选项]
  无参数       未安装时直接安装，已安装时打开菜单
  install      安装，输入 https://hk1:password@status.example.com
  config       修改连接信息或仅更新指定选项
  status       查看本地状态、主机名和版本
  test         测试 HTTP/HTTPS 认证
  logs [-n N]  跟踪日志或显示最近 N 行
  start | stop | restart   启动、停止、重启
  upgrade      升级客户端
  rollback     回滚到上一次升级前的版本
  migrate      迁移上游 stat_client.service
  uninstall [--purge]      卸载，默认保留配置，--purge 将配置移到备份目录
  help         显示帮助

install / config 可用 --addr URL --user 主机名 --pass-file 文件或 -
分组用 --gid 分组 --alias 别名代替 --user。--extra "参数" 传给 stat_client。
安装、修改或迁移时可用 --skip-probe 跳过认证预检。
--version TAG 指定安装、迁移或升级版本。-y 跳过回滚和卸载确认。
EOF
}

ensure_root() {
  [ "$EUID" -eq 0 ] && return 0
  command -v sudo >/dev/null && [ -f "$SELF" ] || die "请保存脚本并用 root 运行"
  local envs=() v
  for v in SSR_REPO SSR_VERSION SSR_ATTEST SSR_MIRROR; do
    if [ -n "${!v:-}" ]; then envs+=("$v=${!v}"); fi
  done
  exec sudo env "${envs[@]}" bash "$SELF" "$@"
}

confirm() {
  [ "$ASSUME_YES" = 1 ] && return 0
  [ -t 0 ] || die "非交互环境请加 -y 确认"
  local answer
  printf '%s [y/N] ' "$1" >&2
  IFS= read -r answer && [[ "$answer" =~ ^([yY]|yes|是)$ ]] || die "已取消"
}

is_installed() { [ -f "$UNIT_DIR/$CLIENT_UNIT" ]; }

need_systemd() {
  command -v systemctl >/dev/null && [ -d /run/systemd/system ] || die "需要 systemd"
}

detect_arch() {
  case "$(uname -m)" in
    x86_64|amd64) ARCH=x86_64 ;;
    aarch64|arm64|armv8l|armv8b|aarch64_be) ARCH=aarch64 ;;
    *) die "不支持的架构：$(uname -m)" ;;
  esac
}

mkwork() { [ -n "$WORK" ] || WORK="$(mktemp -d /tmp/ssr.XXXXXXXX)"; }

valid_tag() { [[ "$1" =~ ^v[0-9A-Za-z._+-]{1,64}$ ]]; }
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

fetch() {
  curl -q --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 3 --connect-timeout 15 -o "$2" "$1"
}

# 仅安装、迁移和升级访问发布仓库。镜像只用于下载二进制。
download_client() {
  local base="https://github.com/$SSR_REPO/releases" asset sha
  detect_arch
  mkwork
  [[ "$SSR_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "SSR_REPO 应为 owner/repo"
  case "$SSR_MIRROR" in ""|https://*) ;; *) die "SSR_MIRROR 必须以 https:// 开头" ;; esac
  TAG="${SSR_VERSION:-}"
  if [ -z "$TAG" ] && [ -f "$CONF_DIR/version.pin" ]; then
    TAG="$(cat "$CONF_DIR/version.pin")"
    [ -n "$TAG" ] || die "version.pin 不能为空"
  fi
  if [ "${TAG:-latest}" = latest ]; then
    fetch "$base/latest/download/RELEASE" "$WORK/RELEASE" || die "无法查询最新版本"
    TAG="$(sed -n 's/^tag=//p' "$WORK/RELEASE")"
  fi
  valid_tag "$TAG" || die "无效的版本号"
  asset="stat_client-${ARCH}-unknown-linux-musl"
  fetch "$base/download/$TAG/SHA256SUMS" "$WORK/SHA256SUMS" || die "无法读取 $TAG 的校验和"
  sha="$(awk -v n="$asset" '$2 == n || $2 == "*" n {print $1}' "$WORK/SHA256SUMS")"
  [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || die "找不到 $asset 的 SHA-256"
  if [ "$1" = upgrade ] && [ -f "$BIN" ] && [ "$(sha256sum "$BIN" | cut -d' ' -f1)" = "$sha" ]; then
    info "客户端已与 $TAG 一致"
    exit 0
  fi
  info "下载 stat_client $TAG ($ARCH)"
  fetch "$SSR_MIRROR$base/download/$TAG/$asset" "$WORK/stat_client" || die "客户端下载失败"
  printf '%s  %s\n' "$sha" "$WORK/stat_client" | sha256sum -c --status - || die "SHA-256 校验失败"
  verify_attestation "$WORK/stat_client"
  info "客户端校验通过"
}

# 能放进 systemd EnvironmentFile 单引号里的值
check_env_value() { # $1 名称, $2 值
  [ -n "$2" ] || die "$1 不能为空"
  case "$2" in *"'"*|*\\*|*[[:cntrl:]]*) die "$1 不能包含单引号、反斜杠或控制字符" ;; esac
}
unit_active() { systemctl is-active --quiet "$1"; }

wait_active() { # $1 unit
  local i
  for ((i=0; i<8; i++)); do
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
# Managed by ssr-client.sh (github.com/$SSR_REPO). Secrets are in $CLIENT_ENV.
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

write_settings() {
  install -d -o root -g root -m 0755 "$CONF_DIR"
  {
    echo "# ServerStatus-Rust client settings, read by systemd (root only). Managed by ssr-client.sh."
    echo "SSR_ADDR='$E_ADDR'"
    if [ -n "$E_GID" ]; then
      echo "SSR_GID='$E_GID'"
      echo "SSR_ALIAS='$E_ALIAS'"
    else
      echo "SSR_USER='$E_USER'"
    fi
    echo "SSR_PASS='$E_PASS'"
    echo "SSR_EXTRA_ARGS='$E_EXTRA'"
  } >"$CLIENT_ENV.tmp"
  chown root:root "$CLIENT_ENV.tmp"; chmod 0600 "$CLIENT_ENV.tmp"
  mv -f "$CLIENT_ENV.tmp" "$CLIENT_ENV"
}

E_ADDR=""; E_USER=""; E_GID=""; E_ALIAS=""; E_PASS=""; E_EXTRA=""
load_client_env() { # -> E_ADDR E_USER E_GID E_ALIAS E_PASS E_EXTRA
  [ -f "$CLIENT_ENV" ] || die "没有 $CLIENT_ENV"
  local k
  for k in ADDR USER GID ALIAS PASS EXTRA_ARGS; do
    printf -v "E_${k%_ARGS}" '%s' "$(sed -n "s/^SSR_$k='\\(.*\\)'\$/\\1/p" "$CLIENT_ENV" | head -1)"
  done
}

# 用服务端的 /report 测试地址和账号密码：发送一个 text/plain 请求，
# 认证通过时服务端返回 415（不会写入任何数据），认证失败返回 401。
probe_report() { # addr user gid pass；只在 HTTP 认证通过时返回 0
  local addr="$1" user="$2" gid="$3" pass="$4" mode=single code
  case "$addr" in *"@"*) warn "地址中不能包含凭据"; return 1 ;; grpc*://*) warn "test 仅支持 HTTP/HTTPS"; return 1 ;; esac
  command -v curl >/dev/null || { warn "HTTP 连接测试需要 curl"; return 1; }
  if [ -n "$gid" ]; then mode=group; user="$gid"; fi
  mkwork
  code="$(printf 'user = "%s:%s"\n' "${user//\"/\\\"}" "${pass//\"/\\\"}" \
    | curl -q -sS -o /dev/null -w '%{http_code}' --proto '=http,https' --connect-timeout 8 --max-time 12 -K - \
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

# 连接串只从标准输入读取。密码分离后才允许输出地址或调用 curl。
read_connection() {
  local line pattern='^((https?|grpcs?)://)?([^:@/[:space:]]+):([^@/[:space:]]+)@([^@[:space:]]+)$'
  printf '请输入连接信息（https://hk1:password@status.example.com，输入可见）：\n> ' >&2
  IFS= read -r line || [ -n "$line" ] || die "未输入连接信息"
  [[ "$line" =~ $pattern ]] || die "格式应为 https://主机名:密码@域名，复杂密码请用 --pass-file"
  E_ADDR="${BASH_REMATCH[1]:-https://}${BASH_REMATCH[5]}"
  E_USER="${BASH_REMATCH[3]}"
  E_PASS="${BASH_REMATCH[4]}"
  E_GID=""; E_ALIAS=""
}

normalize_addr() {
  local pattern='^(https?|grpcs?)://([a-zA-Z0-9_][a-zA-Z0-9._-]*|\[[0-9a-fA-F:]+\])(:([0-9]{1,5}))?(/[a-zA-Z0-9._~/-]*)?$'
  [[ "$E_ADDR" == *://* ]] || E_ADDR="https://$E_ADDR"
  [[ "$E_ADDR" =~ $pattern ]] || die "上报地址无效，请检查协议、域名和端口。--addr 不含账号密码"
  local scheme="${BASH_REMATCH[1]}" port="${BASH_REMATCH[4]}" path="${BASH_REMATCH[5]}"
  if [ -n "$port" ]; then ((10#$port >= 1 && 10#$port <= 65535)) || die "端口无效"; fi
  E_ADDR="${E_ADDR%/}"
  if [[ "$scheme" == http* ]]; then
    if [ -z "$path" ] || [ "$path" = / ]; then E_ADDR+="/report"; fi
  else
    [[ -n "$port" && ( -z "$path" || "$path" = / ) ]] || die "gRPC 地址需要端口且不能含路径"
  fi
  case "$scheme" in http|grpc) warn "此协议明文传输密码，公网建议使用 HTTPS 或 grpcs" ;; esac
}

check_connection() {
  local identity="${E_GID:-$E_USER}"
  normalize_addr
  check_env_value 用户名或分组 "$identity"
  [[ "$identity" != *:* ]] || die "用户名或分组不能包含冒号"
  check_env_value 密码 "$E_PASS"
  if [ -n "$E_GID" ]; then check_env_value 分组别名 "$E_ALIAS"; fi
  if [ -n "$E_EXTRA" ]; then check_env_value 额外参数 "$E_EXTRA"; fi
  info "上报地址 $E_ADDR，${E_GID:+分组 }$identity"
  if [[ "$E_ADDR" == grpc* ]]; then
    warn "gRPC 不支持认证预检，请启动后检查日志"
  elif [ "$SKIP_PROBE" = 1 ]; then
    warn "已跳过认证预检"
  else
    probe_report "$E_ADDR" "$E_USER" "$E_GID" "$E_PASS" || die "认证未通过，未写入配置"
  fi
}

configure() {
  local action="$1" pf="" mode="" interactive=1 alias_set=0
  shift
  if [ "$action" = config ]; then load_client_env; fi
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || die "配置选项缺少值，见 help"
    case "$1" in
      --addr) E_ADDR="$2"; interactive=0 ;;
      --user) [ "$mode" != group ] || die "--user 和 --gid 不能同时使用"
        mode=user; E_USER="$2"; E_GID=""; interactive=0 ;;
      --gid) [ "$mode" != user ] || die "--user 和 --gid 不能同时使用"
        mode=group; E_GID="$2"; E_USER=""; interactive=0 ;;
      --alias) E_ALIAS="$2"; alias_set=1; interactive=0 ;;
      --pass-file) pf="$2"; [ -n "$pf" ] || die "密码文件不能为空"; interactive=0 ;;
      --extra) E_EXTRA="$2"; if [ "$action" = config ]; then interactive=0; fi ;;
      *) die "未知配置选项，见 help" ;;
    esac
    shift 2
  done
  if [ "$alias_set" = 1 ] && [ -z "$E_GID" ]; then die "--alias 仅适用于分组"; fi
  if [ "$interactive" = 1 ]; then
    read_connection
  elif [ -n "$pf" ]; then
    E_PASS=""
    if [ "$pf" = - ]; then IFS= read -r E_PASS || true
    else IFS= read -r E_PASS < "$pf" || true; fi
    [ -n "$E_PASS" ] || die "无法读取密码"
  elif [ "$action" = install ]; then
    [ -t 0 ] || die "请用 --pass-file 提供密码"
    read -rs -p '客户端密码（输入隐藏）：' E_PASS
    printf '\n' >&2
  fi
  check_connection
}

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

read_legacy_config() {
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
  [ -n "$addr" ] && [ -n "$pass" ] || die "无法从 $OLD_CLIENT_UNIT 读出 -a/-p，请检查旧配置"
  [ -n "$gid" ] || [ -n "$user" ] || die "无法从 $OLD_CLIENT_UNIT 读出 -u/-g"
  E_ADDR="$addr"; E_USER="$user"; E_GID="$gid"; E_ALIAS="$alias"; E_PASS="$pass"; E_EXTRA="${xwords[*]}"
  check_connection
}

run_service() {
  systemctl "$1" "$CLIENT_UNIT" && wait_active "$CLIENT_UNIT"
}

enable_client() {
  systemctl daemon-reload && systemctl enable --quiet "$CLIENT_UNIT" && run_service restart
}

replace_binary() {
  install -m 0755 "$1" "$BIN_DIR/.stat_client.new"
  mv -f "$BIN_DIR/.stat_client.new" "$BIN"
  if [ -f "$2" ]; then install -m 0644 "$2" "$BIN.version"; else rm -f "$BIN.version"; fi
}

install_client() {
  local action="$1" bk=""
  shift
  if is_installed; then die "客户端已安装，请使用 config 或 upgrade"; fi
  if [ "$action" = migrate ]; then
    read_legacy_config
  else
    [ ! -f "$OLD_CLIENT_UNIT" ] || die "检测到上游客户端，请运行 bash ssr-client.sh migrate"
    configure install "$@"
  fi
  download_client "$action"
  if [ "$action" = migrate ]; then
    bk="$(backup_dir)"
    cp -p "$OLD_CLIENT_UNIT" "$bk/"
  fi
  if [ -f "$CLIENT_ENV" ]; then cp -p "$CLIENT_ENV" "$WORK/previous.env"; fi
  install -d -m 0755 /opt/serverstatus "$BIN_DIR"
  printf '%s\n' "$TAG" >"$WORK/version"
  replace_binary "$WORK/stat_client" "$WORK/version"
  write_settings
  write_client_unit
  if ! { [ "$action" != migrate ] || systemctl stop stat_client.service; } || ! enable_client; then
    systemctl disable --now "$CLIENT_UNIT" || warn "无法停用新服务，请检查 systemctl"
    rm -f "$UNIT_DIR/$CLIENT_UNIT" "$BIN" "$BIN.version" "$CLIENT_ENV"
    if [ -f "$WORK/previous.env" ]; then cp -p "$WORK/previous.env" "$CLIENT_ENV"; fi
    systemctl daemon-reload
    if [ "$action" = migrate ]; then systemctl start stat_client.service || die "旧服务未能恢复，备份在 $bk"; fi
    die "启动失败，已撤销安装，请检查 journalctl -u $CLIENT_UNIT"
  fi
  if [ "$action" = migrate ]; then
    systemctl disable stat_client.service
    rm -f "$OLD_CLIENT_UNIT"
    systemctl daemon-reload
    info "已迁移上游客户端，原服务文件备份在 $bk"
  fi
  info "客户端安装完成，已启动并设置开机自启"
}

update_config() {
  configure config "$@"
  mkwork
  cp -p "$CLIENT_ENV" "$WORK/previous.env"
  write_settings
  if ! run_service restart; then
    cp -p "$WORK/previous.env" "$CLIENT_ENV"
    run_service restart || die "已恢复原配置，但服务未能启动，请检查日志"
    die "新配置启动失败，已恢复原配置"
  fi
  info "客户端配置已更新"
}

change_version() {
  local action="$1"
  mkwork
  if [ "$action" = upgrade ]; then
    download_client upgrade
    printf '%s\n' "$TAG" >"$WORK/version"
  else
    [ -f "$BIN.prev" ] || die "没有可回滚的版本"
    confirm "回滚到上一次升级前的版本？"
    cp -p "$BIN.prev" "$WORK/stat_client"
    if [ -f "$BIN.prev.version" ]; then cp -p "$BIN.prev.version" "$WORK/version"; fi
  fi
  cp -p "$BIN" "$WORK/current"
  if [ -f "$BIN.version" ]; then cp -p "$BIN.version" "$WORK/current.version"; fi
  replace_binary "$WORK/stat_client" "$WORK/version"
  if ! run_service restart; then
    replace_binary "$WORK/current" "$WORK/current.version"
    run_service restart || die "已恢复原二进制，但服务未能启动，请检查日志"
    die "切换失败，已恢复原版本"
  fi
  if [ "$action" = upgrade ]; then
    cp -p "$WORK/current" "$BIN.prev"
    if [ -f "$WORK/current.version" ]; then cp -p "$WORK/current.version" "$BIN.prev.version"; else rm -f "$BIN.prev.version"; fi
  fi
  info "当前版本 $(cat "$BIN.version" 2>/dev/null || echo 未知)"
}

uninstall_client() {
  local bk
  confirm "卸载客户端？"
  systemctl disable --now "$CLIENT_UNIT"
  rm -f "$UNIT_DIR/$CLIENT_UNIT"
  systemctl daemon-reload
  rm -f "$BIN" "$BIN.prev" "$BIN.version" "$BIN.prev.version"
  if [ "${1:-}" = --purge ] && [ -f "$CLIENT_ENV" ]; then
    bk="$(backup_dir)"
    mv "$CLIENT_ENV" "$bk/"
    info "客户端已卸载，配置已移到 $bk"
  else
    info "客户端已卸载，配置保留在 $CLIENT_ENV"
  fi
}

show_status() {
  if ! is_installed; then info "客户端未安装"; return; fi
  local state version
  state="$(systemctl is-active "$CLIENT_UNIT" || true)"
  version="$(cat "$BIN.version" 2>/dev/null || echo 未知)"
  printf 'ServerStatus Client  |  %s  |  %s\n' "$(state_zh "$state")" "$version"
  if [ -f "$CLIENT_ENV" ]; then
    load_client_env
    printf '主机：%s  |  上报地址：%s\n' "${E_USER:-$E_GID/$E_ALIAS}" "${E_ADDR##*@}"
  fi
}

menu() {
  local choice commands=(exit config test logs restart upgrade rollback uninstall)
  while is_installed; do
    show_status
    printf '\n  1. 修改连接信息    2. 测试连接    3. 查看日志\n  4. 重启客户端      5. 更新客户端  6. 回滚版本\n  7. 卸载客户端      0. 退出\n\n请选择：'
    IFS= read -r choice || return 0
    case "$choice" in
      0) return 0 ;;
      3) bash "$SELF" logs -n 40 || warn "读取日志失败" ;;
      [1-7]) bash "$SELF" "${commands[choice]}" || warn "操作未完成" ;;
      *) warn "请输入 0–7" ;;
    esac
  done
}

main() {
  local args=() original=("$@") cmd
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help|help) usage; return ;;
      -y|--yes) ASSUME_YES=1 ;;
      --version) [ "$#" -ge 2 ] && [ -n "$2" ] || die "--version 需要版本号"; export SSR_VERSION="$2"; shift ;;
      --skip-probe) SKIP_PROBE=1 ;;
      --addr|--user|--pass-file|--gid|--alias|--extra|-n)
        [ "$#" -ge 2 ] || die "缺少选项值"
        args+=("$1" "$2"); shift ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  set -- "${args[@]}"
  cmd="${1:-}"
  if [ "$#" -gt 0 ]; then shift; fi
  case "$cmd" in
    install|config|reconfig) ;;
    logs) [ "$#" = 0 ] || { [ "$#" = 2 ] && [ "$1" = -n ] && [[ "$2" =~ ^[0-9]+$ ]]; } || die "用法：logs [-n 行数]" ;;
    uninstall) [ "$#" = 0 ] || { [ "$#" = 1 ] && [ "$1" = --purge ]; } || die "用法：uninstall [--purge]" ;;
    ""|status|test|start|stop|restart|upgrade|rollback|migrate) [ "$#" = 0 ] || die "该命令不接受额外参数" ;;
    *) die "未知命令，见 bash ssr-client.sh help" ;;
  esac
  need_systemd
  ensure_root "${original[@]}"
  if [ -z "$cmd" ]; then
    if is_installed; then cmd=menu; else cmd=install; fi
  fi
  case "$cmd" in
    menu) menu; return ;;
    status) show_status; return ;;
    install|migrate) install_client "$cmd" "$@"; return ;;
  esac
  is_installed || die "尚未安装客户端，请运行 bash ssr-client.sh install"
  case "$cmd" in
    config|reconfig) update_config "$@" ;;
    test) load_client_env; probe_report "$E_ADDR" "$E_USER" "$E_GID" "$E_PASS" || exit 1 ;;
    start|restart) run_service "$cmd" || die "服务启动失败，请检查日志"; info "客户端正在运行" ;;
    stop) systemctl stop "$CLIENT_UNIT"; info "客户端已停止" ;;
    logs)
      if [ "$#" = 0 ]; then journalctl -u "$CLIENT_UNIT" -f; else journalctl -u "$CLIENT_UNIT" --no-pager "$@"; fi ;;
    upgrade|rollback) change_version "$cmd" ;;
    uninstall) uninstall_client "$@" ;;
  esac
}

main "$@"
