# serverstatus-installer

为 [zdz/ServerStatus-Rust](https://github.com/zdz/ServerStatus-Rust) 提供的**自建构建 + 加固安装脚本**。本仓库每天检查上游 master，在临时副本上打补丁、编译和测试。客户端可单独下载 [`ssr-client.sh`](ssr-client.sh)，全功能管理使用 [`ssr.sh`](ssr.sh)。两个脚本共用客户端配置和 systemd 服务。

## 快速开始 · 独立客户端

服务端可以按 [Docker Compose 手动部署指南](deploy/docker/README.md) 管理。先在服务端的 `config.toml` 中配置主机并重启服务端。以下命令只在被监控的 VPS 上运行，需要 Linux（x86_64 或 ARM64）、systemd、Bash、curl 和 CA 证书。普通用户会自动通过 sudo 提权。

**首次安装**，一行下载、保存并运行脚本：

```bash
curl --proto '=https' -fsSLo ssr-client.sh https://raw.githubusercontent.com/l1ngth6/serverstatus-installer/main/ssr-client.sh && bash ssr-client.sh
```

在脚本提示后粘贴一行，替换示例中的主机名、主机密码和域名。使用服务端 `hosts` 中对应的 `name` 和 `password`，不要填管理员密码。

```text
请输入连接信息（https://hk1:password@status.example.com，输入可见）：
> https://hk1:password@status.example.com
```

- 省略协议时默认 HTTPS，HTTP(S) 会补全 `/report`。脚本先测试认证，成功后下载、校验并启动客户端，设置开机自启。认证失败不会覆盖已有配置。
- 输入会在终端回显，可能留在滚动记录中。脚本不会把完整连接串写入服务文件。密码与地址分开保存在 `/etc/serverstatus/client.env`（root，0600）。密码含 `@`、`/` 或空格时用下方的 `--pass-file`，单引号、反斜杠和换行不支持。
- 也可输入 `grpcs://hk1:password@status.example.com:9394`，需服务端开放对应端口。gRPC 不做认证预检，请查看日志确认。HTTP 和 `grpc://` 会明文传输密码。

**后续管理**，在保存脚本的目录运行 `bash ssr-client.sh` 打开菜单，也可以直接执行命令。已经用 `ssr.sh client install` 安装的机器无需重装。

```bash
bash ssr-client.sh restart        # 直接重启，不进入菜单
bash ssr-client.sh status         # 查看本机状态、主机名和版本
bash ssr-client.sh start          # 启动
bash ssr-client.sh stop           # 停止
bash ssr-client.sh logs -n 50     # 最近 50 行，省略 -n 50 则持续跟踪
bash ssr-client.sh config         # 重新粘贴连接信息
bash ssr-client.sh test           # 测试 HTTP(S) 认证
bash ssr-client.sh upgrade        # 更新客户端二进制，失败时恢复原版本
bash ssr-client.sh rollback       # 回到上一次升级前的版本
bash ssr-client.sh uninstall      # 默认保留配置，--purge 将配置移到备份目录
bash ssr-client.sh help           # 完整用法
```

**可选用法**，批量安装可从密码文件读取，或用 `--pass-file -` 从标准输入读取。修改配置时只需提供要改的选项。

```bash
bash ssr-client.sh install --addr status.example.com --user hk1 --pass-file /root/hk1.pass
bash ssr-client.sh config --addr https://new.example.com
bash ssr-client.sh config --extra "-n --vnstat-mr 15"  # 已配置 vnStat 时使用，--extra "" 清空
bash ssr-client.sh migrate         # 从上游 stat_client.service 迁移
```

安装、迁移和升级支持 `--version TAG` 及 `/etc/serverstatus/version.pin`。安装、迁移或修改时只有显式传入 `--skip-probe` 才会跳过 HTTP(S) 预检。只在确认可离线配置时使用。

## 全功能脚本 ssr.sh 快速开始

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

HTTP/HTTPS 安装、修改和迁移前会用 curl 测试认证，不写入监控数据。测试失败会中止，`-y` 也不会覆盖配置。确实需要离线配置时可显式加 `--skip-probe`，恢复连接后用 `bash ssr.sh client test` 复查。

**3. 已经用上游 status.sh 装过的机器**

```bash
bash ssr.sh client migrate            # 沿用旧 unit 里的地址和密码
bash ssr.sh server migrate            # 沿用 /opt/ServerStatus 下的 config.toml
```

原生服务端迁移会在停掉旧服务后复制 `/opt/ServerStatus/stats.json`（若存在），保留月流量基数。目标已有的统计文件会先备份，新服务启动失败时还原。旧 unit 会备份到 `/var/backups/serverstatus/<时间>/`，新服务起不来会自动恢复旧服务。`/opt/ServerStatus` 保持原样，确认没问题后再手动删除。

### 批量部署时固定版本

先在测试机上验证目标版本。要让一台机器的安装、迁移和升级都使用该版本，在这台机器上写入一个已发布的 tag。以下示例在安装后将本机已验证的原生服务端版本固定下来。

```bash
sudo install -m 0644 /opt/serverstatus/bin/stat_server.version /etc/serverstatus/version.pin
```

也可以手动将 tag 写入 `/etc/serverstatus/version.pin`，文件中只写一行。优先级从高到低为 `--version TAG`、`SSR_VERSION`、版本文件、`latest`。临时指定版本不会改写版本文件。移走该文件即可解除固定。Docker 也遵循相同规则，运行中的容器仍固定到镜像 digest。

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

导入会在配置校验通过后复制来源目录下的 `stats.json`，也识别原生安装和上游脚本的工作目录。目标已有 `data/stats.json` 时会停止，请保留原数据并改用空目录。用 `--from` 导入的配置，只会改监听方式：`http_addr` 改为容器内的 0.0.0.0:8080，gRPC 只在容器内监听。原来用 `grpc://` 上报的客户端，需要改为 `https://域名/report`。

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
| `ssr.sh --version TAG upgrade` | 切换到指定版本（也可用来降级） | `bash ssr.sh --version v1.8.2-255ff33-r2 upgrade` |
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
| `--skip-probe` | 安装、迁移或修改时跳过 HTTP 预检，适合离线配置 | `bash ssr.sh client migrate --skip-probe` |
| `--extra "参数"` | 额外的 stat_client 参数 | `--extra "-n --vnstat-mr 1"` |
| `client reconfig` | 修改配置，只改给出的项；不带参数时逐项询问（回车保留原值） | `bash ssr.sh client reconfig --addr https://status.example.com/report` |
| `client test` | 测试当前配置能否通过服务端认证 | `bash ssr.sh client test` |
| `client migrate` | 接管上游 status.sh 安装的客户端 | `bash ssr.sh client migrate` |

### 服务端

| 命令 | 作用 | 示例 |
|---|---|---|
| `server install [--http 地址:端口] [--grpc 地址:端口]` | 安装服务端；在终端里会询问监听地址 | `bash ssr.sh server install` |
| `server add-host [名字] [--alias 别名] [--location 位置]` | 新增主机并打印密码，名称不允许冒号，点号按字面匹配。不写名字时逐项询问 | `bash ssr.sh server add-host hk1 --location hk` |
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
| `SSR_VERSION` | 同 `--version`，未设置时读取 `/etc/serverstatus/version.pin`，再回退到 `latest` |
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
zdz/ServerStatus-Rust master ──每天检查──▶ build.yml ──▶ Release v<版本>-<短SHA>-r<构建修订号>
                                                       ├ stat_{server,client}-{x86_64,aarch64}-unknown-linux-musl
                                                       ├ SHA256SUMS、RELEASE（tag、上游 commit、构建补丁）
                                                       └ GitHub 构建证明（attestation）

ssr.sh ──▶ 按 --version、SSR_VERSION、version.pin 或 latest 选择版本
       ──▶ SHA256SUMS 始终直接从 github.com 获取，二进制必须与之一致
       ──▶ 机器上有已登录的 gh 时，额外校验构建证明（SSR_ATTEST=1 表示必须校验）
```

- 定时任务每天检查上游。Release 已发布但 GHCR 缺少相应镜像时，下一次检查同一提交会校验 Release 的构建证明和文件哈希，单独补建镜像。也可以在 Actions 页面手动 Run workflow，指定任意上游分支、tag 或 SHA。
- 需要编译时，工作流读取上游 server、client 和 common 的 `rust-version`，以三者中的最高要求选择 Rust 版本系列。旧提交最低使用 1.97。两个架构使用该系列同一个最新稳定补丁版，分别核对编译器版本，发布时将完整版本写入 `RELEASE`。
- 不会自动更新任何机器：只有在机器上执行 `install` 或 `upgrade` 时才会安装新版本，出问题可以用 `rollback` 回到上一版。**批量部署时建议用 `--version` 固定成在测试机上验证过的版本。**
- 新版上游自行初始化 Rustls 和 JWT 的 `ring` 后端。旧版仍按需应用 AWS-LC 兼容补丁。普通 gRPC TLS 保留上游内置的 Mozilla 根证书，同时加载系统 CA。mTLS 继续使用指定的 `ca.pem`。构建脚本还会移除启动和调试日志中的明文凭据。补丁位于 [ci/](ci/)，实际应用的清单写入 Release 的 `RELEASE`。无法识别的源码变更会中止构建。
- 每种架构都要通过实际的 gRPC TLS 和 mTLS 上报、管理员 JWT 登录和凭据日志检查，才会发布。构建修订号独立于上游提交，旧版二进制不会随安装脚本更新。使用原生 gRPC TLS 前请先确认对应修复版已发布并升级两端。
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
- 旧构建可能已将 admin 密码写入日志，升级后建议更换密码。新构建不会输出管理密码，导入配置时请填好 `admin_pass` 和 `jwt_secret`。留空时上游会在每次启动时随机生成，无法从日志找回。
- Docker 部署只经反代提供 HTTP 上报，不发布 gRPC。
- 服务端没有处理 SIGHUP，所以改配置后需要 restart（`server edit`、`add-host`、`remove-host` 会自动重启）。
- `server add-host` / `remove-host` 只处理 `[[hosts]]` 表写法；上游示例那种内联 `hosts = [...]` 请用 `server edit` 修改。
- `client test` 只能测试 http/https 地址；gRPC 地址在安装和迁移时跳过预检，单独执行 `client test` 会返回不支持。

## 本地回归测试

在仓库根目录运行以下命令。脚本测试用临时目录模拟系统服务、下载和认证，不会访问实际服务器。

```bash
python3 -m unittest discover -s tests  # Python 3.11+
shellcheck -S warning ssr.sh ssr-client.sh ci/*.sh tests/*.sh
docker run --rm --network none -v "$PWD:/review:ro" ubuntu:24.04 bash /review/tests/installer.sh
```

另可在 Linux 上运行 `bash tests/tls.sh /path/to/stat_server /path/to/stat_client` 测试实际二进制。需要 openssl、curl、Python 3 以及空闲的本机端口 18080 和 19394。
