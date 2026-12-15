# 引擎与集成模型

Vessel PDF 的核心是一个 **local-first 的 PDF 手写与批注引擎**，不是某一个客户端，
也不是 Obsidian 专属插件。仓库里的 Flutter 客户端、Tauri/Web 客户端和 Obsidian 插件
都是这个引擎的参考实现或集成示例。

## 当前架构总览

![当前架构：逻辑分层与物理连接](assets/architecture-current.png)

左图是逻辑职责分层（资源宿主 → 插件绑定层 → 服务端 → 编辑客户端）；右图是物理连接：
插件、Android、PC、Web/CLI 都只连服务端，插件通过服务端 `control/open` 间接影响客户端。
插件与编辑客户端之间没有直连边。

## 架构图

### 分层视角

![资源宿主、服务端与接入端的分层架构](assets/architecture-layered.png)

层级关系是：

- **资源宿主地址空间在上**：vault/NAS 里的 PDF，以及 `INKLAYER_DATA_DIR/index.db`；
- **服务端居中**：索引、CRDT、渲染、烘焙、控制面，是唯一 PDF 写入者；
- **Android / PC / Web 都是服务端下的对等接入端**，不是服务端旁边的另一个“端”；
- **Obsidian 插件是 PC 侧的阅读/控制适配器**，不是第三层；它直接读取同一路径 PDF，同时向服务端发 `control/open`。

### 插件端的定位：绑定管理器 + 编辑历史客户端

![本地 PDF 与服务端编辑资源的绑定](assets/architecture-plugin-binding.png)

按逻辑职责分成四层，而不是把插件和客户端并列：

1. **资源宿主层**：本地 PDF，只保存页面和烘焙后的外观，不能保存可编辑笔迹历史；
2. **绑定 / 适配层**：Obsidian 插件，负责 `path → by-path → doc_id` 绑定、拉取编辑历史、
   把笔迹覆盖到 PDF 页面并编辑、把 CRDT 变更写回；
3. **服务端编辑资源层**：`doc_id` 为键的 `crdt_snapshots`（可编辑状态/历史）、PDF Baker、
   页面渲染、控制面与编辑会话；
4. **编辑客户端层**：Android | PC，同一类编辑客户端，可二选一或并存。

插件物理上运行在 Obsidian（PC）里，但逻辑上属于第 2 层，不是第 4 层的同类客户端。

同时，**Android 与 PC 是同一类编辑客户端**：可二选一，也可以并存。它们和插件同级，
都通过服务端拿页面图与 CRDT 状态；插件不是编辑客户端的替代品，而是 Obsidian 侧的绑定/
历史/编辑适配器。

**当前实现边界**：插件已完成 1 的查询、PDF 刷新和唤起；完整的笔迹历史拉取、
覆盖渲染与 Obsidian 内编辑尚未实现。现有 `GET /api/v1/docs/{doc_id}/strokes`
只返回笔画元数据（点数、bbox），不返回完整点序列，不能直接用于覆盖编辑。

### 协议视角

![Vessel PDF 各接入端与协议](assets/architecture-clients.png)

上图按三个平面画出每个接入端与协议；Mermaid 版本如下，便于在支持 Mermaid 的渲染器里缩放查看。

```mermaid
flowchart LR
  subgraph HOST["宿主 / 共享存储"]
    PDF[("PDF 文件<br/>vault 或 NAS")]
    DB[("index.db<br/>docs / pages<br/>crdt_snapshots<br/>baked_strokes / bake_txn")]
    REL[("releases/<br/>latest-flutter.json")]
  end

  subgraph SERVER["Vessel PDF 服务端（单写入者）"]
    API["HTTP API<br/>manifest / tiles / crop"]
    RP["RenderPool<br/>pdfium 瓦片 / 裁剪"]
    HUB["SyncHub<br/>Yjs Doc + WS 广播"]
    BAKER["PDF Baker<br/>增量写 Polygon / FreeText / AP"]
    SESS["Edit Session<br/>lease / heartbeat / flush"]
    CTRL["Control Hub<br/>在线设备 + 5 分钟队列"]
    LINK["Link Service<br/>vesselpdf:// + /open /edit"]
  end

  subgraph CLIENT["客户端 / 集成"]
    FL["Flutter<br/>Windows / Android"]
    WEB["Tauri / Web 对照客户端"]
    OB["Obsidian 插件<br/>刷新 + 唤起"]
    CLI["脚本 / 深链"]
  end

  PDF -->|读页| RP
  RP -->|tiles / crops| API
  API <-->|manifest + 页面图像| FL
  API <-->|manifest + 页面图像| WEB
  FL <-->|CRDT / live / doc event| HUB
  WEB <-->|CRDT / live / doc event| HUB
  HUB <-->|hydrate / snapshot| DB
  HUB -->|3s 防抖| BAKER
  BAKER -->|增量写回| PDF
  BAKER -->|ink_rev + 烘焙账本| DB
  SESS <-->|flush / end| BAKER
  API -->|by-path → doc_id| DB
  OB -->|control/open| CTRL
  CLI -->|control/open| CTRL
  CTRL -->|open doc@page| FL
  CTRL -->|open doc@page| WEB
  OB -.->|轮询 ink_rev / 重载| API
  OB -.->|读同一文件| PDF
  FL -->|导出 PNG / SVG| API
  LINK -->|vesselpdf:// 或 /open| FL
  LINK -->|vesselpdf:// 或 /open| WEB
  REL -->|版本清单| API
```

三条平面：

- **资源面**：PDF 留在宿主/共享存储，服务端就地读写，不复制进对象存储。
- **数据面**：页面图像走 HTTP，笔迹走 CRDT WebSocket，服务端是唯一 PDF 写入者。
- **控制面**：只传 `doc_id + page + intent`，负责唤起在线设备；不搬运 PDF。

```mermaid
sequenceDiagram
  autonumber
  participant C1 as 客户端 A
  participant S as SyncHub / API
  participant B as PDF Baker
  participant P as 磁盘 PDF
  participant C2 as 客户端 B
  participant O as Obsidian 插件

  C1->>S: WS CRDT update + live ink
  S->>S: 合并 Yjs Doc
  S-->>C2: 实时广播 live / update
  S->>B: 3s 防抖触发 bake
  B->>P: 增量追加 annot / AP / xref
  B->>S: 保存 crdt_snapshot，ink_rev++
  S-->>C1: DOC_EVENT bake_completed
  S-->>C2: DOC_EVENT bake_completed
  O->>S: 轮询 manifest / ink_rev
  O->>P: 重新读取同一个 PDF
```

```mermaid
flowchart LR
  P["本地 PDF"] -->|读取、内容指纹或 /Info /InkLayerDocId| D["doc_id"]
  PATH["路径 / by-path"] --> D
  D --> DOCS["docs"]
  D --> PAGES["pages"]
  D --> SNAP["crdt_snapshots"]
  D --> BAKED["baked_strokes"]
  P -.->|首次烘焙写入 /Info /InkLayerDocId| D
```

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
| 托管副本 | `POST /api/v1/docs/import` 上传 PDF；`GET /api/v1/docs/{id}/download` 下载烘焙后的 PDF |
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

## 本地 PDF 如何绑定到服务端资源

绑定键只有一个：`doc_id`。但它不是靠手工注册建立的，而是从 PDF 本身和服务端索引推导出来：

1. **首次索引/打开**
   - 如果 PDF 的 `/Info /InkLayerDocId` 里有 64 位十六进制 ID，直接使用；
   - 否则用文件内容的 BLAKE3 指纹（头 64 KiB + 尾 64 KiB + 文件长度）作为 `doc_id`。
2. **第一次烘焙**
   - 服务端把 `doc_id` 写入 `/Info /InkLayerDocId`；
   - 之后即使内容被增量追加、复制或移动，这个 ID 仍跟着 PDF 走。
3. **服务端建立索引**
   - `docs` 表以 `doc_id` 为主键，保存路径、baseline/current hash、epoch、ink_rev、页框等；
   - `doc_aliases` 记录同一文档出现过的路径；
   - `pages`、`baked_strokes`、`crdt_snapshots` 全部以 `doc_id` 关联。
4. **按路径解析**
   - `GET /api/v1/docs/by-path?path=...` 先查索引，未命中就现场 `inspect_file` 并 upsert；
   - 路径必须能被服务端进程读取；客户端本地有文件但服务端读不到，就无法绑定。

因此“绑定”实际是：

```text
本地 PDF 路径 ──索引/扫描──> doc_id ──> docs / pages / crdt_snapshots / baked_strokes
                                      └─> 内存 CRDT、瓦片缓存、编辑会话
```

几个直接后果：

- 同一份未烘焙 PDF 复制到两个路径，内容 hash 相同，会解析成同一个 `doc_id`；
- 已烘焙 PDF 被复制，副本也带同一个 `InkLayerDocId`，仍会被视为同一文档；
- 外部修改 PDF 会改变 `current_hash` 并递增 `epoch`（用于让瓦片缓存失效），但只要
  `InkLayerDocId` 还在，CRDT 绑定不会断；
- 没有嵌入 ID 的 PDF 被外部修改后，内容 hash 变化会产生新的 `doc_id`，原来的 CRDT
  状态不会自动跟过去。

PDF 是页面与注释的权威载体；可编辑的笔迹层状态主要在 `crdt_snapshots`。因此备份必须
同时覆盖 vault 里的 PDF 和 `INKLAYER_DATA_DIR` 下的数据库/快照，不能只备份 PDF。

## 持久化边界

服务端资源默认是持久化的，否则重启后无法继续编辑：

| 数据 | 位置 | 写入时机 |
| --- | --- | --- |
| PDF 文件 | 原路径（本机/NAS/共享盘） | 防抖烘焙、编辑会话结束、`flush` |
| `docs` / `pages` / `doc_aliases` | `INKLAYER_DATA_DIR/index.db` | 索引/打开/烘焙后更新 |
| `crdt_snapshots` | 同一个 SQLite 的 BLOB | **每次成功烘焙之后立即快照** |
| `baked_strokes` | SQLite | 烘焙时替换该文档的账本 |
| `bake_txn` | SQLite | 写 PDF 前记录事务，崩溃后恢复/校验 |
| 打开的 CRDT 文档、渲染缓存、编辑会话、待发控制请求 | 进程内存 | 不持久化 |

启动/打开文档时：

1. 从 `docs` 取路径与元数据；
2. 从 `crdt_snapshots` 读取 Yjs update 并 hydrate；
3. 读取磁盘 PDF，重建页几何与渲染缓存；
4. 之后的新笔迹继续走“实时广播 → 防抖烘焙 → 快照”的循环。

因此：

- **可编辑层状态在 `crdt_snapshots`，不是从 PDF 注释反解出来的。**
  只备份 PDF 能保留“看得到的墨迹”，但不保证恢复完整可编辑笔迹层；备份必须包含
  `INKLAYER_DATA_DIR`。
- 服务端崩溃时，最近几秒尚未烘焙的笔迹可能只在内存和客户端本地 CRDT 缓存中；
  客户端重连后会补发 diff。若客户端缓存也丢失，这一段可能丢失。
- Docker/容器部署必须把 `INKLAYER_DATA_DIR` 和 vault 路径挂成持久卷；否则容器重建
  后索引、CRDT 快照和编辑能力都会消失。
- 手工删除 `index.db` 不会让 PDF 里的墨迹消失，但会丢失文档索引、CRDT 层和烘焙账本。

## 跨设备唤起：不需要预先注册

控制面没有持久化的“设备绑定表”。客户端启动后主动建立一条长连接：

```http
GET /api/v1/control/ws?client=<设备名>&kind=pc|android|ios&token=<token>
```

服务端把在线连接放在内存表里，`client` 是设备名，`kind` 是设备类型。发起端只发：

```json
POST /api/v1/control/open
{"doc_id":"...","page":3,"target":"android","intent":"edit"}
```

匹配规则：

- `target=pc|android|ios`：按类型广播给所有在线同类设备；
- `target=<设备名>`：只发给名称完全匹配的那台；
- `target=all|any|*` 或留空：所有在线客户端。

没有匹配连接时，请求进入内存队列，默认保留 5 分钟；同一设备重连后会补发。
所以“注册”是 **连接即注册**，不需要提前在服务端建绑定关系；服务端重启会丢失在线表、
待发队列和请求状态，但文档与 CRDT 状态仍在磁盘上。

唤起消息只包含 `doc_id`、页码、意图，不包含 PDF 文件。目标设备收到后，仍通过同一个
服务端拉 manifest、瓦片和 CRDT 状态。因此所有设备必须能访问同一个服务端，而服务端
必须能读取 PDF 的路径（本机、NAS 或共享挂载）。

## 文件、实时同步与烘焙

“文件在本地”指 PDF 在**服务端可访问的目录**，不是每台客户端各存一份：

- 打开文档后，笔迹通过 CRDT WebSocket 实时广播给其他打开同一文档的客户端；
  看到的是内存中的墨迹层，不需要等 PDF 烘焙。
- 服务端在防抖、编辑会话结束或租约过期后，把注释增量写回磁盘 PDF；
  这时 PDF 文件的字节才发生变化。
- Obsidian 内置 PDF 视图读的是磁盘文件，因此只有烘焙后重新加载才能看到新笔迹；
  插件轮询 `ink_rev` 并触发重载，原因就在这里。
- Flutter 客户端不依赖“PDF 已烘焙”来显示笔迹：PDF 瓦片提供纸面，笔迹来自 CRDT，
  导出/其他阅读器才依赖烘焙结果。

## 资源面扩展

当前引擎要求服务端能访问 PDF。若要做“PDF 只在客户端、服务端完全不接触文件”的模式，
需要在资源面增加插件化 provider（例如客户端上传、WebDAV/S3、或客户端本地渲染 +
仅同步注释）。这属于后续架构扩展，不影响现有控制面协议。

### 托管副本模式：上传 → 烘焙 → 回传替换

另一种资源模型是“管理副本”，适合服务端和 vault 不在同一台机器、或 Obsidian 移动端：

1. 插件/同步器扫描目录，把本地 PDF 上传到服务端；
2. 服务端把上传文件存到 `INKLAYER_DATA_DIR` 下的托管副本，分配 `doc_id`，建立 CRDT；
3. 编辑期间，Android/PC 通过 CRDT 写服务端；服务端烘焙托管副本；
4. `ink_rev` 变化后，插件下载烘焙后的 PDF，写临时文件并原子替换本地原文件；
5. 插件记录 `local_path ↔ doc_id ↔ last_ink_rev / last_hash`，避免把回传文件再次上传。

这个模式与当前的“共享路径就地读写”不同：

| | 当前共享路径模式 | 托管副本模式 |
| --- | --- | --- |
| PDF 位置 | 原路径，服务端直接读写 | 服务端 data 目录保存副本 |
| 本地文件 | 服务端烘焙后原地变化 | 插件下载后替换 |
| 服务端是否需要读宿主路径 | 需要 | 不需要 |
| 上传/下载 API | 已实现 `import` / `download` | 同左 |
| 适合 | 同一台机器/NAS | 跨机、移动端、集中托管 |

当前代码已实现**最小托管副本接口**：

- `POST /api/v1/docs/import`：把 PDF 写入 `INKLAYER_DATA_DIR/managed/<doc_id>.pdf` 并索引；
- `GET /api/v1/docs/{id}/download`：flush 后返回当前烘焙 PDF；
- Obsidian 插件命令：上传当前 PDF、下载烘焙后的 PDF 并替换本地。

仍未实现：目录自动监听上传、原子替换冲突策略、回传循环抑制、托管副本配额/回收。
`/api/v1/docs/by-path` 只做宿主路径解析，不能替代上传接口。
