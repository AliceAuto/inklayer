# 自托管

Vessel PDF 的目标是“一台自己的小服务器 + 自己的 PDF”。本文覆盖正式部署时的
TLS、pdfium、备份、升级和更新通道。

## 部署拓扑

```text
客户端 ──HTTPS/WSS──> Caddy / Nginx ──HTTP──> inklayer-server:7801
                                              │
                                              ├── /vault   （PDF，读写）
                                              └── /data    （索引/锁/快照）
```

- 服务端是 PDF 的**唯一写入者**。不要让两个服务端同时管理同一个 PDF 目录。
- 反代必须转发 WebSocket Upgrade（`/api/v1/docs/{id}/ws`、`/api/v1/control/ws`）。
- 不要把 `data/` 挂载到网络共享；SQLite 锁语义依赖本地文件系统。

## 控制面与资源面是两件事

Vessel PDF 的“召唤”走的是**控制面**，不需要移动 PDF：

```text
Obsidian 插件 / 控制请求
        │  doc_id + page + target
        ▼
   inklayer-server  ──控制 WebSocket──>  在线客户端
```

服务端可以部署在任意一台机器上，只要插件和客户端都能访问它。控制面只交换文档
标识、页码和目标设备，不传 PDF 字节。

**资源面**则是另一回事：当前实现中，服务端要索引、渲染瓦片并把注释写回 PDF，
所以服务端进程必须能读取该 PDF。这里的“能读取”不等于“PDF 必须在服务端本机磁盘”：

- 可以在服务端本机；
- 可以在 NAS / SMB / NFS / 共享目录，只要服务端挂载后路径可读；
- 可以是同一台 Obsidian 机器上的目录，服务端通过共享挂载访问。

如果 PDF **只存在于 Obsidian 客户端本机**，而服务端完全看不到该路径，那么当前的
`/api/v1/docs/by-path` 无法工作。要支持这种完全解耦，需要额外的资源代理/上传通道，
或把渲染与烘焙也下放到客户端；这不在当前版本范围内。

## TLS

生产环境不要直接暴露明文端口。用 Caddy 自动证书：

```caddyfile
inklayer.example.com {
    encode zstd gzip
    reverse_proxy 127.0.0.1:7801 {
        header_up Host {host}
        header_up X-Real-IP {remote_host}
    }
}
```

仓库提供 [infra/Caddyfile.example](../infra/Caddyfile.example)。
Nginx 需要显式设置：

```nginx
location / {
    proxy_pass http://127.0.0.1:7801;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "upgrade";
    proxy_set_header Host $host;
    proxy_read_timeout 3600s;
}
```

如果只在内网使用，也建议使用 Caddy 的内部 CA 或自签证书，并在客户端信任该 CA；
Android release 包默认拒绝明文 HTTP。

## pdfium

瓦片与裁剪依赖 pdfium；同步与烘焙不依赖。从
[pdfium-binaries](https://github.com/bblanchon/pdfium-binaries/releases) 下载对应平台压缩包，
解压到宿主目录后挂载：

```yaml
services:
  inklayer:
    volumes:
      - ./pdfium:/opt/pdfium:ro
```

并取消 `docker-compose.yml` 中该挂载的注释。容器内路径固定为 `/opt/pdfium`，
库文件应直接位于该目录（`libpdfium.so` 或 `pdfium.dll`）。

验证：

```bash
curl -s http://127.0.0.1:7801/api/v1/health | jq .render_available
```

`true` 表示渲染池已加载。

## 备份

PDF 是主要数据，CRDT 状态会持续烘焙回 PDF。备份建议：

1. 先强制刷新所有活动文档：
   ```bash
   curl -s -X POST -H "Authorization: Bearer $INKLAYER_TOKEN" \
     "http://127.0.0.1:7801/api/v1/docs/<doc_id>/flush?wait=1"
   ```
2. 停止服务端（或至少停止写入）；
3. 复制 `vault/` 和 `data/`。

只备份 PDF 也能恢复最终笔迹，但尚未烘焙的最后几秒可能丢失；`data/` 还包含索引、
快照和文档锁。恢复时保持目录结构不变，服务端会重新校验内容寻址的 `doc_id`。

## 升级

```bash
git pull
docker compose build --pull
docker compose up -d
curl -s http://127.0.0.1:7801/api/v1/health
```

服务端启动时自动执行 SQLite migrations。升级前建议先备份。
如果跳过多个版本，先阅读 [CHANGELOG.md](../CHANGELOG.md)。

## 客户端更新通道

服务端可以托管自己的客户端更新清单：

```bash
# Flutter 通道（Windows 安装包 + Android APK）
node scripts/publish-flutter-release.mjs 0.4.56 --notes "..."
```

把 `INKLAYER_RELEASES_DIR` 指向生成的 `releases/` 目录；从仓库根目录直接运行服务端时，
若 `./releases/latest-flutter.json` 存在会自动使用该目录，无需额外设置。用仓库自带的
`docker-compose.yml` 时该目录已默认挂载到容器 `/releases`（只读），只需把清单与安装包
放进宿主机的 `releases/`（或设置 `INKLAYER_RELEASES_HOST_DIR`）：

```dotenv
# 宿主机原生运行服务端时：
INKLAYER_RELEASES_DIR=/srv/inklayer/releases
# Docker 部署时（compose 内的服务端固定读取 /releases）：
# INKLAYER_RELEASES_HOST_DIR=./releases
```

验证更新接口（需要有效 token）：

```bash
curl -s -H "Authorization: Bearer $INKLAYER_TOKEN" \
  http://127.0.0.1:7801/api/v1/releases/flutter/latest | jq .version
```

返回 404/空说明服务端没有读到 `latest-flutter.json`；Android/Windows 客户端在
检查失败时会静默跳过，不会弹出任何提示。

服务端每 15 秒扫描一次目录；版本变化时通过 `DOC_EVENT(kind=9)` 广播。
客户端在启动、每 2 分钟、回到前台以及收到推送时检查更新。

也可以不使用自托管通道，直接从
[GitHub Releases](https://github.com/AliceAuto/vessel-pdf/releases) 下载。
两条通道互不影响。

## 反向代理认证（可选）

Vessel PDF 自身只校验 Bearer Token。如果服务暴露在公网，建议在反代再加一层：

- 仅允许 VPN / Tailscale / WireGuard 网段；
- 或在 Caddy 前加 Basic Auth / OAuth；
- 或使用 mTLS。

不要在 URL 中携带 token（例如 `<img src="...?token=">`）——反代和访问日志会记录
完整 URL。Flutter 客户端使用 `Authorization` 头；仅 PDF 瓦片/裁剪在少数场景使用
查询参数，正式部署应确保日志不记录查询串。

## 资源建议

| 规模 | CPU | 内存 | 说明 |
| --- | --- | --- | --- |
| 个人 / 单用户 | 2 核 | 1–2 GB | 关闭或限制渲染线程 |
| 家庭 / 小团队 | 4 核 | 4 GB | `INKLAYER_RENDER_THREADS=2` |
| 大文档 / 多人 | 8 核+ | 8 GB+ | 提高 `INKLAYER_MAX_ACTIVE_DOCS` 与渲染缓存 |

实际瓶颈通常是 PDF 首次解析与瓦片渲染，而不是 CRDT 同步。
