# serverstatus-installer

为 [zdz/ServerStatus-Rust](https://github.com/zdz/ServerStatus-Rust) 提供的**自建构建 + 加固安装脚本**。不 fork 上游代码：本仓库只有构建 workflow（每天自动构建上游 master 的新提交）和安装脚本 `ssr.sh`（默认装最新版，也可指定版本）。

## 为什么不用上游的 status.sh

- 下载时关闭了证书校验（`--no-check-certificate`），也没有哈希或签名校验。
- 如果 `/tmp/stat_server`、`/tmp/stat_client` 或 `/tmp/config.toml` 已经存在，脚本会直接把它们装成 root 服务。
- 上游最新 Release 仍是 v1.8.1（2024-03-18），之后的依赖安全修复都没有发布。
- 压缩包自带的示例配置（主机 h1/p1、分组密码 `pp`）会被原样用作正式配置，并监听 0.0.0.0。
- 服务以 root 运行，客户端密码写在全员可读的 unit 文件里。

## 工作方式

```
zdz/ServerStatus-Rust master ──每天检查──▶ build.yml ──▶ Release v<版本>-<短SHA>
                                                       ├ stat_{server,client}-{x86_64,aarch64}-unknown-linux-musl
                                                       ├ SHA256SUMS、RELEASE（tag 与上游 commit）
                                                       └ GitHub 构建证明（attestation）

ssr.sh ──▶ 默认安装 latest，或用 --version v1.8.2-255ff33 指定版本
       ──▶ SHA256SUMS 始终直接从 github.com 获取，二进制必须与之一致
       ──▶ 机器上有已登录的 gh 时，额外校验构建证明（SSR_ATTEST=1 表示必须校验）
```

- 上游 master 出现新提交后，最迟一天内会生成新的 Release。也可以在 Actions 页面手动 Run workflow，指定任意上游分支、tag 或 SHA。
- 不会自动更新任何机器：只有在机器上执行 `install` 或 `upgrade` 时才会安装新版本，出问题可以用 `rollback` 回到上一版。
- 构建时只打一个补丁：上游 09c1781（2026-01-29）把 jsonwebtoken 升到 10，却没有启用加密后端，导致任何带格式正确 Bearer token 的 `/api/admin/*` 请求都会让 stat_server 崩溃（无需凭据）。workflow 为 jsonwebtoken 启用 `aws_lc_rs`（该 crate 已在 Cargo.lock 中，不引入新依赖）；上游修好后补丁会自动跳过。已打的补丁写在 Release 的 RELEASE 文件里。
- 构建产物是静态 musl 二进制，不使用 UPX，并在 x86_64 和 aarch64 原生 runner 上分别构建。
- 公开仓库连续 60 天没有提交时，GitHub 会自动停用定时任务。需要时去 Actions 页面重新启用即可。

## 在机器上使用

```bash
curl --proto '=https' -fsSLo ssr.sh https://raw.githubusercontent.com/l1ngth6/serverstatus-installer/main/ssr.sh
sudo bash ssr.sh help
sudo bash ssr.sh releases                 # 查看最近的版本
sudo bash ssr.sh --version v1.8.2-255ff33 client upgrade   # 指定版本（默认 latest）
```

### 服务端

```bash
sudo bash ssr.sh server install                 # 默认监听 127.0.0.1:8080 / 127.0.0.1:9394，并打印 admin 密码
sudo bash ssr.sh server add-host hk1 --alias "HK 1" --location hk   # 打印这台主机的密码（只显示一次）
```

把 8080 端口放到 TLS 反代后面，例如 Caddy：

```
status.example.com {
    reverse_proxy 127.0.0.1:8080
}
```

### 客户端

```bash
# 交互输入密码
sudo bash ssr.sh client install --addr https://status.example.com/report --user hk1
# 批量部署：密码走 stdin，不出现在命令行和 ps 中
printf '%s\n' "$PW" | ssh hk1 'sudo bash ssr.sh client install --addr https://status.example.com/report --user hk1 --pass-file -'
# 额外的 stat_client 参数
sudo bash ssr.sh client install ... --extra "-n --vnstat-mr 1"
```

### 从上游 status.sh 迁移

```bash
sudo bash ssr.sh client migrate   # 读取旧 stat_client.service 的 -a/-u/-p，迁移到 /etc/serverstatus/client.env
sudo bash ssr.sh server migrate   # 复制旧 config.toml 到 /etc/serverstatus/server.toml，并提示危险配置
```

迁移时旧 unit 会备份到 `/var/backups/serverstatus/<时间>/`。新服务起不来就自动恢复旧服务。`/opt/ServerStatus` 保持原样，确认没问题后再手动删除。

### 其他命令

`ssr.sh {client|server} upgrade | rollback | uninstall [--purge]`，`ssr.sh status`，`ssr.sh releases`。

`SSR_MIRROR=https://gh-proxy.com/` 可以让二进制下载走镜像。SHA256SUMS 仍然直接从 github.com 获取，所以镜像无法替换二进制。

## 安装后的布局

| 路径 | 权限 | 内容 |
|---|---|---|
| `/opt/serverstatus/bin/stat_*`（以及 `.prev`） | root 0755 | 二进制和上一版本 |
| `/etc/serverstatus/client.env` | root 0600 | 客户端地址、用户名和密码（由 systemd 读取） |
| `/etc/serverstatus/server.toml` | root:serverstatus 0640 | 服务端配置 |
| `/etc/systemd/system/ssr-{client,server}.service` | 0644 | 不含密钥 |

客户端以 `DynamicUser` 运行，服务端以系统用户 `serverstatus` 运行。两者都没有任何 capability，并启用了 `ProtectSystem=strict`、`NoNewPrivileges`、`MemoryDenyWriteExecute`、`SystemCallFilter=@system-service` 等限制。

## 已知限制

- 客户端启动时会解析 CT/CM/CU 探测域名。DNS 失败时上游代码会直接 panic，由 systemd 每 5 秒自动重启。
- 开启 vnstat（`-n`）时，客户端需要以只读方式访问 `/var/lib/vnstat`；如果 vnstat 使用 WAL 模式，可能需要额外放开权限（未测试）。
- 服务端每次启动都会把 admin 密码打印到 journal（上游行为）。
- 服务端没有处理 SIGHUP，所以不提供 reload，改配置后需要 restart。
