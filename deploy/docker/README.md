# 用 Docker Compose 手动部署服务端（NPM + Cloudflare）

链路：客户端 / 访客 → Cloudflare → Nginx Proxy Manager → 容器 `serverstatus:8080`

本目录有两个文件：

- [`compose.yaml`](compose.yaml)：直接可用的 compose 文件
- [`config.example.toml`](config.example.toml)：最小的服务端配置

`ssr.sh docker init` 生成的目录结构和 compose 内容与这里相同，二者可以混用。比如先手动部署，之后再用 `ssr.sh docker add-host`、`ssr.sh docker upgrade` 管理。只是在 `~/docker/serverstatus` 之外的目录手动部署时，要先告诉脚本目录在哪：`export SSR_DOCKER_DIR=/path/to/dir`。

## 前提

- 已装好 Docker 和 Compose v2。下文的 `dc` 是 `docker compose` 的别名，比如 `dc up` 就是 `docker compose up -d`。
- 宿主机已经在运行 Nginx Proxy Manager（NPM），并且有外部网络 `dockernetwork`；需要隔离时还有 `safernet`。
- 服务端容器不发布任何端口，只接入共享网络，由 NPM 用容器名反代。

## 部署

示例使用 `v1.8.2-255ff33-r2`。部署前请确认目标 tag 已在 GHCR 发布，或将示例中的版本替换成已验证的修复版。

```bash
mkdir -p ~/docker/serverstatus/data && cd ~/docker/serverstatus
base=https://raw.githubusercontent.com/l1ngth6/serverstatus-installer/main/deploy/docker
curl -fsSL -o compose.yaml "$base/compose.yaml"
curl -fsSL -o config.toml "$base/config.example.toml"

# 生成随机密码。host1 的密码要记下来，客户端安装时要用
sed -i "s/__ADMIN_PASS__/$(openssl rand -hex 24)/; s/__JWT_SECRET__/$(openssl rand -hex 32)/; s/__HOST1_PASS__/$(openssl rand -hex 24)/" config.toml
grep -n '__' config.toml   # 应当没有输出

# 容器以 65532 运行：配置给它读权限，数据目录给它写权限
sudo chown "$(id -un)":65532 config.toml && chmod 640 config.toml
sudo chown 65532:65532 data && sudo chmod 700 data

docker compose up -d && docker compose logs     # 即 dc up && dc logs
```

日志里出现 `listening on http://0.0.0.0:8080` 就说明已经启动了。从 `-r2` 构建开始，服务端不再打印 admin 密码。请在配置中设置固定的随机密码。旧版日志可能留有旧密码，升级后建议更换。还可以从宿主机直接测一下：

```bash
curl -s -o /dev/null -w '%{http_code}\n' "http://$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' serverstatus):8080/"   # 200
```

改配置后用 `docker compose restart` 让它生效。改之前可以先检查语法，检查不会影响正在运行的容器：

```bash
docker run --rm --network none --read-only --user 65532:65532 -v "$PWD/config.toml:/config/config.toml:ro" \
  ghcr.io/l1ngth6/serverstatus-server:v1.8.2-255ff33-r2 -t -c /config/config.toml
```

### 凭据为什么放在 config.toml，而不是 .env

按约定，凭据应放进 `.env`（权限 600），`compose.yaml` 里不写明文。但 stat_server 只从 `config.toml` 读取密码，不支持环境变量，所以这里把 `config.toml` 当作凭据文件：

- 权限 640，属组 65532，只有你和容器能读；
- 随机值同样用 `openssl rand -hex` 生成；
- 不提交到 git，也不要贴出来。

`compose.yaml` 本身不含任何密码，可以放心贴出或提交。

## 网络：dockernetwork 还是 safernet

默认用 `dockernetwork`。理由：探针服务端无法控制客户端，客户端不会执行服务端下发的任何命令。所以即使服务端被攻破，最坏结果也只是假数据、假通知，以及泄露各主机的上报密码（拿到这些密码也只能伪造上报）。它属于普通的对外服务。

接入 `dockernetwork` 后，同一网络里的其他容器可以直接访问 `serverstatus:8080`。这条路径不经过 NPM 和 Cloudflare，也就是说能直接访问 `/report` 和管理接口。如果不希望这样，就把 compose 里的两处 `dockernetwork` 都换成 `safernet`，并把 NPM 也接入 `safernet`。

## Nginx Proxy Manager

Proxy Hosts → Add Proxy Host：

| 项 | 值 |
|---|---|
| Domain Names | `status.example.com` |
| Scheme | `http` |
| Forward Hostname / IP | `serverstatus`（容器名） |
| Forward Port | `8080` |
| Websockets Support | 关（页面通过轮询 `/json/stats.json` 刷新） |
| Block Common Exploits | 开 |
| SSL | Cloudflare 源站证书（泛域名，Custom），Force SSL、HTTP/2 Support 都打开 |

Advanced 的注意事项：

- 不要在这里写 `real_ip_header`。它已经在全局 `server_proxy.conf` 里声明过，重复写会导致 NPM 起不来。
- 可选：只允许经 Cloudflare 回源（前提是全局的 `geo` 已配置）：

  ```nginx
  if ($cf_origin_allowed = 0) { return 403; }
  ```

- 可选：`/detail`、`/map` 和 `/api/admin/` 本身需要 admin 登录，但登录接口 `/api/admin/authorize` 可以被暴力尝试。如果只有自己使用，可以在 Custom Locations 里给这几个路径加 NPM Access List，或者在 Cloudflare Access 里保护它们。`/`、`/json/stats.json`、`/report` 要保持开放：首页和数据接口给访客用，`/report` 给客户端用（它有自己的密码认证）。
- 可选：`/i` 是上游的一键安装脚本生成接口，用 ssr.sh 时用不到，可以用 `location = /i { return 404; }` 关掉。

## Cloudflare

- 域名开橙云，SSL/TLS 设为 **Full (strict)**（NPM 上用的是源站证书）。
- **Bot Fight Mode 可能拦截客户端上报。** stat_client 每秒向 `/report` POST 一次，User-Agent 是 `stat_client/<版本>`，可能被当作自动化流量（本仓库没有在真实的 Cloudflare 上验证过）。
  - Pro 及以上套餐（Super Bot Fight Mode）：加一条 WAF 自定义规则，条件是 `http.host eq "status.example.com" and http.request.uri.path eq "/report"`，动作选 Skip，跳过 Super Bot Fight Mode 和托管规则。
  - 免费套餐：Bot Fight Mode 不能被 WAF 规则跳过，只能对整个域关闭它。
  - 另外，也不要对这个主机名设置 Managed Challenge、JS Challenge 之类的规则。
- 缓存：Cloudflare 默认不缓存 `.json` 和 POST 请求，所以无需额外设置。但不要给这个主机名加 Cache Everything 之类的缓存规则，否则页面数据会停住不更新。
- 免费套餐的 100 秒超时对这里没有影响，所有请求都很短。

## 客户端

上报地址是 `https://status.example.com/report`。用本仓库的 ssr.sh：

```bash
sudo bash ssr.sh client install --addr https://status.example.com/report --user host1
# 已经装好的客户端改地址：
sudo bash ssr.sh client reconfig --addr https://status.example.com/report
```

`client install` 和 `client reconfig` 会先测试一次认证，测试通过才写入配置。如果测试返回 403 或者是一个网页，多半是 Cloudflare 拦截了，参照上一节处理。

## 从 aaPanel（或上游 status.sh）迁移

1. 新建目录 `~/docker/serverstatus`，按上面的步骤放好 `compose.yaml` 和空的 `data/`。
2. 把旧的 `config.toml` 复制过来，然后修改：
   - `http_addr = "0.0.0.0:8080"`
   - `grpc_addr = "127.0.0.1:9394"`
   - `grpc_tls = 0`
   - 删掉上游示例里的演示主机和演示分组（密码是 `p1`…`p4`、`pp` 的那些），确认 `admin_pass` 和 `jwt_secret` 都已填写。
3. 旧的工作目录里如果有 `stats.json`（各主机的月流量基数），也复制到 `data/`。
4. 修正权限（同上），然后 `dc up && dc logs`。
5. 在 NPM 上为**同一个域名**建好 Proxy Host，再把 Cloudflare DNS 指向这台机器。这样用 HTTP 上报的客户端不用改任何设置。用 `grpc://` 上报的客户端需要改成 HTTPS 上报：`ssr.sh client reconfig --addr https://域名/report`。
6. 确认所有主机都在线后，删除 aaPanel 上的站点和旧进程。

用 ssr.sh 可以一步完成第 1–4 步：

```bash
sudo bash ssr.sh docker init --from /旧/config.toml --network dockernetwork
```

脚本先校验配置，之后才复制流量基数。目标目录已有 `data/stats.json` 或 `data` 为符号链接时会拒绝导入，请使用新的空目录。

## 升级与回滚

镜像由本仓库的 CI 从上游源码构建：带构建补丁，不含任何配置，以 65532 用户运行。新版本出现在 [Releases](https://github.com/l1ngth6/serverstatus-installer/releases)，镜像的 tag 与 Release 的 tag 相同。

```bash
cd ~/docker/serverstatus
cp compose.yaml compose.yaml.prev
sed -i 's|serverstatus-server:v[^ ]*|serverstatus-server:<新tag>|' compose.yaml
docker compose pull && docker compose up -d && docker compose logs
# 有问题就回滚：
mv compose.yaml.prev compose.yaml && docker compose up -d
```

也可以用 `sudo bash ssr.sh docker upgrade [--version TAG]`。它会先用新镜像检查当前配置，检查通过才切换；切换前把旧版本保存为 `compose.yaml.prev`，之后用 `ssr.sh docker rollback` 可以退回。

ssr.sh 还会核对两项：

- 镜像里的 stat_server 与 Release 的 SHA256SUMS 是否一致；
- 机器上有已登录的 gh 时，再校验镜像的构建证明。

想手动校验构建证明时，可以执行：

```bash
gh attestation verify oci://ghcr.io/l1ngth6/serverstatus-server:<tag> --repo l1ngth6/serverstatus-installer
```

**关于 Watchtower。** compose 里加了 `com.centurylinklabs.watchtower.enable=false`，并且固定到具体 tag。原因是 `:latest` 每天跟随上游 master 自动构建，而上游 master 出过不需要凭据就能让服务端崩溃的漏洞（本仓库的构建已打补丁修复）。也可以去掉这个标签并改用 `:latest`，让 Watchtower 自动更新，但这样未经测试的上游提交会直接进入生产环境。

## 容器带来的实际收益

compose 里的限制：

- 非 root 用户（65532）；
- 只读根文件系统；
- 去掉全部 capabilities，并设置 `no-new-privileges`；
- 限制进程数和内存；
- 不发布端口；
- 镜像是 distroless static，里面没有 shell 和包管理器。

如果 stat_server 本身被攻破，攻击者能拿到的只有这个容器：没有 shell，只能写 `/data` 和 `/tmp`，也看不到宿主机的其他文件。

需要说清楚的几点：

- 原生部署（`ssr.sh server install`）的 systemd 沙箱也是同一级别的隔离：
  - `ProtectSystem=strict`、非 root；
  - 系统调用过滤；
  - `systemd-analyze security` 评分 1.1。

  所以 Docker 版不是因为更安全才更好，它的好处主要是符合你现有的 NPM 和 Docker 体系，备份或迁移只需要处理一个目录。
- 容器与宿主机共用内核，内核漏洞可以越过这两种隔离。能操作 Docker 的用户（docker 组）等同于 root。
- 有一项风险容器挡不住：密码经过 Cloudflare 时会被解密。Cloudflare 在 TLS 两端之间，能看到客户端的上报密码和上报数据。这是使用 CDN 代理的固有代价。介意的话，可以给这个主机名关掉橙云，直连 NPM。

## 为什么不用上游的镜像

上游的 `idoge/stat_server` 有这些问题：

- 停在 2024-03 的 1.8.1，此后没有更新；
- 镜像里打包了带演示密码的 `config.toml`；
- 以 root 运行；
- 上游的 compose 在所有网卡上发布了 8080 和 9394 两个端口；
- 上游的 Dockerfile 用 Rust 1.76 编译，已经编译不了现在的 master。

本仓库的镜像来自同一份经过 SHA-256 和构建证明校验的二进制，只加了一个 distroless 外壳。

## 检查清单

- [ ] 目录 `~/docker/serverstatus`，只有 `compose.yaml`、`config.toml`、`data/`
- [ ] `config.toml`：没有 `__` 开头的占位符、没有演示主机，admin_pass/jwt_secret 已填，权限 640 属组 65532
- [ ] `data/` 属主 65532，权限 700；迁移时已带上旧的 `stats.json`
- [ ] 镜像固定到具体 tag，带 `watchtower.enable=false`
- [ ] 无 `ports:`，只接入 `dockernetwork`（或 `safernet`）
- [ ] NPM：Forward `serverstatus:8080`，源站证书，Force SSL，Block Common Exploits；Advanced 里没有 `real_ip_header`
- [ ] Cloudflare：Full (strict)；`/report` 不受 Bot Fight Mode 和质询影响；没有 Cache Everything
- [ ] 客户端用 `https://域名/report`，`ssr.sh client test` 通过
- [ ] 旧的 aaPanel 站点和进程已删除
