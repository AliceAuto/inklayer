# 快速开始

本文从零启动一个 Vessel PDF 服务端，并用 Windows 或 Android 客户端写下第一条笔迹。
整个过程不需要账号，也不需要把 PDF 上传到任何第三方。

## 1. 前置条件

| 方式 | 需要 |
| --- | --- |
| Docker（推荐） | Docker Engine 24+ 与 Compose v2 |
| 源码运行 | Rust 1.85+、Git；客户端另需 Flutter 3.50+ |
| 客户端 | Windows 10/11 x64，或 Android 8.0+ arm64 设备 |

服务端默认只监听 `127.0.0.1:7801`。局域网使用时需要显式绑定到 `0.0.0.0`，
并通过防火墙或反向代理限制访问；不要把无 TLS 的端口直接暴露到公网。

## 2. 启动服务端

```bash
git clone https://github.com/AliceAuto/vessel-pdf.git
cd vessel-pdf
cp .env.example .env
```

编辑 `.env`，把 `INKLAYER_TOKEN` 换成一个强随机值：

```bash
openssl rand -hex 32
```

准备目录并启动：

```bash
mkdir -p vault data
docker compose up -d --build
docker compose ps
curl -s http://127.0.0.1:7801/api/v1/health
```

健康检查会返回类似：

```json
{
  "status": "ok",
  "version": "0.1.0",
  "docs": 3,
  "quarantined": 0,
  "active_docs": 0,
  "render_available": false,
  "uptime_ms": 1200,
  "watch_roots": ["/vault"]
}
```

`render_available` 为 `false` 表示还没有 pdfium：同步和 PDF 烘焙可用，但客户端拿不到
页面瓦片。要启用渲染，把 pdfium 动态库所在目录挂载到容器的 `/opt/pdfium`
（参见 [self-hosting.md](self-hosting.md#pdfium)）。

## 3. 放入 PDF

把 PDF 放进 `vault/`。默认 compose 把宿主机的 `./vault` 挂载为 `/vault`，
服务端会自动扫描并建立索引：

```text
vault/
├── paper.pdf
└── notes/
    └── meeting.pdf
```

也可以把 `INKLAYER_VAULT` 指向现有 Obsidian 附件目录：

```dotenv
INKLAYER_VAULT=/home/me/vault/attachments
```

修改后重启：

```bash
docker compose up -d
```

> `vault/` 只是默认路径。PDF 也可以在 NAS/共享目录里，只要服务端挂载后能读取；
> 它不必位于服务端进程所在机器的本地磁盘。若 PDF 只在客户端本机、服务端完全看不到，
> 当前 `by-path` 无法索引，详见 [self-hosting.md](self-hosting.md#控制面与资源面是两件事)。

服务端会在日志中报告索引结果：

```bash
docker compose logs -f inklayer
```

## 4. 安装并连接客户端

从 [Releases](https://github.com/AliceAuto/vessel-pdf/releases/latest) 下载对应安装包：

- Windows：`VesselPDF_0.4.51_x64-setup.exe`
- Android：`vessel-pdf-0.4.51-arm64.apk`

安装后打开客户端，在连接页填写：

| 字段 | 示例 | 说明 |
| --- | --- | --- |
| 服务端地址 | `http://192.168.1.10:7801` | 手机不能使用 `127.0.0.1`（除非 adb reverse） |
| Token | `.env` 中的值 | 存在系统安全存储中 |

点击连接。成功后进入文档库，选择 PDF 即可打开。

> Android release 包默认禁止明文 HTTP。局域网自托管建议使用 HTTPS 反代；
> 本地调试可用 `adb reverse tcp:7801 tcp:7801` 后连接 `http://127.0.0.1:7801`。
> 详见 [self-hosting.md](self-hosting.md#tls)。

## 5. 写下第一条笔迹

1. 选择钢笔工具；
2. 用手写笔或鼠标在页面上书写；
3. 抬笔后约 3 秒，服务端把笔迹写入 PDF；
4. 用 Obsidian、Acrobat 或任意 PDF 阅读器重新打开该文件，即可看到原生批注。

同步层是实时的：如果另一台客户端打开同一文档，笔迹会先通过 CRDT 出现在画布上，
随后再落到 PDF 文件。PDF 烘焙有 3–10 秒防抖，这是预期行为。

## 6. 验证写入

查看文档列表：

```bash
curl -s -H "Authorization: Bearer $INKLAYER_TOKEN" \
  http://127.0.0.1:7801/api/v1/docs
```

强制立即烘焙某文档（`wait=1` 会等待完成）：

```bash
curl -s -X POST -H "Authorization: Bearer $INKLAYER_TOKEN" \
  "http://127.0.0.1:7801/api/v1/docs/<doc_id>/flush?wait=1"
```

在 PDF 中搜索 `inklayer_v1_` 或在阅读器的注释面板中应能看到新增注释。

## 下一步

- [配置项](configuration.md)
- [自托管与 TLS](self-hosting.md)
- [客户端构建](client-builds.md)
- [故障排查](troubleshooting.md)
