# serverstatus-installer

为 [zdz/ServerStatus-Rust](https://github.com/zdz/ServerStatus-Rust) 提供的**自建构建 + 加固安装脚本**。不 fork 上游代码：本仓库只有构建 workflow（每天自动构建上游 master 的新提交）和安装脚本 `ssr.sh`（默认装最新版，也可指定版本）。

## 快速开始

```bash
curl --proto '=https' -fsSLo ssr.sh https://raw.githubusercontent.com/l1ngth6/serverstatus-installer/main/ssr.sh
bash ssr.sh          # 在终端里不带参数运行，打开交互菜单
```

普通用户直接运行即可，需要 root 的操作会自动通过 sudo 重新执行（见[是否必须 root](#是否必须-root)）。

**1. 服务端**（一台）

```bash
bash ssr.sh server install            # 默认只监听 127.0.0.1:8080 / 127.0.0.1:9394，打印 admin 密码
bash ssr.sh server add-host hk1 --alias "HK 1" --location hk    # 打印 hk1 的密码（只显示一次）
```

然后用 TLS 反代把服务对外发布，例如 Caddy：

```
status.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

**2. 客户端**（每台被监控的机器）

```bash
bash ssr.sh client install            # 逐项询问上报地址、主机名、密码（输入两次、不回显）
# 或一次写全参数：
bash ssr.sh client install --addr https://status.example.com/report --user hk1
```

安装前会先向服务端做一次连接测试（只验证账号密码，不写入数据），不通过会提示确认。

**3. 已经用上游 status.sh 装过的机器**

```bash
bash ssr.sh client migrate            # 沿用旧 unit 里的地址和密码
bash ssr.sh server migrate            # 沿用 /opt/ServerStatus 下的 config.toml
```

旧 unit 会备份到 `/var/backups/serverstatus/<时间>/`，新服务起不来会自动恢复旧服务。`/opt/ServerStatus` 保持原样，确认没问题后再手动删除。

## Docker Compose 部署服务端（NPM + Cloudflare）

服务端也可以跑在容器里，由 Nginx Proxy Manager 用容器名反代，再经过 Cloudflare：

```
客户端 / 访客 ─▶ Cloudflare ─▶ Nginx Proxy Manager ─(dockernetwork)─▶ serverstatus:8080
```

镜像 `ghcr.io/l1ngth6/serverstatus-server:<tag>` 由本仓库的 CI 构建，与 Release 一一对应（tag 相同，支持 amd64/arm64）。它只是在同一份二进制外面包一层 distroless：没有 shell，以 65532 用户运行，不含任何配置，并带有构建证明。

**用脚本部署**（目录 `~/docker/serverstatus`，容器名 `serverstatus`，默认加入 `dockernetwork`，不映射端口）：

```bash
bash ssr.sh docker init                                   # 逐项询问：导入已有配置？加入哪个网络？
bash ssr.sh docker init --from /path/to/config.toml       # 迁移 aaPanel / status.sh 的配置，主机和密码不变
bash ssr.sh docker add-host hk1 --location hk             # 之后的管理命令与原生服务端相同
```

`docker init` 的具体步骤：

1. 拉取当前 Release 的镜像，核对镜像里的 stat_server 与 SHA256SUMS 一致；有已登录的 gh 时再校验构建证明；
2. 把镜像固定到 tag@digest；
3. 生成 `compose.yaml`、`config.toml`（随机 admin 密码，没有演示主机）和 `data/`；
4. 用与正式运行相同的限制先检查一遍配置，通过后启动；
5. 打印 NPM 和 Cloudflare 的设置。

用 `--from` 导入的配置，只会改监听方式：`http_addr` 改为容器内的 0.0.0.0:8080，gRPC 只在容器内监听。原来用 `grpc://` 上报的客户端，需要改为 `https://域名/report`。

**手动部署**：见 [deploy/docker/README.md](deploy/docker/README.md)。那里有 compose.yaml、示例配置、NPM 和 Cloudflare 的设置（包括 Bot Fight Mode 可能拦截 `/report` 的问题）、从 aaPanel 迁移的步骤和检查清单。目录结构与脚本生成的相同，两种方式可以混用。

**容器带来的安全收益**：

- 容器内是非 root 用户，根文件系统只读，去掉了全部 capabilities 并设置 `no-new-privileges`，限制了进程数和内存，不发布端口；镜像里也没有 shell。
- 这与原生部署的 systemd 沙箱（评分 1.1）是同一级别的隔离，不是更高一级。
- Docker 版的主要好处是符合 NPM + Docker 的自托管形态：一个目录就是全部状态，便于备份和迁移。
- 需要留意两点：能操作 Docker 的用户等同于 root；Cloudflare 能看到经过它的上报密码。

**为什么不用上游的镜像** `idoge/stat_server`：

- 停在 2024-03 的 1.8.1；
- 镜像里打包了带演示密码的配置；
- 以 root 运行；
- 上游的 compose 在所有网卡上发布 8080 和 9394；
- 上游的 Dockerfile 已经编译不了现在的 master。

## 命令清单

不带 `client`/`server` 的命令作用于本机已安装的组件；`-y` 跳过确认，`--version TAG` 指定版本，这两个选项可以写在任意位置。

### 常用

| 命令 | 作用 | 示例 |
|---|---|---|
| `ssr.sh` | 打开交互菜单（需要终端） | `bash ssr.sh` |
| `ssr.sh status` | 安装情况、服务状态、是否有新版本（按 SHA-256 比较） | `bash ssr.sh status` |
| `ssr.sh upgrade` | 升级已安装的组件；已是目标版本时不做任何事 | `bash ssr.sh upgrade` |
| `ssr.sh --version TAG upgrade` | 切换到指定版本（也可用来降级） | `bash ssr.sh --version v1.8.2-255ff33 upgrade` |
| `ssr.sh rollback` | 回到上一次升级前的二进制 | `bash ssr.sh -y rollback client` |
| `ssr.sh restart` / `start` / `stop` | 重启、启动、停止服务 | `bash ssr.sh restart server` |
| `ssr.sh logs [-n 行数]` | 看日志；不带 `-n` 时持续跟踪（Ctrl-C 退出） | `bash ssr.sh logs client -n 50` |
| `ssr.sh uninstall [--purge]` | 卸载；`--purge` 把配置（含密码）移到 `/var/backups/serverstatus` | `bash ssr.sh -y uninstall client --purge` |
| `ssr.sh releases` | 列出可安装的版本 | `bash ssr.sh releases` |
| `ssr.sh version` | 脚本版本和已安装的版本 | `bash ssr.sh version` |
| `ssr.sh self-update` | 从本仓库更新 ssr.sh，先显示新旧 SHA-256 和改动行数再确认 | `bash ssr.sh self-update` |

### 客户端

| 命令 | 作用 | 示例 |
|---|---|---|
| `client install` | 安装客户端；缺少的参数逐项询问 | `bash ssr.sh client install` |
| `client install --addr URL --user 名字` | 用 `[[hosts]]` 里的主机名和密码 | `bash ssr.sh client install --addr https://status.example.com/report --user hk1` |
| `client install --addr URL --gid 分组 --alias 别名` | 用 `[[hosts_group]]` 分组自动注册 | `bash ssr.sh client install --addr https://status.example.com/report --gid g1 --alias hk1` |
| `--pass-file 文件` / `--pass-file -` | 从文件或标准输入读密码（批量部署用，密码不出现在命令行） | `printf '%s\n' "$PW" \| ssh hk1 'sudo bash ssr.sh client install --addr https://status.example.com/report --user hk1 --pass-file -'` |
| `--extra "参数"` | 额外的 stat_client 参数 | `--extra "-n --vnstat-mr 1"` |
| `client reconfig` | 修改配置，只改给出的项；不带参数时逐项询问（回车保留原值） | `bash ssr.sh client reconfig --addr https://status.example.com/report` |
| `client test` | 测试当前配置能否通过服务端认证 | `bash ssr.sh client test` |
| `client migrate` | 接管上游 status.sh 安装的客户端 | `bash ssr.sh client migrate` |

### 服务端

| 命令 | 作用 | 示例 |
|---|---|---|
| `server install [--http 地址:端口] [--grpc 地址:端口]` | 安装服务端；在终端里会询问监听地址 | `bash ssr.sh server install` |
| `server add-host [名字] [--alias 别名] [--location 位置]` | 新增主机并打印密码；不写名字时逐项询问 | `bash ssr.sh server add-host hk1 --location hk` |
| `server hosts` | 列出主机和分组（不显示密码） | `bash ssr.sh server hosts` |
| `server remove-host 名字` | 删除用 add-host 添加的主机 | `bash ssr.sh server remove-host hk1` |
| `server edit` | 用 `$EDITOR`（默认 nano/vi）修改配置；保存后先检查，失败可重新编辑或放弃，重启失败自动还原 | `bash ssr.sh server edit` |
| `server show-admin` | 显示管理后台账号和密码 | `bash ssr.sh server show-admin` |
| `server migrate` | 接管上游 status.sh 安装的服务端 | `bash ssr.sh server migrate` |

### Docker 服务端

| 命令 | 作用 | 示例 |
|---|---|---|
| `docker init [目录] [--from 配置] [--network 网络 \| --port 端口] [--tz 时区]` | 部署服务端容器。默认目录 `~/docker/serverstatus`，网络 `dockernetwork`（也可选 `safernet`、NPM 所在网络），时区 `Asia/Singapore`；`--port 8080` 改为只映射到 `127.0.0.1:8080` | `bash ssr.sh docker init --from /www/server/ServerStatus/config.toml` |
| `docker add-host` / `hosts` / `remove-host` / `edit` / `show-admin` | 同 `server` 的对应命令，作用于容器的配置；改完先用当前镜像检查，再重启容器，失败自动还原。本机没有原生服务端时，`server add-host` 等命令也会自动作用于容器 | `bash ssr.sh docker add-host hk1` |
| `docker status` | 镜像、网络、容器状态和加固项 | `bash ssr.sh docker status` |
| `docker upgrade [--version TAG]` | 先用新镜像检查当前配置，通过后再切换；旧版本保存为 `compose.yaml.prev` | `bash ssr.sh docker upgrade` |
| `docker rollback` | 回到上一个镜像（再执行一次就回到新版本） | `bash ssr.sh -y docker rollback` |
| `docker logs [-n 行数]` / `up` / `down` / `restart` | 日志、启动、停止并删除容器（配置保留）、重启 | `bash ssr.sh docker logs -n 50` |
| `docker uninstall [--purge]` | 删除容器；`--purge` 把整个目录移到 `/var/backups/serverstatus/<时间>/docker` 并删除镜像 | `bash ssr.sh -y docker uninstall --purge` |

不写组件的 `upgrade`、`rollback`、`restart`、`status` 也会包含 Docker 部署的服务端。

### 环境变量

| 变量 | 作用 |
|---|---|
| `SSR_VERSION` | 同 `--version`，默认 `latest` |
| `SSR_MIRROR` | 二进制下载镜像前缀，如 `https://gh-proxy.com/`。SHA256SUMS 仍直接从 github.com 获取，镜像无法替换二进制 |
| `SSR_ATTEST` | `auto`（默认，有已登录的 gh 时校验构建证明）/ `1`（必须校验）/ `0`（不校验） |
| `SSR_PASS` | 客户端密码。只在以 root 直接运行时有效；普通用户请用 `--pass-file -` |
| `SSR_DOCKER_DIR` | Docker 部署目录。默认 `~/docker/serverstatus`（用 sudo 时是执行 sudo 的那个用户的家目录）；`docker init` 之后会记在 `/etc/serverstatus/docker.dir` 里，之后不必再设 |
| `SSR_IMAGE` | 服务端镜像，默认 `ghcr.io/l1ngth6/serverstatus-server` |

非交互环境（没有终端，例如 `ssh host 'bash ssr.sh ...'`）下不会提问：缺参数时直接报错并列出缺少的参数；卸载、回滚、删除主机等需要确认的操作必须加 `-y`。

## 是否必须 root

**安装和管理服务需要 root**，因为要写 `/etc/systemd/system`、`/opt/serverstatus`、`/etc/serverstatus`，创建系统用户 `serverstatus`，并执行 `systemctl`。

**推荐用有 sudo 权限的普通用户运行**，不需要手动加 sudo：

- `help`、`version`、`releases`、`status` 普通用户就能运行，不会提权。
- 其他命令会自动执行 `sudo bash ssr.sh <原参数>`；`SSR_VERSION`、`SSR_MIRROR`、`SSR_ATTEST`、`EDITOR` 会一起带过去（sudo 默认会清掉环境变量）。
- 通过标准输入传的密码（`--pass-file -`）在 sudo 之后仍然有效。`SSR_PASS` 不会被带过去（否则会出现在进程列表里），脚本会提示改用 `--pass-file -`。
- 用户没有 sudo 权限时，会提示用 root 运行或把用户加入 sudo 组。需要输入 sudo 密码但没有终端时（如 `ssh host '...'`），请用 `ssh -t`；如果标准输入已经用来传密码（批量部署），就需要免密 sudo 或直接用 root 登录。
- 通过管道运行（`curl ... | bash`）时脚本无法自动 sudo，会提示先下载再运行。

已经是 root 时直接运行即可，`sudo bash ssr.sh ...` 也照常可用。

**不提供完全免 root 的模式**（systemd `--user` 服务）：那样会失去 `DynamicUser`、`ProtectSystem` 等系统级沙箱，还需要开启 linger 才能开机自启。而且服务本身已经不以 root 运行：客户端用 `DynamicUser`，服务端用系统用户 `serverstatus`，都没有任何 capability。root 只在安装和管理时用到。

## 为什么不用上游的 status.sh

- 下载时关闭了证书校验（`--no-check-certificate`），也没有哈希或签名校验。
- 如果 `/tmp/stat_server`、`/tmp/stat_client` 或 `/tmp/config.toml` 已经存在，脚本会直接把它们装成 root 服务。`-i -c URL` 在新机器上还会因为没建目录而失败，并把 `stat_client` 留在 `/tmp`。
- 上游最新 Release 仍是 v1.8.1（2024-03-18），之后的依赖安全修复都没有发布。
- 压缩包自带的示例配置（主机 h1/p1、分组密码 `pp`）会被原样用作正式配置，并监听 0.0.0.0。
- 服务以 root 运行，客户端密码写在全员可读的 unit 文件里，也出现在 `ps` 输出中。

## 工作方式

```
zdz/ServerStatus-Rust master ──每天检查──▶ build.yml ──▶ Release v<版本>-<短SHA>
                                                       ├ stat_{server,client}-{x86_64,aarch64}-unknown-linux-musl
                                                       ├ SHA256SUMS、RELEASE（tag、上游 commit、构建补丁）
                                                       └ GitHub 构建证明（attestation）

ssr.sh ──▶ 默认安装 latest，或用 --version v1.8.2-255ff33 指定版本
       ──▶ SHA256SUMS 始终直接从 github.com 获取，二进制必须与之一致
       ──▶ 机器上有已登录的 gh 时，额外校验构建证明（SSR_ATTEST=1 表示必须校验）
```

- 上游 master 出现新提交后，最迟一天内会生成新的 Release。也可以在 Actions 页面手动 Run workflow，指定任意上游分支、tag 或 SHA。
- 不会自动更新任何机器：只有在机器上执行 `install` 或 `upgrade` 时才会安装新版本，出问题可以用 `rollback` 回到上一版。**批量部署时建议用 `--version` 固定成在测试机上验证过的版本。**
- 构建时只打一个补丁：上游 09c1781（2026-01-29）把 jsonwebtoken 升到 10，却没有启用加密后端，导致任何带格式正确 Bearer token 的 `/api/admin/*` 请求都会让 stat_server 崩溃（无需凭据）。workflow 为 jsonwebtoken 启用 `aws_lc_rs`（Cargo.lock 只允许多出 untrusted 0.7.1 一个 crate）；上游修好后补丁会自动跳过。已打的补丁写在 Release 的 RELEASE 文件里。
- 构建产物是静态 musl 二进制，不使用 UPX，并在 x86_64 和 aarch64 原生 runner 上分别构建。
- 公开仓库连续 60 天没有提交时，GitHub 会自动停用定时任务。需要时去 Actions 页面重新启用即可。

## 安装后的布局

| 路径 | 权限 | 内容 |
|---|---|---|
| `/opt/serverstatus/bin/stat_*`（以及 `.prev`） | root 0755 | 二进制和上一版本 |
| `/etc/serverstatus/client.env` | root 0600 | 客户端地址、用户名和密码（由 systemd 读取） |
| `/etc/serverstatus/server.toml` | root:serverstatus 0640 | 服务端配置 |
| `/etc/systemd/system/ssr-{client,server}.service` | 0644 | 不含密钥 |
| `/var/backups/serverstatus/<时间>/` | root 0700 | 迁移前的旧 unit/配置，`--purge` 移走的配置 |
| `~/docker/serverstatus/compose.yaml`（以及 `.prev`） | 0644 | Docker 部署，不含密钥 |
| `~/docker/serverstatus/config.toml` | root:65532 0640 | Docker 部署的服务端配置 |
| `~/docker/serverstatus/data/` | 65532 0700 | 容器工作目录（stats.json） |

客户端以 `DynamicUser` 运行，服务端以系统用户 `serverstatus` 运行。两者都没有任何 capability，并启用了 `ProtectSystem=strict`、`NoNewPrivileges`、`MemoryDenyWriteExecute`、`SystemCallFilter` 等限制；`systemd-analyze security` 评分约为 client 1.5、server 1.1。

## 已知限制

- 客户端启动时会解析 CT/CM/CU 探测域名。DNS 失败时上游代码会直接 panic，由 systemd 每 5 秒自动重启。
- 客户端需要系统 CA 证书（`ca-certificates`），即使上报地址是 http。
- 开启 vnstat（`-n`）时，客户端需要以只读方式访问 `/var/lib/vnstat`；如果 vnstat 使用 WAL 模式，可能需要额外放开权限（未测试）。
- 服务端每次启动都会把 admin 密码打印到日志（上游行为，journal 或 `docker logs` 里都能看到）；留空时则每次随机生成。
- Docker 部署只经反代提供 HTTP 上报，不发布 gRPC。
- 服务端没有处理 SIGHUP，所以改配置后需要 restart（`server edit`、`add-host`、`remove-host` 会自动重启）。
- `server add-host` / `remove-host` 只处理 `[[hosts]]` 表写法；上游示例那种内联 `hosts = [...]` 请用 `server edit` 修改。
- `client test` 只能测试 http/https 地址；gRPC 地址会跳过连接测试。
