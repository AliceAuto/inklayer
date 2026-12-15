# 引擎与集成模型

Vessel PDF 的核心是一个 **local-first 的 PDF 手写与批注引擎**，不是某一个客户端，
也不是 Obsidian 专属插件。仓库里的 Flutter 客户端和 Obsidian 插件都是这个引擎的
参考实现或集成示例。

## 当前架构总览

![当前架构：逻辑分层与物理连接](assets/architecture-current.png)

左图是逻辑职责分层（资源宿主 → 插件绑定层 → 服务端 → 编辑客户端）；右图是物理连接：
插件、Android、PC、CLI 都只连服务端，插件通过服务端 `control/open` 间接影响客户端。
插件与编辑客户端之间没有直连边。

## 架构图

### 分层视角

![资源宿主、服务端与接入端的分层架构](assets/architecture-layered.png)

层级关系是：

- **资源宿主地址空间在上**：vault/NAS 里的 PDF，以及 `INKLAYER_DATA_DIR/index.db`；
- **服务端居中**：索引、CRDT、渲染、烘焙、控制面，是唯一 PDF 写入者；
- **Android / PC 都是服务端下的对等接入端**，不是服务端旁边的另一个“端”；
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

**当前实现边界**：插件已完成 `path → by-path → doc_id` 绑定、PDF 刷新与唤起，
并在 Obsidian 内置 PDF 视图上叠加透明 Canvas 编辑笔迹（钢笔/荧光笔/橡皮/撤销）。
笔画抬笔后由 `POST /api/v1/docs/{id}/strokes` 写入服务端 CRDT，服务端广播更新并烘焙；
`GET /api/v1/docs/{id}/strokes?points=1` 返回完整点序列，供离线包与客户端渲染。
覆盖层与 PDF++ 共存：不修改 PDF++ 工具栏/DOM，关闭编辑模式时 Canvas 完全穿透。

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
    OB["Obsidian 插件<br/>刷新 + 唤起"]
    CLI["脚本 / 深链"]
  end

  PDF -->|读页| RP
  RP -->|tiles / crops| API
  API <-->|manifest + 页面图像| FL
  FL <-->|CRDT / live / doc event| HUB
  HUB <-->|hydrate / snapshot| DB
  HUB -->|3s 防抖| BAKER
  BAKER -->|增量写回| PDF
  BAKER -->|ink_rev + 烘焙账本| DB
  SESS <-->|flush / end| BAKER
  API -->|by-path → doc_id| DB
  OB -->|control/open| CTRL
  CLI -->|control/open| CTRL
  CTRL -->|open doc@page| FL
  OB -.->|轮询 ink_rev / 重载| API
  OB -.->|读同一文件| PDF
  FL -->|导出 PNG / SVG| API
  LINK -->|vesselpdf:// 或 /open| FL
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
  P["vault 里的 PDF"] -->|读取、内容指纹或 /Info /InkLayerDocId| D["doc_id"]
  PATH["路径 / by-path"] --> D
  V["vault_docs<br/>vault_id + 相对路径"] --> D
  V --> VAULT["vaults<br/>owner_id + root"]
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
- 不提供浏览器账号/注册 UI；多用户由管理员用 `POST /api/v1/users` 发放 token，
  认证边界仍是自托管 bearer token。
- 不把 PDF 上传到第三方；资源可以在你自己的存储上。

## 集成表面

| 表面 | 用途 |
| --- | --- |
| `GET /api/v1/vaults` / `POST /api/v1/vaults` | 注册/列出当前用户的插件 vault；请求用 `X-InkLayer-Vault` 指定作用域 |
| `POST /api/v1/vaults/{id}/scan` | 只扫描该 vault 的 root，并把相对路径写入 `vault_docs` |
| `POST /api/v1/users`（admin） | 创建用户并发放 bearer token；每个用户有独立 vault/doc 空间 |
| `GET/POST /api/v1/docs/{id}/state` | 导出/合并 Yjs 全量状态，供离线副本与恢复 |
| `POST /api/v1/docs/{id}/strokes` | 追加一笔（canonical PDF 坐标），写入 yrs 并广播/排队烘焙 |
| `DELETE /api/v1/docs/{id}/strokes/{stroke_id}` | 墓碑删除一笔（橡皮），`/restore` 恢复（撤销） |
| `GET /api/v1/docs` / `manifest` | 文档发现、页几何、epoch/content hash；带 vault 头时只返回该 vault 的文档，并返回宿主相对路径 `vault_path` |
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
| `server/` | 引擎服务端 |
| `inkcore/` | 共享笔迹模型与 CRDT schema |
| `client_flutter/` | 原生 Flutter + Rust 参考客户端（Windows/Android） |
| `obsidian-plugin/` | Obsidian 集成示例：刷新本地 PDF + 控制面唤起 |

Obsidian 插件只是控制面的一个适配器；没有它也可以直接用 HTTP/WS 协议，或使用
`scripts/open-remote.mjs` 这样的裸协议示例。

## 一个最小集成流程

1. 服务端索引 PDF，返回 `doc_id` 与 manifest；
2. 前端按视口请求瓦片；
3. 前端把本地 CRDT update 通过 WS 发送，服务端合并；
4. 服务端防抖后把注释增量写回 PDF；
5. 其他阅读器直接读取同一个 PDF 即可看到结果；
6. 需要时通过控制面让另一台设备打开同一文档的同一页。

## 用户 / vault / 文档的确定链路

服务端不能只认 `path → doc_id`：同一台服务器可能同时运行多个 Obsidian 插件实例，
`notes/a.pdf` 在哪个 vault 里必须是确定的。完整链路是：

```text
服务端用户 users.user_id
  └─ vault vaults.vault_id（插件实例，含 root / name）
      └─ vault_docs.path（vault 相对路径）
          └─ doc_id（docs）
              └─ pages / crdt_snapshots / baked_strokes
```

1. **服务端用户态**
   - `users` 表保存 `user_id`、`token_hash`、`role`；每个用户可拥有多个 vault。
   - 启动时用 `INKLAYER_OWNER_ID` / `INKLAYER_OWNER_NAME` / `INKLAYER_TOKEN` 写入或
     更新 bootstrap admin；轮换 `INKLAYER_TOKEN` 会让旧 admin token 失效。
   - 管理员通过 `POST /api/v1/users` 创建其他用户；之后每个 token 只解析到自己的
     principal，`vaults.owner_id` / `docs.owner_id` 和所有文档读取都按该 principal
     校验，不能跨用户读取、写烘焙或接收控制请求。
2. **插件注册 vault**
   - 插件首次加载生成稳定的 `vaultId`（UUID）并写入插件 `data.json`；
   - 调 `POST /api/v1/vaults` 注册 `{vault_id, name, root}`；
   - 之后所有请求带 `X-InkLayer-Vault: <vaultId>`。
   - `root` 是 vault 绝对路径（移动端可为空）；服务端用它做 vault 内扫描和相对路径换算。
3. **服务端保存绑定**
   - `vault_docs(vault_id, path, doc_id, local_hash)` 是权威绑定表，`path` 是 vault
     相对路径（如 `papers/attention.pdf`），不是全局绝对路径。
   - `POST /api/v1/vaults/{id}/scan` 只遍历该 vault 的 root 并写入绑定；
     `GET /api/v1/docs` 带 vault 头时只返回该 vault 绑定的文档。
   - 托管上传的 `name` 使用插件里的 `file.path`，服务端据此绑定，不再用 basename。
   - `GET /api/v1/docs/by-path` 带 vault 头时先查 `vault_docs`，未命中才现场索引；
     若记录的规范路径与请求路径不一致，会重绑到 vault 的真实路径并强制一次烘焙，
     避免把宿主 PDF 写到旧的 watch-root 副本。
4. **doc_id 推导**
   - PDF 的 `/Info /InkLayerDocId` 存在时优先（同一用户烘焙后的副本保持身份）；
   - 如果嵌入 ID 属于另一个用户，说明是别人烘焙过的副本：服务端分配新的
     owner + vault 作用域 ID，下一次烘焙把新 ID 写回 Info，绝不共享他人历史；
   - 没有嵌入 ID 且请求带 vault 作用域时：
     `doc_id = BLAKE3(owner_id ‖ 0 ‖ vault_id ‖ 0 ‖ content_hash)`；
   - 非管理员没有 vault 作用域时也至少用 owner 作用域；
     管理员无 vault 的 by-path/watch-root 仍用内容 hash，兼容旧的全局绑定。
   - 这样两个 vault 或两个用户里内容相同的 PDF 不会解析成同一个可编辑文档。
5. **服务端索引**
   - `docs` 表以 `doc_id` 为主键，保存 owner、宿主路径、baseline/current hash、epoch、
     ink_rev、页框等；
   - 宿主路径 `docs.path` 是物理地址；`vault_docs.path` 是它在 vault 内的相对路径镜像，
     用于读取文件和文档库文件夹树。宿主文件改名/移动后，扫描会同步更新该相对路径；
   - 宿主文件被删除或暂时未挂载时，vault 扫描只把 `docs.status` 标记为
     `missing`，保留 `vault_docs` 绑定和 `crdt_snapshots`；文件恢复后按同一
     `doc_id` 重新读取并烘焙，不会因为一次删除丢失可编辑笔迹。永久删除资源
     必须是独立的显式操作，不能由文件系统事件隐式触发。
   - `doc_aliases` 记录同一文档出现过的路径；
   - `pages`、`baked_strokes`、`crdt_snapshots` 全部以 `doc_id` 关联。
6. **离线笔迹包**
   - `GET /api/v1/docs/{id}/state` 返回 base64 的 Yjs v1 全量状态 + state vector；
   - `POST /api/v1/docs/{id}/state` 接收本地 Yjs update 并 CRDT 合并，随后排队烘焙；
   - `GET /api/v1/docs/{id}/strokes?points=1` 额外返回每个笔画的
     `point_data: [[x, y, pressure, t_ms], ...]`，供不运行 Yjs 的客户端离线渲染；
   - 插件把这些内容写到 PDF 同目录的 `<name>.pdf.vessel.json`：
     CRDT state、state vector、点数据、`ink_rev`、vaultId。文件会随 vault 同步，
     离线仍可读；`restore-offline-state` 命令把包内的 CRDT 状态合并回服务端，
     因此换一台机器/另一个服务端也能恢复可编辑笔迹。
   - 插件已在 Obsidian PDF 视图上提供 overlay 编辑器（笔/高亮/橡皮/撤销），
     作为 Obsidian 原生 PDF 功能的增强，而不是复用
     Flutter 客户端 UI。

因此“绑定”实际是：

```text
服务端用户
  └─ 插件 vault（X-InkLayer-Vault）
      └─ vault 相对路径 ──vault_docs──> doc_id
          └─ docs / pages / crdt_snapshots / baked_strokes
              └─ 内存 CRDT、瓦片缓存、编辑会话
```

几个直接后果：

- 同一个 vault 内同一份未烘焙 PDF 出现在两个路径，内容 hash 相同，仍是同一个 `doc_id`；
- 不同 vault 的相同内容默认是不同文档（vault-scoped hash），不会互相烘焙覆盖；
- 已烘焙 PDF 被复制，副本带同一个 `InkLayerDocId`，仍会被视为同一文档；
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

### 压感处理

压感在写入 CRDT 之前只经过一条固定链路，Flutter 活动笔迹、原生湿墨层和 PDF 烘焙
必须得到同一个压力值：

1. **时间归一化自适应低通**（`PressureShaper`）：一欧元（one-euro）滤波器，
   截止频率随压力变化速度提高。稳定压力重滤波，快速按/抬几乎不延迟；时间常数
   以秒表示，60/120/240 Hz 采样率下响应一致。原来的固定 `0.6/0.4` 逐点 EMA
   在 60 Hz 设备上等效时间常数是 240 Hz 的两倍，已移除。
2. **端点保留对比**（`applyPressureContrast`）：`0.5 + (p - 0.5) * gain` 在
   默认 1.35× 时会把 `p < 0.13` 压成 0、`p > 0.87` 压成 1，恰好截掉了最轻和
   最重的两端；现在改为向 smoothstep 混合，gain 0.5–2.0 全程单调且 0/1 固定，
   不再产生死区。
3. **曲线**（`PressureCurve`）：soft 0.72 / linear 1.0 / firm 1.45 幂函数。

原生湿墨层只回传“滤波后的原始压感”，增益和曲线在 Dart 侧统一应用一次；原生层
为了即时绘制会用同一组常数自行计算显示宽度，避免抬笔提交时粗细跳变。活动笔迹的
压力分档在 Flutter/Android 为 16 档（Windows 原生按段连续），抬笔后的轮廓由
`strokeOutline` / `ink_geom.rs` 按精确压力值生成。

### 客户端湿墨快路径

活动笔迹不必等 Flutter 的下一帧，也不必先写 CRDT：

- **Android**：`NativeInkOverlayView` 覆盖在 FlutterView 上，消费画布内的触控笔事件，
  用平台 Canvas 直接绘制；掌压/手指事件透传给 Flutter。
- **Windows**：早期实现子类化 Flutter 视图 + 透明分层子窗口，但 layered 窗口
  无法可靠合成在 ANGLE swapchain 之上，活动笔迹会等到抬笔提交后才出现；
  当前 Windows 改用 Flutter 的 active-ink painter（按下即逐点重绘）。原 C++ 层
  保留在 `windows/runner/native_ink_overlay.cpp`，后续用 DirectComposition 重建。
- 抬笔后两端都把 canonical PDF 坐标、原始压感、时间戳回传 Dart，由同一个
  `commitNativeStroke` 写 CRDT；活动期间按 20 Hz 回传 live points 给远端。
- 原生层只接管钢笔、荧光笔、马克笔、形状笔；橡皮、套索、激光、文本和手势仍走
  Flutter，保证工具语义一致。
- 开关持久化在客户端设置里，重启后自动恢复；压感曲线/力度变化会触发重新配置。

### 图形智能识别

形状笔（`ViewerTool.shape`）在抬笔时调用
`client_flutter/lib/src/core/geometry/shape_recognizer.dart`，把自由笔迹替换成
规范图形；识别失败则保留原笔迹。识别只发生在本地内存，结果仍是普通笔迹，
因此 PDF 烘焙、CRDT 协议和其他客户端都不需要改动。

- **闭合判定**：首尾距离不超过路径长度的 12%，且不超过包围盒对角线的 22%；
  最小识别尺寸默认 10 pt，控制器按当前缩放降到 `10 / scale`（下限 1 pt），
  高倍放大时画的小图形也能识别。
- **闭合图形**：分别拟合旋转矩形（凸包 + PCA 种子方向，取四边支撑和拟合误差
  最优）、旋转椭圆（旋转坐标系包围盒 + 径向误差，角度搜索后细化）和 3–6 边
  多边形（RDP 简化、去重角/过冲尖刺、逐边最大偏移校验）。三者按归一化误差评分取最优，
  四边图形优先吸附成直角矩形，五/六边形只有在明显优于椭圆时才替换椭圆，
  避免抖动圆圈被拉成六边形。
- **开放图形**：先尝试箭头（检查箭杆直线度、箭头长度与前角），再尝试直线
  （最大/平均弦偏差）；与页面横轴或纵轴夹角在 3° 内的直线吸附到该轴。
- **取点与压感**：按弧长重采样（闭合 96 点、开放 80 点），所有阈值相对于
  包围盒对角线，因此与采样率、页面尺寸无关；压力取中位数，避免单点压感尖峰
  让整条线变粗；时间戳按路径长度重新映射并截断到 65 535 ms。
- **工具语义**：形状意图在按下时记录到 `ActiveInk.smartShape`，落笔后切换
  工具不会改变这一笔的结果；原生湿墨层回传的笔迹走同一条提交路径。
- **图形资产**：工具栏“图形资产”提供直线、箭头、矩形、椭圆、圆、三角形、
  菱形、五边形、六边形、星形。插入点取当前可视页面中心，尺寸按屏幕尺寸换算成
  canonical 大小并夹在页面内；生成的是普通 `Tool.pen` 笔迹，因此 CRDT、烘焙、
  撤销、橡皮和套索全部沿用现有链路。插入后自动切到套索并选中该笔迹。
- **直接变换**：选中后画布显示选框与手柄——拖框内平移，拖四角以对角为锚点等比
  缩放，拖上方手柄绕选框中心旋转；实时预览同时作用于笔迹和文本，提交仍走
  delete + insert，与工具栏的缩放/旋转按钮共用同一套撤销与同步路径。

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
5. 插件记录 `vault_id ↔ local_path ↔ doc_id ↔ last_ink_rev / last_hash`，避免把回传
   文件再次上传；
6. 服务端同时写入 `vault_docs(vault_id, 相对路径, doc_id)`；多个 vault 上传同名文件
   时各走各的绑定，不会互相覆盖。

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
- 单用户冲突策略：本地托管副本与服务端版本同时变化时按修改时间（`modified_ms` 对比服务端 `last_seen_at`）用较新者覆盖较旧者；旧版本上传返回 `superseded: true`，客户端随即下载服务端版本，不生成冲突副本、不要求人工合并。同一 `doc_id` 的多路径同步副本同样由文件 `mtime` 选主，较旧副本只记别名。

仍未实现：目录自动监听上传、回传循环抑制、托管副本配额/回收。
`/api/v1/docs/by-path` 只做宿主路径解析，不能替代上传接口。
