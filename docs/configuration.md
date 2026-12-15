# 配置

服务端全部通过环境变量配置，不需要配置文件。默认值来自
`server/src/config.rs`；修改默认值时应同步更新本文与 `docker-compose.yml`。

## 服务端环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `INKLAYER_BIND` | `127.0.0.1:7801` | 监听地址。容器内通常为 `0.0.0.0:7801`。 |
| `INKLAYER_DATA_DIR` | `./data` | SQLite 索引、锁、快照与临时文件。必须可写。 |
| `INKLAYER_WATCH_ROOTS` | 当前目录 | 自动扫描/监听的 PDF 根目录，多个路径用系统分隔符（Windows `;`，Unix `:`）。 |
| `INKLAYER_TOKEN` | `dev-token-change-me` | Bearer Token。未设置时服务端会告警并使用不安全的开发 token；生产必须设置。 |
| `INKLAYER_ALLOWED_ORIGINS` | 空 | 额外允许的 CORS Origin，逗号分隔。默认不附加任何 Origin。 |
| `INKLAYER_MAX_FILE_BYTES` | `2147483648`（2 GiB） | 超过该大小的 PDF 跳过索引。 |
| `INKLAYER_MAX_ACTIVE_DOCS` | `256` | 常驻内存的文档上限，空闲文档会被驱逐。 |
| `INKLAYER_RENDER_THREADS` | CPU 核数的一半，限制在 2–4 | pdfium 渲染线程数。 |
| `INKLAYER_RENDER_CACHE_MB` | `256`（限制 16–2048） | 渲染缓存上限。 |
| `INKLAYER_PDFIUM_PATH` | 空 | 包含 `pdfium.dll` / `libpdfium.so` 的目录。缺失时渲染接口 503。 |
| `INKLAYER_RELEASES_DIR` | 空（自动发现 `./releases`） | 客户端更新清单与安装包目录。为空时若当前目录的 `releases/latest-flutter.json` 存在则自动使用 `./releases`，否则更新接口不提供内容。 |
| `INKLAYER_ALLOW_SIGNED_PDF` | `false` | 允许对已签名 PDF 做增量写入；会破坏数字签名。 |
| `INKLAYER_RESTRICT_TO_WATCH_ROOTS` | `false` | 为 `true` 时 `by-path` 仅允许 `watch_roots` 内的 PDF。 |
| `INKLAYER_LOG_PATHS` | `false` | 日志中输出完整路径（默认只输出文件名）。 |
| `INKLAYER_TEXT_FONT` | 自动查找 | `/FreeText` 烘焙使用的 TTF/OTF/TTC 字体路径。 |
| `INKLAYER_TEXT_FONT_INDEX` | `0` | TTC 字体集合内的索引。 |
| `RUST_LOG` | `info,inklayer_server=debug`（源码） / `info`（容器） | `tracing` 过滤表达式。 |

### 路径与权限

- `INKLAYER_WATCH_ROOTS` 会做 canonicalize；路径不存在时服务端启动失败。
- `INKLAYER_DATA_DIR` 与 PDF 目录需要服务端进程可读写。容器内用户 UID 为 `10001`。
- `by-path` 默认允许读取服务端进程可读的任意 PDF；多人环境应设置
  `INKLAYER_RESTRICT_TO_WATCH_ROOTS=1`。

### 文本字体

服务端把字形轮廓写进 PDF 的 `/AP`，不嵌入字体文件。默认查找 Windows 微软雅黑、
macOS PingFang、Linux Noto CJK/DejaVu 等常见路径。生产环境建议显式指定一个
可再分发字体，例如：

```bash
INKLAYER_TEXT_FONT=/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc
INKLAYER_TEXT_FONT_INDEX=0
```

找不到字体时文本仍保留在 CRDT，但不会烘焙进 PDF，日志会给出警告。

## Docker Compose 变量

`docker-compose.yml` 读取宿主侧变量：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `INKLAYER_TOKEN` | 必填 | 透传给容器；未设置时 compose 直接报错。 |
| `INKLAYER_VAULT` | `./vault` | 挂载到容器 `/vault`。 |
| `INKLAYER_DATA_DIR` | `./data` | 挂载到容器 `/data`。 |
| `INKLAYER_PDFIUM_DIR` | 未启用 | 挂载到 `/opt/pdfium`，启用瓦片/裁剪。 |
| `INKLAYER_ALLOWED_ORIGINS` | 空 | 透传。 |
| `INKLAYER_RENDER_THREADS` | `2` | 透传。 |
| `RUST_LOG` | `info,inklayer_server=info` | 透传。 |

## 客户端编译期参数

Flutter 客户端支持两个 `--dart-define`，仅用于开发/联调：

| 参数 | 说明 |
| --- | --- |
| `INKLAYER_DEV_SERVER` | 当本地尚未保存服务端地址时作为默认值。 |
| `INKLAYER_DEV_TOKEN` | 当系统安全存储中还没有 token 时作为默认值。 |

已保存的配置优先，不会被编译期值覆盖。不要把真实 token 写进发布脚本或 CI 日志。

## 版本与发布通道

服务端从 `INKLAYER_RELEASES_DIR` 读取：

```text
releases/
├── latest-flutter.json      # Flutter 通道
├── VesselPDF_<v>_x64-setup.exe
└── vessel-pdf-<v>-arm64.apk
```

详见 [self-hosting.md](self-hosting.md#客户端更新通道)。
