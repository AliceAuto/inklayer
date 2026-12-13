# 引擎与集成模型

Vessel PDF 的核心是一个 **local-first 的 PDF 手写与批注引擎**，不是某一个客户端，
也不是 Obsidian 专属插件。仓库里的 Flutter 客户端、Tauri/Web 客户端和 Obsidian 插件
都是这个引擎的参考实现或集成示例。

## 引擎负责什么

| 能力 | 说明 |
| --- | --- |
| 资源索引 | PDF 内容寻址 `doc_id`，文件可位于服务端本机、NAS 或共享目录 |
| 单写入者烘焙 | 增量追加 `/Polygon`、`/FreeText`、`/AP`，不重写原文件 |
| CRDT 同步 | yjs/yrs schema、state-vector diff、离线合并、tombstone |
| 页面渲染 | 512px WebP 瓦片与透明 PNG/WebP 裁剪，按视口按需提供 |
| 控制面 | 按文档/页码唤起在线设备，离线队列 |
| 深链接 | `vesselpdf://open?doc=...&page=...`（兼容旧 `inklayer://`） |
| 更新通道 | 自托管版本清单与下载 |

协议契约在 [../ARCHITECTURE.md](../ARCHITECTURE.md) 与
[../contracts/protocol.json](../contracts/protocol.json)。

## 引擎不负责什么

- 不规定客户端 UI；任何能发 HTTP/WS 的前端都可以接入。
- 不要求使用 Obsidian；Obsidian 插件只是“本地 PDF 阅读器 + 控制面”的示例适配器。
- 不把 PDF 上传到第三方；资源可以在你自己的存储上。
- 不提供多租户账号体系；认证边界是自托管 token。

## 集成表面

| 表面 | 用途 |
| --- | --- |
| `GET /api/v1/docs` / `manifest` | 文档发现、页几何、epoch/content hash |
| `GET /pages/{page}/tile` / `crop` | 页面瓦片与带注释裁剪 |
| `WS /api/v1/docs/{id}/ws` | `inklayer.v1` CRDT 同步、实时笔迹、文档事件 |
| `POST /api/v1/control/open` | 指定 `doc_id`、页码、目标设备唤起客户端 |
| 编辑会话 | HTTP begin/heartbeat/end(flush)、租约与快照复用；完整 Wire/控制状态仍在设计，见 [edit-session-protocol.md](edit-session-protocol.md) |
| `vesselpdf://` | 系统级深链（`inklayer://` 兼容） |
| PDF 注释 | `/NM inklayer_v1_<uuidv7>`、`/AP` 外观流，任何阅读器可读 |

## 参考实现

| 目录 | 角色 |
| --- | --- |
| `client_flutter/` | 原生 Flutter + Rust 参考客户端（Windows/Android） |
| `client/` | Tauri/Web 回退与协议对照实现 |
| `obsidian-plugin/` | Obsidian 集成示例：刷新本地 PDF + 控制面唤起 |

Obsidian 插件只是控制面的一个适配器；没有它也可以直接用 HTTP/WS 协议，或使用
`scripts/open-remote.mjs` 这样的裸协议示例。
| `server/` | 引擎服务端 |
| `inkcore/` | 共享笔迹模型与 CRDT schema |

## 一个最小集成流程

1. 服务端索引 PDF，返回 `doc_id` 与 manifest；
2. 前端按视口请求瓦片；
3. 前端把本地 CRDT update 通过 WS 发送，服务端合并；
4. 服务端防抖后把注释增量写回 PDF；
5. 其他阅读器直接读取同一个 PDF 即可看到结果；
6. 需要时通过控制面让另一台设备打开同一文档的同一页。

## 资源面扩展

当前引擎要求服务端能访问 PDF。若要做“PDF 只在客户端、服务端完全不接触文件”的模式，
需要在资源面增加插件化 provider（例如客户端上传、WebDAV/S3、或客户端本地渲染 +
仅同步注释）。这属于后续架构扩展，不影响现有控制面协议。
