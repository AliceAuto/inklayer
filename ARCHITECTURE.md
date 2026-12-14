# Vessel PDF — 架构契约（Phase 1）

> **产品名**：Vessel PDF / `vesselpdf://`（兼容 `inklayer://`）
> **仓库名**：Vessel PDF
> **文档状态**：Frozen for Phase 2/3/4 implementation
> **协议版本**：`inklayer.v1`（Wire `IK` v1，CRDT schema v1，Appearance `inklayer_v1_*`）

本文档是服务端（Rust）、客户端（TypeScript）、Tauri 壳层的**唯一契约源**。任何实现与本文冲突，以本文为准；
任何对本文的修改必须先改 `contracts/protocol.json`（机器可读镜像），再同步两侧代码，否则 CI 的 `contracts:check` 失败。

---

## 0. 文档控制

| 项 | 值 |
| --- | --- |
| 目标读者 | 服务端/客户端/Tauri 实现者、PDF 兼容性测试者、运维 |
| 上游约束 | 六大工程铁律（§1.3）不可协商 |
| 下游产物 | Phase 2 `server/`、Phase 3 `client/`、Phase 4 Tauri 闭环 |
| 兼容基线 | ISO 32000-1:2008 (PDF 1.7)、ISO 32000-2:2020 (PDF 2.0)、PDF.js (Obsidian 内置)、Acrobat、Preview、SumatraPDF |
| 机器可读契约 | `contracts/protocol.json` |
| 决策记录 | `docs/adr/0001..0005` |

---

## 1. 目标、非目标与不可协商约束

### 1.1 目标

1. **本地文件即真相**：PDF 永远留在用户磁盘（Obsidian vault 附件目录、任意本地目录、SMB 挂载点）。没有私有云、没有账号、没有"上传导入"。
2. **手写即 PDF**：书写 3–10 秒内，磁盘上的原生 `.pdf` 就带有可被任何外部阅读器渲染的矢量笔迹，无需插件。
3. **多端实时**：平板/桌面/浏览器通过自部署服务端以 CRDT 合并，断网可写，重连收敛。
4. **可逆编辑**：单笔擦除、套索移动/删除、撤销重做，全部在 CRDT 层完成，并精确反映到 PDF 注释对象。
5. **双链闭环**：套索圈选 → 生成 Obsidian 可粘贴的 Markdown 图床双链 → 点击反向唤醒客户端并定位到笔迹区域。

### 1.2 非目标（明确排除）

| 非目标 | 原因 |
| --- | --- |
| 在线多人语音/评论线程 | 超出 PDF 手写闭环 |
| PDF 表单填写 / 数字签名 | 与增量写入签名失效冲突（见 F08） |
| OCR / 全文手写识别 | 独立产品线 |
| 服务端渲染整页大图替代瓦片 | 违背 Zero-Bloat（§11.3） |
| 客户端直写 PDF | 违背 Single-Writer（铁律 3） |
| 加密 PDF 的写入 | 需要完整加密上下文，v1 明确拒绝（见 F06） |

### 1.3 六大铁律的可执行化

| # | 铁律 | 执行点（模块） | 验收测试 |
| --- | --- | --- | --- |
| 1 | Canonical PDF User Space | `client/engine/coord/CoordTransformer.ts`、`server/src/pdf/geometry.rs` | 属性测试：四种 `/Rotate` × 任意 CropBox，`screen→pdf→screen` 往返误差 < 0.01 pt |
| 2 | `/AP` 强制外观流 | `server/src/pdf/appearance.rs` | 黄金 PDF 语料：pdfium 重渲染后笔迹像素覆盖率 > 99%；`/NM` 可枚举 |
| 3 | Single-Writer + WatcherGuard | `server/src/pdf_baker.rs`、`server/src/watcher_guard.rs` | 自写事件 0 次触发重烘焙；外部覆盖后 3 个防抖周期内恢复全部笔迹 |
| 4 | Content-Addressed Identity | `server/src/store/doc_index.rs` | 移动/重命名/复制后 `doc_id` 不变；重启后从文件内嵌标记恢复 |
| 5 | Zero-Bloat + 动态裁剪 | `server/src/render_pool.rs`、`/crop` API | 客户端只拉视口瓦片；`crop` 返回透明 PNG 且包含未烘焙笔迹 |
| 6 | 双向深链接 | `client/deeplink/*`、`client/src-tauri/*` | 冷启动/热唤醒均落在正确页与 `rect`，动画 1.8 s 后淡出 |

---

## 2. 系统拓扑

```
┌───────────────────────────── 客户端（平板 / 桌面 / Web） ─────────────────────────────┐
│  React UI                                                                              │
│   ├─ TriLayerCanvas (base / ink / ui)  ← 确定性轮廓                      │
│   ├─ CoordTransformer (screen ⇄ PDF user space, /Rotate 归一化)                       │
│   ├─ SpatialTools (四叉树命中测试 / 套索 / 对象橡皮)                                    │
│   ├─ SyncManager ── yjs Doc ── y-indexeddb（离线持久化）                               │
│   └─ DeepLinkRouter ── ViewportFocusAnimator                                          │
└───────────────┬───────────────────────────────────────────────┬───────────────────────┘
                │ WebSocket  binary frames (IK v1)              │ HTTPS (tiles / crop / manifest)
                │ CRDT updates + live ink + awareness           │
┌───────────────▼───────────────────────────────────────────────▼───────────────────────┐
│                        ink layer server (Rust, 单进程, 单写入者)                        │
│                                                                                        │
│  Axum Router ── /api/v1/docs/...        ── REST: manifest / tile / crop / strokes       │
│       │        └─ /ws (upgrade)                                                     │
│       ▼                                                                                │
│  SyncHub: DashMap<DocId, DocSlot>                                                      │
│       ├─ yrs::Doc (作者/合并器, 内存真相)      ├─ Awareness 表                          │
│       ├─ Broadcast<ServerEvent>               ├─ Epoch / InkRev 计数器                  │
│       └─ DebounceDriver (3s soft / 10s hard)  └─ Outbox 背压                            │
│       ▼                                                                                │
│  Baker (per-doc tokio::Mutex + OS advisory lock)                                       │
│       ├─ Reconcile: CRDT 期望态 ⇄ 磁盘 /NM 集合 ⇄ SQLite 缓存                            │
│       ├─ IncrementalWriter: 追加 annot / AP Form / xref stream / trailer(/Prev)         │
│       └─ Compactor: 空闲期全量重写（保留 doc_id 标记）                                    │
│       ▼                                                                                │
│  PDF 文件（用户磁盘）  ⇄  WatcherGuard (notify + 30s 轮询兜底)                            │
│       └─ 外部变更识别 / 自动重烘焙 / 几何漂移检测                                          │
│                                                                                        │
│  RenderPool: N 个 pdfium worker（每 worker 独占 Pdfium 实例, moka LRU）                  │
│  DocIndex: SQLite (sqlx) — docs / pages / baked_strokes / crdt_snapshots / bake_txn     │
└────────────────────────────────────────────────────────────────────────────────────────┘
```

### 2.1 进程内职责边界

| 组件 | 职责 | 严禁 |
| --- | --- | --- |
| `SyncHub` | yrs 文档生命周期、帧解码、广播、epoch/rev 单调 | 直接碰文件系统 |
| `Baker` | 从 CRDT 取快照，重算 annot 差集，增量写盘 | 修改 yrs 文档内容 |
| `WatcherGuard` | 识别自写 / 外部写，触发重烘焙或隔离 | 直接写盘 |
| `RenderPool` | 只读渲染（瓦片 / 裁剪图） | 持有文档写锁 |
| `DocIndex` | 元数据、烘焙账本、快照持久化 | 存笔迹点（点只在 CRDT/PDF 中） |

**单向数据流**：客户端 → WS → yrs → Baker → PDF → WatcherGuard →（抑制自写）→ 仅外部变更回流。环路被签名守卫切断。

---

## 3. 统一基准坐标系（铁律 1）

### 3.1 三个坐标系

| 记号 | 名称 | 原点 | 轴 | 单位 | 允许出现的位置 |
| --- | --- | --- | --- | --- | --- |
| `C` | Canonical User Space | 当前页 `CropBox`（缺省回退 `MediaBox`）左下角 | x→右, y→上, **未旋转** | PDF pt (1/72 in) | **网络、CRDT、PDF 注释、SQLite** |
| `D` | Display Space | 页面显示框左下角 | x→右, y→上, 已应用 `/Rotate` | pt | 渲染池、裁剪计算（瞬时） |
| `S` | Screen Space | canvas/iframe 左上角 | x→右, y→下, 含缩放/平移 | CSS px | 仅客户端渲染层（**永不持久化**） |

页框：`/CropBox`（若缺省或退化则 `/MediaBox`），`[x0 y0 x1 y1]`，`W = x1-x0`，`H = y1-y0`，`r = ((/Rotate % 360)+360)%360 ∈ {0,90,180,270}`。

### 3.2 `C ⇄ D` 精确变换

`(u,v) ∈ C` 为相对 CropBox 左下角的页内点（绝对 PDF 坐标 = `(x0+u, y0+v)`）。
显示框尺寸：`r ∈ {0,180} → (W, H)`；`r ∈ {90,270} → (H, W)`。

**C → D（渲染方向）**

| r | 公式 |
| --- | --- |
| 0 | `Dx = u`, `Dy = v` |
| 90 | `Dx = v`, `Dy = W - u` |
| 180 | `Dx = W - u`, `Dy = H - v` |
| 270 | `Dx = H - v`, `Dy = u` |

**D → C（指针输入方向，铁律 1 的唯一入口）**

| r | 公式 |
| --- | --- |
| 0 | `u = Dx`, `v = Dy` |
| 90 | `u = W - Dy`, `v = Dx` |
| 180 | `u = W - Dx`, `v = H - Dy` |
| 270 | `u = Dy`, `v = H - Dx` |

自检（防止实现时把方向搞反）：`r=90` 时，页面左下角 `(0,0)` 必须映射到显示框**左上角** `(0,W)`；页面左上角 `(0,H)` 必须映射到显示框**右上角** `(H,W)`。顺时针旋转 90° 的直觉与此一致。

**PDF `cm` 矩阵（6 元组 `[a b c d e f]`，用于 pdfium `FPDF_RenderPageBitmapWithMatrix` 与一致性测试）**

| r | matrix |
| --- | --- |
| 0 | `[1, 0, 0, 1, 0, 0]` |
| 90 | `[0, -1, 1, 0, 0, W]` |
| 180 | `[-1, 0, 0, -1, W, H]` |
| 270 | `[0, 1, -1, 0, H, 0]` |

**Screen 层**（仅客户端）：`Sx = Dx * s + panX`，`Sy = (Dh - Dy) * s + panY`，`s` 为 CSS 缩放。反向 `Dy = Dh - (Sy - panY)/s`。

### 3.3 量化与存储

| 量 | 编码 | 精度 |
| --- | --- | --- |
| 坐标 | `f32`（LE） | 1/1000 pt（写入前 `round(x*1000)/1000`） |
| 压感 | `u16` | `0..=65535` 线性映射设备压感 |
| 时间 | `u16` ms（相对笔画起点） | 1 ms，单笔画上限 65 s |
| 笔宽 | `f32` pt（满压直径） | 1/1000 pt |
| 颜色 | `u32` RGBA | 8 bit/通道 |
| bbox | `[f32;4]` = `[minU,minV,maxU,maxV]`，C 空间 | 含笔宽外扩 1 pt |

**禁止**：任何 `%`、`devicePixelRatio`、`clientX/clientY`、canvas 像素进入 CRDT / WS / PDF。`CoordTransformer.toPdf()` 是唯一出口；`fromPdf()` 是唯一入口（客户端侧评审规则，ESLint 自定义规则 `no-raw-coords` 在 Phase 3 落地）。

### 3.4 `/Rotate` 与页框漂移

烘焙始终在 `C` 空间写注释，因此 `/Rotate` 只影响显示，不影响存储。若外部软件修改了页框或旋转（`page_box_sig` 变化，见 §9.3）：

- `/Rotate` 变化：**不修改笔迹坐标**。注释与页面内容同处默认用户空间，阅读器旋转页面时二者一起旋转，相对位置天然保持；只需更新 `page_box_sig`、`epoch++`、失效瓦片/裁剪缓存，无需重烘焙。
- `CropBox` 原点平移 `Δ = (x0'-x0, y0'-y0)`：为保持笔迹与页面内容的绝对位置一致，`u' = u - Δx`，`v' = v - Δy`，随后重烘焙。
- `MediaBox`/页尺寸缩放：无法无损映射，文档进入 `Quarantined` 并要求人工确认（F12）。

---

## 4. 文档身份与谱系（铁律 4）

### 4.1 身份锚定（对铁律 4 的必要精化）

字面规则 `doc_id = BLAKE3(head64K ‖ tail64K ‖ size)` 在**每次增量写入后都会变化**（tail 与 size 都变了）。若直接照抄，双链会在第一次烘焙后断链。因此实现采用**锚定 + 内嵌**两段式：

1. **首次索引**（文件未被 Vessel PDF 写过）：`baseline_hash = BLAKE3(head64K ‖ tail64K ‖ size)`，`head64K = 文件前 min(65536,size) 字节`，`tail64K = 后 min(65536,size)` 字节（`size < 128 KiB` 时两段重叠，按顺序拼接，不去重）。该值即 `doc_id`，写入 SQLite，并立即（或首次烘焙时）以 `/Info /InkLayerDocId` 的形式**内嵌进 PDF**。
2. **之后**：读取文件时优先解析 `/Info /InkLayerDocId`（hex 64）；命中则 `doc_id` 直接恢复，无需重算哈希。
3. **身份解析顺序**（`doc_index.rs::resolve_identity`）：
   1. 解析 `/Info /InkLayerDocId`；
   2. 内存/DB 中 `(canonical_path)` 或 `(dev, inode/file_index)` 映射；
   3. 对 `doc_baselines` 表做 content-hash 匹配（覆盖"移动到新目录 + 无内嵌标记"的未烘焙文件）；
   4. 视为新文档。

`baseline_hash` 与 `current_hash` 分开存：`current_hash` 用于 WatcherGuard 与外部变更检测，**永不作为身份**。

### 4.2 谱系表

```sql
CREATE TABLE docs (
  doc_id        TEXT PRIMARY KEY,      -- 64 hex
  baseline_hash TEXT NOT NULL,
  current_hash  TEXT NOT NULL,
  path          TEXT NOT NULL,         -- 当前 canonical path
  dev           INTEGER,
  inode         INTEGER,               -- Windows: file_index
  byte_size     INTEGER NOT NULL,
  page_count    INTEGER NOT NULL,
  page_box_sig  TEXT NOT NULL,         -- blake3(所有页 [x0 y0 x1 y1 r] 序列化)
  epoch         INTEGER NOT NULL DEFAULT 0,
  ink_rev       INTEGER NOT NULL DEFAULT 0,
  next_obj_no   INTEGER NOT NULL DEFAULT 0,
  status        TEXT NOT NULL,         -- live|dirty|baking|compacting|quarantined|missing
  quarantined_reason TEXT,
  last_seen_at  INTEGER NOT NULL,
  created_at    INTEGER NOT NULL
);

CREATE TABLE doc_aliases (            -- 历史路径，便于诊断；不参与身份
  doc_id TEXT NOT NULL,
  path   TEXT NOT NULL,
  seen_at INTEGER NOT NULL,
  PRIMARY KEY (doc_id, path)
);
```

### 4.3 嵌入式标记

- `/Info` 字典新增：`/InkLayerDocId ( <64 hex> )`，`/InkLayerRev <int>`，`/InkLayerSchema <int 1>`。
- 每次烘焙以增量方式重写 `/Info` 对象（同对象号、新偏移），保留所有原有键（Title/Author/Producer 等）。
- 若原 `/Info` 不存在：创建新对象并写入 trailer 的 `/Info`。
- 若 `/Info` 位于对象流（ObjStm）中：以顶层对象覆写同对象号（合法，见 §8.4）。
- 标记缺失的已烘焙文件（例如被第三方工具剥掉 Info）：走 `doc_baselines` 内容哈希 + 用户确认，不做静默合并。

### 4.4 复制与副本策略

同一 `doc_id` 出现在两条路径（Obsidian 同步目录 + 备份）：

- 先索引者为主副本（`primary`），可写。
- 后索引者为副本（`replica`），只读，`/api/v1/docs/{id}` 返回 `replicas: [...]`，并在 UI 提示。
- 配置 `replica_policy = ignore | adopt_primary`，默认 `ignore`。禁止两个路径同时烘焙同一 `doc_id`。

---

## 5. CRDT 数据模型（yrs / Yjs schema v1）

### 5.1 文档结构

```
Y.Doc
├─ "meta"    : Y.Map
│    schema: 1
│    doc_id: <64 hex>
│    created_at: <unix ms>
├─ "pages"   : Y.Map<"p:<1-based index>", Y.Map>
│    index, width, height, cropbox: [x0,y0,x1,y1], rotation, box_sig
├─ "strokes" : Y.Map<stroke_id(string uuidv7), plain map>
│    page: number (1-based)
│    tool: 0 pen | 1 highlighter | 2 marker
│    color: number (u32 RGBA)
│    width: number (pt, 满压直径)
│    points: Uint8Array (12 bytes/point: f32 x, f32 y, u16 pressure, u16 t_ms — 全 LE)
│    bbox: number[4] [minU,minV,maxU,maxV]  (由 points 派生，写入时同步)
│    created: number (unix ms, 客户端时钟，仅用于排序展示)
│    author: string (client uuid)
├─ "texts"   : Y.Map<text_id(string uuidv7), plain map>
│    page, x, y (canonical 左上角), width (pt)
│    font: number (pt), color: number (u32 RGBA), text: string (UTF-8)
│    created: number, author: string
├─ "tombstones" : Y.Map<stroke_id | text_id, true>
│    （擦除 = set true；撤销 = delete；与内容分离，避免重传点数据）
└─ "presence" : Y.Map (transient，仅 awareness 使用，不烘焙)
```

### 5.2 语义规则

1. **笔画是不可变值**：一个 `stroke_id` 的 `points` 一经写入不再修改。任何几何变换（套索移动/缩放/旋转）都是 **copy-on-write**：生成新 `stroke_id` + 新点集，旧笔画置 `deleted=true`，在一次事务内完成（原子）。
2. **单笔擦除 = 独立墓碑**：`tombstones.set(id, true)`，笔画值本身不变。Baker 的 reconcile 把"非 live 集合"与磁盘 annot 集合求差，删除对应 `/NM` 的注释（§8.3）。撤销 = `tombstones.delete(id)`，无需重新上传点数据。
3. **无冲突**：UUIDv7 由客户端生成，跨端碰撞概率可忽略；删除与写入并发时，删除语义为 LWW 墓碑（独立的 `tombstones` Y.Map，Yjs 保证收敛）。
4. **z 序**：烘焙顺序 = 按 `(created, author, stroke_id)` 字典序。不保证跨端视觉顺序与书写顺序完全一致（客户端时钟可能偏斜）；这是已接受的取舍，记录在 ADR-0005。
5. **GC**：已墓碑、已完成至少一次成功烘焙、且 `created` 超过 7 天的条目，由维护任务同时删除 `strokes` 值与 `tombstones` 键，减少文档体积。
6. **压缩**：`points` 为 `Uint8Array`（Yjs ContentBinary），不做二次压缩；WS 层对 >1 KiB 帧做 zstd（`flags.bit0`）。
7. **Awareness 不入文档**：光标、视口、工具状态走 `yrs::sync::Awareness`，30 s TTL，进程重启即失。

### 5.3 客户端本地持久化

- 主库：`y-indexeddb`，key = `inklayer:${doc_id}`。
- 启动：先 `indexeddb` 水合（离线可用），再连 WS 做 state-vector 差分。
- 服务端重启丢内存：客户端持有全量本地状态，重连时 `HELLO(state_vector)` → `SYNC_STEP2(update)` 回填，**RPO = 0**（见 §12.1）。

---

## 6. Wire Protocol v1（二进制帧）

### 6.1 传输

| 项 | 值 |
| --- | --- |
| 端点 | `GET /api/v1/docs/{doc_id}/ws?token=...&client=...`（HTTP/1.1 Upgrade） |
| 子协议 | `Sec-WebSocket-Protocol: inklayer.v1` |
| 字节序 | **全部大端（network order）**，浮点 IEEE-754 |
| 帧上限 | 16 B header + 8 MiB payload |
| 心跳 | 服务端每 20 s `PING`，客户端 10 s 内未回 `PONG` 则断开；客户端亦可主动 `PING` |
| 压缩 | zstd（`flags.bit0=1`），仅当 payload > 1024 B 且双方 `caps.zstd` |
| 重连 | 指数退避 250 ms → 8 s，抖动 ±20%，无限重试；每次重连必须重发 `HELLO` |

**为什么不用 Protobuf**：热路径是 yrs v1 update（已是紧凑二进制）与自研帧，Protobuf 的 schema/长度前缀/解码分配都不带来收益，反而增加一层 codegen 漂移面。帧格式由 `server/tests/wire_golden.rs` 的字节级黄金用例锁定。

### 6.2 帧头（16 字节，固定）

| Offset | Size | Field | 说明 |
| --- | --- | --- | --- |
| 0 | 1 | `magic0` | `0x49` (`'I'`) |
| 1 | 1 | `magic1` | `0x4B` (`'K'`) |
| 2 | 1 | `version` | `0x01` |
| 3 | 1 | `frame_type` | §6.3 |
| 4 | 2 | `flags` | bit0 zstd；bit1 需要 ACK；bit2 要求全量重同步；bit3 epoch 敏感；bit4..15 保留 0 |
| 6 | 2 | `reserved` | 必须 0，非 0 即协议错误 `E_DECODE` |
| 8 | 4 | `payload_len` | `0..=8_388_608` |
| 12 | 4 | `seq` | 发送方每方向单调递增，从 0 开始，u32 回绕；`HELLO` 必须 seq=0 |

解码顺序：先校验 magic/version/flags 保留位/payload_len ≤ 上限，再解 payload。任何失败 → `ERROR(code=E_DECODE)` 后断开。

### 6.3 帧类型

| 值 | 名称 | 方向 | 持久 | 说明 |
| --- | --- | --- | --- | --- |
| `0x01` | `HELLO` | C→S | 否 | 握手 + state vector |
| `0x02` | `WELCOME` | S→C | 否 | 握手应答 + epoch/rev |
| `0x03` | `SYNC_STEP1` | 双向 | 否 | state vector（请求差分） |
| `0x04` | `SYNC_STEP2` | 双向 | 否 | 差分 update |
| `0x05` | `UPDATE` | 双向 | **是** | yrs v1 增量 |
| `0x06` | `AWARENESS` | 双向 | 否 | yrs awareness update |
| `0x07` | `INK_LIVE` | 双向 | 否 | 书写中笔画预览（30 Hz 节流，不落盘） |
| `0x08` | `ACK` | S→C | 否 | 累计确认 + epoch |
| `0x09` | `DOC_EVENT` | S→C | 否 | 外部变更 / 烘焙完成 / 几何漂移 / 隔离 |
| `0x0A` | `PING` | 双向 | 否 | 心跳（8 B 时间戳） |
| `0x0B` | `PONG` | 双向 | 否 | 心跳回显 |
| `0x0C` | `ERROR` | S→C | 否 | 错误 + 可读消息 |
| `0x0D` | `FLUSH_HINT` | C→S | 否 | 请求尽快烘焙（套索导出图前） |
| `0x0E`–`0x7F` | 保留 | — | — | 未知类型必须被忽略（向前兼容） |
| `0x80`–`0xFF` | 实验 | — | — | 默认关闭，需 `caps.experimental` |

### 6.4 Payload 布局

以下所有整数大端；`len` 均为 `u16` UTF-8 字节长度（不含终止符），字符串 UTF-8 无 BOM。

**HELLO (0x01)**

| Offset | Type | Field | 约束 |
| --- | --- | --- | --- |
| 0 | u16 | `proto` | 必须 1 |
| 2 | u16 | `client_build` | `major<<8 \| minor`，仅诊断 |
| 4 | 16 B | `client_uuid` | UUIDv4 raw |
| 20 | 32 B | `doc_id` | BLAKE3 raw |
| 52 | u32 | `last_ack_server_seq` | 0 表示无 |
| 56 | u32 | `sv_len` | ≤ 1 MiB |
| 60 | `sv_len` B | `state_vector` | yrs StateVector 编码 |
| .. | u8 | `device_kind` | 0 web / 1 windows / 2 macos / 3 linux / 4 ios / 5 android |
| .. | u8 | `caps` | bit0 zstd，bit1 live-ink，bit2 crop-link，bit3 experimental |
| .. | u16 + B | `name` | 设备名 |

**WELCOME (0x02)**

| Offset | Type | Field |
| --- | --- | --- |
| 0 | u32 | `epoch` |
| 4 | u32 | `server_seq` |
| 8 | u64 | `server_time_ms`（Unix ms） |
| 16 | u16 | `page_count` |
| 18 | u8 | `sync_mode`：0 需全量，1 服务端较新，2 客户端较新，3 已同步 |
| 19 | u8 | `caps`（服务端能力） |
| 20 | u32 | `ink_rev` |
| 24 | u64 | `pdf_size` |
| 32 | u32 | `sv_len` |
| 36 | `sv_len` B | `state_vector`（服务端） |
| .. | u16 + B | `server_version` |

`WELCOME` 之后服务端**立即**发送 `SYNC_STEP2`（若 `sync_mode ≠ 3`），客户端应用后再进入 `Live`。

**SYNC_STEP1 (0x03)**：`sv_len(u32) + state_vector`
**SYNC_STEP2 (0x04)**：`update_len(u32) + yrs_v1_update`
**UPDATE (0x05)**：`update_len(u32) + yrs_v1_update`（≤ 8 MiB；单帧笔画数 ≤ 1024，单笔点数 ≤ 16384）
**AWARENESS (0x06)**：`update_len(u32) + yrs_awareness_update`
**FLUSH_HINT (0x0D)**：`page(u16) + reason(u8)`（0 导出图 / 1 深链接 / 2 手动）

**INK_LIVE (0x07)**（临时，绝不落盘）

| Offset | Type | Field |
| --- | --- | --- |
| 0 | 16 B | `stroke_id`（uuidv7 raw，客户端临时生成） |
| 16 | u16 | `page`（1-based） |
| 18 | u16 | `point_count`（≤ 4096） |
| 20 | u8 | `tool`（0 pen / 1 highlighter / 2 marker） |
| 21 | u8 | `flags`（bit0 笔画结束，bit1 取消） |
| 22 | u16 | `width_milli_pt`（满压直径 ×1000，饱和） |
| 24 | u32 | `color_rgba` |
| 28 | 12×n B | `points`：`f32 u, f32 v, u16 pressure, u16 t_ms` |

服务端仅做 fan-out（`broadcast::Sender`，容量 1024，`lagged` 丢弃），不应用、不持久化。

**ACK (0x08)**

| Offset | Type | Field |
| --- | --- | --- |
| 0 | u32 | `acked_seq`（累计确认） |
| 4 | u32 | `server_seq` |
| 8 | u32 | `epoch` |
| 12 | u8 | `status`：0 ok / 1 stale_epoch / 2 rejected |
| 13 | u16 + B | `message`（可空） |

**DOC_EVENT (0x09)**

| Offset | Type | Field |
| --- | --- | --- |
| 0 | u32 | `epoch`（事件后的新 epoch） |
| 4 | u8 | `kind` |
| 5 | u16 | `page_count` |
| 7 | u64 | `pdf_size` |
| 15 | u64 | `ink_rev` |
| 23 | u16 + B | `message` |

`kind`：`0` external_modified、`1` annots_restored、`2` geometry_changed、`3` file_missing、`4` file_reacquired、`5` bake_completed、`6` encrypted_quarantined、`7` replica_detected、`8` compacted、`9` update_available。

**PING / PONG (0x0A / 0x0B)**：`u64 unix_ms`（回显对端值 + 自身时间各 8 B 时仅回显；实现取回显语义：`PING` 携带发送时间，`PONG` 原样返回）。

**ERROR (0x0C)**

| Offset | Type | Field |
| --- | --- | --- |
| 0 | u16 | `code` |
| 2 | u32 | `ref_seq` |
| 6 | u16 + B | `message` |

### 6.5 错误码

| Code | 名称 | HTTP 类比 | 处理 |
| --- | --- | --- | --- |
| 1000 | `E_PROTO` | 400 | 关闭连接 |
| 1001 | `E_DOC_NOT_FOUND` | 404 | 关闭连接 |
| 1002 | `E_EPOCH_STALE` | 409 | 客户端全量重同步 |
| 1003 | `E_PAYLOAD_TOO_LARGE` | 413 | 丢弃该帧（不关闭） |
| 1004 | `E_DECODE` | 400 | 关闭连接 |
| 1005 | `E_DOC_LOCKED` | 423 | 指数退避重试 |
| 1006 | `E_ENCRYPTED` | 422 | 只读，UI 提示 |
| 1007 | `E_RATE_LIMITED` | 429 | 退避 |
| 1008 | `E_QUARANTINED` | 409 | 只读 |
| 1999 | `E_INTERNAL` | 500 | 重连 |

WS 关闭码：`4401` 未授权、`4404` 文档不存在、`4409` epoch 冲突、`4429` 限流、`1013` 服务端过载。

### 6.6 握手与同步时序

```mermaid
sequenceDiagram
  participant C as Client (yjs + indexeddb)
  participant S as Server (yrs DocSlot)
  C->>S: WS Upgrade (subprotocol inklayer.v1)
  C->>S: HELLO(seq=0, client_uuid, doc_id, SV_c)
  Note over S: 校验 doc / 加载 yrs 快照 / 检查 epoch
  S-->>C: WELCOME(epoch, ink_rev, SV_s, sync_mode)
  alt SV_c ⊂ SV_s 或互有差异
    S-->>C: SYNC_STEP2(update = diff(SV_c → SV_s))
    C->>S: SYNC_STEP2(update = diff(SV_s → SV_c))
  end
  Note over C,S: 进入 Live：双向 UPDATE / AWARENESS / INK_LIVE
  C->>S: UPDATE(stroke commit, seq=n, flags.bit1=ack)
  S-->>C: ACK(acked_seq=n, epoch)
  Note over S: 防抖 3s（连续书写最长 10s）后 Baker 增量写 PDF
  S-->>C: DOC_EVENT(bake_completed, ink_rev+1)
```

**重放安全**：`UPDATE` 是 CRDT 幂等操作，重复应用无副作用；`ACK` 仅用于 UI 显示"已同步"，正确性不依赖它。断线期间客户端继续本地写入（`y-indexeddb`），重连以 state vector 差分收敛。

**客户端同步状态机**

| 状态 | 进入条件 | 行为 | 出口 |
| --- | --- | --- | --- |
| `LocalOnly` | 启动即水合 `y-indexeddb`，无网络 | 全功能本地书写（笔迹只进 CRDT） | 网络可用 → `Connecting` |
| `Connecting` | 定时器/网络事件/深链接 | 建 WS，发 `HELLO(SV_c)`；15 s 超时 → `Reconnecting` | `WELCOME` → `Syncing` |
| `Syncing` | 收到 `WELCOME` | 应用 `SYNC_STEP2`，发送本地差分；`sync_mode=3` 直接 `Live` | 双端差分交换完成 → `Live` |
| `Live` | 差分完成 | 双向 `UPDATE`/`AWARENESS`/`INK_LIVE`；本地写入即时应用 | 断线 → `Reconnecting`；收到 `E_EPOCH_STALE`/`FULL_RESYNC` → `Syncing` |
| `Reconnecting` | 连接失败/关闭 | 指数退避（250 ms→8 s，±20% 抖动），本地继续可写 | 成功后 → `Connecting` |
| `ReadOnly` | `WELCOME` 标记只读（quarantined/replica/加密） | 可浏览、可套索导出，不可提交笔画 | 服务端状态恢复 → `Connecting` |

### 6.7 背压与限流

| 项 | 阈值 | 行为 |
| --- | --- | --- |
| 单帧 payload | 8 MiB | `E_PAYLOAD_TOO_LARGE` |
| 单笔点数 | 16384 | 帧校验失败，`E_DECODE` |
| 单连接帧速率 | 4096 帧/s（滑动窗口 1 s） | `E_RATE_LIMITED`，超 3 次断开 `4429` |
| `INK_LIVE` | 客户端 ≤ 30 Hz/笔 | 服务端 `broadcast` 满则丢弃 |
| 每文档待应用队列 | 1024 帧 | 超限断开 `1013`，客户端重连差分 |
| 每文档 outbox | 64 MiB | 暂停读取该连接（TCP 背压） |

---

## 7. 服务端并发模型

### 7.1 锁层级（自外向内，禁止逆序）

| 级 | 对象 | 类型 | 持有时长 | 允许阻塞 IO |
| --- | --- | --- | --- | --- |
| L0 | `AppState.config` | `arc_swap::ArcSwap` | 读随时 | 否 |
| L1 | `DocSlot.meta` | `tokio::sync::RwLock<DocMeta>` | 微秒 | 否 |
| L2 | `DocSlot.crdt` | `tokio::sync::RwLock<yrs::Doc>` | 微秒（apply 是纯 CPU） | 否 |
| L3 | `DocSlot.bake` | `tokio::sync::Mutex<()>` | 整个烘焙周期 | **是**（但只在 `spawn_blocking` 内） |
| L4 | 操作系统文件锁 | `fs4::FileExt::try_lock_exclusive` | 单次 append | 是 |
| L5 | SQLite | `sqlx::SqlitePool`（WAL） | 事务级 | 是 |

**规则**：
1. 禁止在持有 L2 读锁时 `await` 磁盘 IO；Baker 先在 L2 内把所需笔画编码为 owned `Vec`，释放后进入 L3。
2. L3 与 L4 只在 `spawn_blocking` 闭包内持有，避免阻塞 reactor。
3. 任何锁等待超过 5 s 记录 `warn` 指标，不 panic。

### 7.2 每文档状态机（Server `DocSlot`）

```mermaid
stateDiagram-v2
  [*] --> Discovered
  Discovered --> Parsing: ScanFound
  Parsing --> Live: ParseOk
  Parsing --> Quarantined: ParseFail / Encrypted
  Live --> Dirty: CrdtUpdateApplied
  Dirty --> Dirty: CrdtUpdateApplied (touch)
  Dirty --> Baking: DebounceFired / HardCapFired / FlushHint
  Baking --> Live: BakeOk (ink_rev++)
  Baking --> Dirty: BakeConflict (lock/EACCES/外部改动) (backoff)
  Baking --> Quarantined: GeometryDriftUnrecoverable
  Live --> Compacting: CompactRequested (idle≥60s)
  Compacting --> Live: CompactOk (epoch++)
  Live --> Missing: FileUnlinked
  Missing --> Parsing: FileReappeared
  Quarantined --> Parsing: ManualReindex
  Live --> Quarantined: EncryptedDetected
  Live --> Live: FsEventSelf (ignored)
  Live --> Dirty: FsEventExternal (epoch++, 全量 reconcile)
```

**转移表**

| From | Event | Guard | Action | To |
| --- | --- | --- | --- | --- |
| Discovered | `ScanFound` | 路径在 `watch_roots` 内、非符号链接逃逸 | 入队解析 | Parsing |
| Parsing | `ParseOk` | xref 可解析、非加密 | 加载/创建 yrs 快照、登记页框、`epoch=0`、arm watcher、更新 `expected_sig` | Live |
| Parsing | `ParseFail` | — | `status=quarantined`、reason 落库、`DOC_EVENT(kind=?)` 不发（文档未连接） | Quarantined |
| Live | `CrdtUpdateApplied` | update 成功应用 | 标记涉及页 dirty、置 `first_dirty_at`、唤醒 debounce（soft=now+3s，hard=first+10s） | Dirty |
| Dirty | `CrdtUpdateApplied` | 已有 dirty 页 | 仅刷新 `deadline = min(now+3s, first+10s)` | Dirty |
| Dirty | `DebounceFired` | `now ≥ deadline` 且无烘焙在途 | `try_lock` L3 成功 | Baking |
| Dirty | `HardCapFired` | `now ≥ first+10s` | 强制烘焙（忽略 soft 顺延） | Baking |
| Baking | `BakeOk` | 追加成功 + fsync + 尾部校验通过 | `ink_rev++`、更新 expected sig、DB 事务提交、广播 `bake_completed` | Live |
| Baking | `BakeConflict` | 锁失败 / 大小或尾哈希与预期不符 / 解析失败 | `epoch++`、放弃本次追加、保留 CRDT、退避 200ms×2^n（上限 5 s） | Dirty |
| Baking | `BakeIoError` | ENOSPC/EACCES | 回滚截断到 `pre_bake_size`、告警指标、退避重试 | Dirty |
| Baking | `GeometryDriftUnrecoverable` | 页数/页尺寸变化且无法映射 | 隔离，保留 CRDT 供人工重映射 | Quarantined |
| Live | `FsEventExternal` | 事件签名不匹配任何 expected 且非 10 s 内 last_written | `epoch++`、重解析、全量 reconcile | Dirty |
| Live | `FsEventSelf` | 签名命中 expected 队列 | 出队丢弃，刷新 `last_written` | Live |
| Live | `FileUnlinked` | 稳定 500 ms 后仍不存在 | 标记 missing，保留 yrs 内存与快照 | Missing |
| Missing | `FileReappeared` | 身份解析命中同 `doc_id` | 更新 path、重算 expected | Parsing |
| Live | `CompactRequested` | 无连接写入、idle≥60s、增量体积超阈值 | 全量重写临时文件 + 原子 rename | Compacting |
| Compacting | `CompactOk` | 新文件校验通过 | `epoch++`、重建 annot 索引、更新 expected | Live |

### 7.3 防抖驱动（精确语义）

```text
state: first_dirty_at: Option<Instant>, deadline: Option<Instant>, dirty_pages: HashSet<u16>

on_update(pages):
    let now = Instant::now();
    first_dirty_at.get_or_insert(now);
    dirty_pages.extend(pages);
    let soft = now + Duration::from_secs(3);
    let hard = first_dirty_at.unwrap() + Duration::from_secs(10);
    deadline = Some(min(soft, hard));
    notify.notify_one();

loop:
    select! {
        _ = notify.notified() => continue,
        _ = sleep_until(deadline) => {
            if dirty_pages.is_empty() { continue }
            run_bake().await;               // 内部持有 L3/L4
        }
        _ = shutdown.cancelled() => { run_final_bake().await; break }
    }
```

- 连续书写：每次更新把 soft 推迟到 `now+3s`，但 **绝不** 超过 `first_dirty_at+10s`。
- 烘焙完成后若 `dirty_pages` 非空（烘焙期间又有更新）：清空已提交的页（按 `ink_rev` 快照对比），立即重算 `first_dirty_at`；若仍有剩余则立刻进入下一轮（不额外等待 3 s，避免连续书写时刷盘饥饿）。
- `FLUSH_HINT`：把 `deadline` 置为 `now`，用于 `/crop` 前的"最新笔迹"保证（§10.3）。

### 7.4 文档生命周期与内存

- `DashMap<DocId, DocSlot>`；空闲文档（无连接、无 dirty、最后访问 > 10 min）由 `moka` 淘汰：先快照 yrs（`state.as_update()`）到 SQLite，再 drop。
- 重新访问时从快照 `apply_update` 水合，state vector 从客户端补齐差异，**不丢数据**。
- 单文档内存预算：yrs 文档 ≈ 笔画字节数 + 30% 索引开销；点数据 12 B/点。
- 进程级上限 `max_active_docs = 256`（可配置），超限按 LRU 淘汰。

---

## 8. 烘焙管线（铁律 2 + 3）

### 8.1 核心原则：Reconcile，不是 Replay

Baker 不依赖事件流回放（事件可能丢失、重复、乱序），每次烘焙对"应有状态"与"磁盘现状"做**三方对账**：

| 集合 | 来源 |
| --- | --- |
| `Desired` | CRDT 中未被 `tombstones` 标记的笔画（按 dirty 页过滤） |
| `Present` | 当前 PDF 中 `/NM` 以 `inklayer_v1_` 开头且可解析的注释（首次烘焙时扫描全文件，之后维护在内存 + SQLite） |
| `Ledger` | `baked_strokes` 表（doc_id, stroke_id, page, obj_no, annot_ref, bbox, baked_rev） |

```
to_add    = Desired \ Ledger.present_set        (或 Ledger 与 Present 不一致的项)
to_remove = Ledger.present_set \ Desired        (含被外部删除的 annot → 重新添加，见 F02)
to_update = Desired ∩ Ledger 但 bbox/page 变化   (仅几何漂移，v1 罕见，走 remove+add)
```

**关键性质**：即使 WatcherGuard 完全失效、外部软件删光了所有注释，下一次 reconcile 也会把 `Desired \ Present` 全部补写；反之墓碑也会把残留注释删掉。幂等、自愈。

### 8.2 增量写入算法（`server/src/pdf/incremental.rs`）

每次烘焙是一个**追加事务**：

```
1.  snapshot  = CRDT 读取 dirty 页的 live 笔画（owned bytes），释放 L2
2.  lock      = try_lock_exclusive(PDF handle)          // L4；失败 → BakeConflict
3.  verify    = stat(size) + blake3(tail 4KB) 与 expected_sig 比对
                不一致 → 外部改动 → BakeConflict
4.  parse     = 复用缓存 Document（file ≤ 64 MiB）否则重新解析
5.  decide    = 最后一个 xref 类型：XRefStm 存在或 /Type /XRef → 追加 xref stream
                否则 → 追加经典 xref 表
6.  emit      = 为每个 to_add:
                  a. 新对象号 N（page annot dict, 内含 /AP /N 引用）
                  b. 新对象号 N+1（Form XObject 外观流）
                  c. 新对象号 N+2 仅在高亮需要共享 ExtGState 时创建（默认把
                     `/ExtGState` 内联进 Form 的 `/Resources`，不额外占对象号）
               为每个 to_remove:
                  a. 从页 /Annots 移除对应 ref；如 /Annots 为间接数组，重写该数组对象
                  b. 不删除旧 annot 对象（成为孤儿，合法；由 compaction 回收）
               重写受影响 page 对象（同对象号，新偏移）与 /Info（更新 Vessel PDFRev）
7.  append    = 原文件字节保持不变，从 EOF 追加:
                  "<obj> <gen> obj\n<serialized object>\nendobj\n" × K
                  XRef Stream 风格:
                    "<xref_obj_no> 0 obj\n<< /Type /XRef /W [1 8 2] /Index [i1 c1 i2 c2]"
                    "   /Filter /FlateDecode /Length <n> /Prev <旧 startxref>"
                    "   /Size <N> /Root <ref> /Info <ref> /ID [<旧ID1> <旧ID2>] >>"
                    "stream\n<flate(type|offset|gen 条目)>\nendstream\nendobj\n"
                  经典 xref 风格:
                    "xref\n0 1\n0000000000 65535 f \n<i1> <c1>\n"
                    "<每条：10 位偏移 + 空格 + 5 位 gen + 空格 + 'n' + 空格 + 换行>"
                    "trailer\n<< /Size <N> /Root <ref> /Info <ref> /Prev <旧 startxref> /ID [...] >>\n"
                  "startxref\n<新 xref 偏移>\n%%EOF\n"
8.  sync      = fsync(file)
9.  verify    = 重新解析尾部 xref（lopdf，仅新段）→ 确认新对象号可解析
10. commit    = DB 事务：upsert baked_strokes / 更新 next_obj_no / ink_rev / current_hash / bake_txn 清除
11. release   = unlock, expected_sig 入队（WatcherGuard）
```

**字节精确性**：xref 偏移必须由计数 writer 在写出时记录（`CountingWriter`），不能"先写后算"。对象序列化使用 `server/src/pdf/serializer.rs`（自研最小序列化器：Dictionary / Array / Name / Integer / Real / String / HexString / Stream / Reference），保证与 xref 偏移完全一致；`lopdf` 负责**解析与校验**（读路径、单元测试 round-trip），不负责写。

> **为什么不直接用 `lopdf::Document::save`**：它是全量重写（内存 + 磁盘 O(file)），直接违反铁律 3，且对大文件不可接受。lopdf 在写路径只用于测试期交叉验证：我们的增量输出必须能被 `lopdf::Document::load` 与 pdfium 重新打开。

### 8.3 注释与外观流规范（铁律 2）

每个笔画生成一个 `/Subtype /Polygon` 注释：

```
<< /Type /Annot
   /Subtype /Polygon
   /Rect [rx0 ry0 rx1 ry1]                    % 页坐标，含 1pt 外扩，保证 rx0<rx1, ry0<ry1
   /NM (inklayer_v1_<uuidv7>)
   /T (inklayer)
   /P <page ref>
   /C [r g b]                                  % 描边色（PDF.js 回退路径）
   /IC [r g b]                                 % 内部填充色（Polygon 回退路径）
   /CA <alpha>                                 % 常量透明度，高亮 < 1
   /F 4                                        % Print
   /BS << /W 0 /S /S >>
   /Border [0 0 0]
   /CreationDate (D:YYYYMMDDHHmmSSZ)
   /M (D:YYYYMMDDHHmmSSZ)
   /Vertices [x0 y0 x1 y1 ...]                 % 页坐标，外观轮廓的降采样（≤192 点）
   /AP << /N <form xobject ref> >>
>>
```

外观流（Form XObject）：

```
<< /Type /XObject /Subtype /Form /FormType 1
   /BBox [0 0 bw bh]
   /Resources << /ExtGState << /GS0 << /Type /ExtGState /ca <alpha> /CA <alpha> >> >> >>
   /Length <n>
>>
stream
q
/GS0 gs                    % 仅 alpha<1
<r> <g> <b> rg
<path: 所有点减去 (rx0, ry0)，m/l 闭合 h>
f
Q
endstream
```

- 路径用 `m`、`l`、`h`、`f`（填充，非描边），闭合多边形，非零环绕。
- 坐标格式化 `%.3f`；每行一条路径指令组，便于 diff 与调试。
- `/Vertices` 与 `/AP` 同轮廓，是 **PDF.js 兼容双保险**：PDF.js 的 `PolygonAnnotationElement` 会优先读取 `/Vertices` 做 SVG 绘制（使用 `/IC` 填充）；其他阅读器使用 `/AP`。两者视觉一致。ADR-0004。
- `/Rect` 与 `BBox` 必须满足 `BBox = [0,0,Rect.width,Rect.height]`，路径坐标 = 页坐标 − `Rect` 左下角。
- 高亮（highlighter）alpha 0.32、`/BM` 不使用（Multiply 在部分阅读器不支持）；`marker` alpha 1.0 但笔宽更大。

**文本注释**：文本使用 `/Subtype /FreeText`，同样带 `/AP` Form XObject 与 `/NM inklayer_v1_<uuidv7>`。`/Contents` 以 UTF-16BE 保存原文；`/AP` 内把宿主字体（`INKLAYER_TEXT_FONT`）的字形轮廓转换为 PDF 路径填充，因此不依赖字体嵌入也能显示中文。代价是文本视觉可读但不可选；复制/搜索依赖阅读器读取 `/Contents`。字形字体缺失时该文本注释跳过烘焙并记录警告。

**轮廓生成**：客户端 `client/src/engine/render/strokeOutline.ts` 与服务端 `server/src/pdf/ink_geom.rs` 使用同一确定性算法（法线偏移 → 端点圆帽 → Douglas-Peucker 0.15 pt 简化），参数冻结在 `INK_GEOM_V1`。单点/极短笔画直接生成圆或胶囊，避免退化轮廓。

### 8.4 对象流（ObjStm）与混合 xref

- 被覆写的对象（page、/Info、/Annots 数组）即使原本位于 ObjStm 中，也以**顶层对象**写出同对象号新版本；新的 xref 段以 type-1 条目覆盖旧条目（规范允许，最近段优先）。对象号不变，**generation 保持原值**（原 gen 无法从 ObjStm 读出时按 0 写出并在账本记录）。
- 新建对象号从 `max(旧 /Size − 1, 扫描到的最大对象号) + 1` 开始连续分配；`/Size = 最后分配号 + 1`。
- `/Annots` 可能继承自 Pages 节点：解析时沿 `/Parent` 链取到有效数组，写回时**在页对象上物化为直接数组**，避免继承语义在增量段中产生歧义。
- 新对象永远写顶层，不新建 ObjStm（减少复杂度）。
- 若旧 trailer 含 `/XRefStm`（混合文件），新段使用 xref stream 风格，`/Prev` 指向旧经典表，链式解析有效。
- 线性化 PDF：增量写会使原线性化提示表失效；保留原 `/Linearized` 字典不删除，阅读器会回退到尾部 xref 解析（首次打开略慢），由 compaction 在空闲期重建。
- 加密 PDF：解析到 `/Encrypt` 立即拒绝（F06）。

### 8.5 压实（Compaction）

触发：`(file_size - baseline_size) > max(8 MiB, 25% * baseline_size)` 且空闲 ≥ 60 s。

- 读当前文件 → 移除所有 `inklayer_v1_` 注释 → 按 CRDT 全量生成注释 → `lopdf::Document::save` 到同目录临时文件 → fsync → 原子 `rename`。
- 重写前剥离旧 trailer 的 `/Prev`、`/XRefStm` 以及 xref-stream 专属键（`/Type /XRef`、`/W`、`/Index`、`/Filter`、`/Length`），否则 `/Prev` 仍指向旧字节流，重载会失败（`tests/compaction.rs` 覆盖）。
- 保留 `/Info /InkLayerDocId` 与 `doc_id`，`epoch++`，重建 `baked_strokes`（重新扫描新文件），更新 `baseline` 与 `expected_sig`。
- 压实的 IO 是 O(file)，因此只允许在无活跃写入时进行；失败则保留原文件并回退 `Live`。

### 8.6 失败原子性（`bake_txn`）

写前在 SQLite 插入一行：

```sql
INSERT INTO bake_txn(doc_id, pre_size, expected_size, pre_tail_hash, started_at, epoch)
VALUES (?, ?, ?, ?, ?, ?);
```

- 成功提交后删除该行。
- 启动时若存在未清除的行：`stat.size > pre_size` 且尾部哈希不等于 `expected_size` 对应的期望 → 截断到 `pre_size`（文件只被我们追加，截断安全），重新 reconcile。见 F01。

---

## 9. WatcherGuard（铁律 3 的死循环防护）

### 9.1 预期签名

```rust
struct ExpectedWriteSignature {
    path: PathBuf,
    size: u64,
    tail_len: u32,           // min(4096, size)
    tail_blake3: [u8; 32],   // 文件末尾 tail_len 字节
    written_at: Instant,
    epoch: u32,
}
```

存储：`DashMap<PathBuf, VecDeque<ExpectedWriteSignature>>`（每个 doc 一条队列，写前 push，事件消费时 pop_front 匹配）。

> 对铁律 3 的精化：单值 `DashMap<PathBuf, ExpectedWriteSignature>` 在"1 秒内连续两次烘焙"时，
> 第二次写会覆盖第一次的预期值，导致第一次的 watcher 事件被误判为外部写。队列长度实际为 0–2，
> 代价可忽略，换取了多写场景下的判定正确性；判定仍只比较 `(size, tail_blake3)`，语义不变。

### 9.2 事件判定（`watcher_guard.rs::classify`）

```
on_fs_event(path, kind):
  debounce 150 ms 合并同一路径事件
  sig = observe(path)            // size + tail hash；文件不存在 → FileUnlinked
  if let Some(front) = expected.front() and sig == front:
      expected.pop_front(); last_written = sig; return SelfWrite
  if sig == last_written and now - last_written_at < 10 s:
      return DuplicateSelfWrite
  return ExternalWrite(sig)
```

`notify` 在部分平台会合并/丢失事件，因此额外每 30 s 对 `Live/Dirty` 文档做一次轻量轮询：`stat + tail hash` 与 `expected_sig`（最后一次成功写入）比对，不一致即视为 `ExternalWrite`。轮询成本为每文档每 30 s 一次 4 KiB 读。

### 9.3 外部写入处理（`ExternalWrite` 分支）

1. `epoch++`（客户端据此丢弃瓦片/裁剪缓存）。
2. 重新解析文件：页数、页框、`/Rotate`、`/Annots`、`/Info /InkLayerDocId`。
3. **`doc_id` 校验**：内嵌标记存在且等于内存值 → 同一文档；否则走 §4.1 身份解析；仍不匹配 → 视为替换文件，进入 `Quarantined`（F16）并 `DOC_EVENT(geometry_changed)`。
4. **页框签名**：变化 → §3.4 映射；可恢复则重烘焙，不可恢复则隔离。
5. **注释丢失检测**：`Present` 中 `inklayer_v1_` 注释少于 `Ledger` → 标记 `annots_lost`，下一次 reconcile 全量补写（这就是"外部覆盖保存自动恢复"）。
6. 更新 `expected_sig` 为当前观测值，避免把外部写误判为自写；之后正常进入 `Dirty`。

### 9.4 自写风暴防护

- 若 1 s 内 `SelfWrite` 事件 > 4 次（某些平台一次写产生多个事件），提高该路径 debounce 至 500 ms，并记录指标。
- 烘焙期间不再触发烘焙（L3 互斥 + `try_lock`），保证串行。

---

## 10. 渲染池（铁律 5）

### 10.1 pdfium 线程模型

- pdfium 非线程安全，且 `Pdfium` 不是 `Send`：v1 使用**单渲染线程**，在专用线程内初始化并串行处理任务；任务通过有界通道排队，10 s 超时返回 503。
- 多 worker 需要**进程隔离**（每 worker 一个子进程 + IPC），是文档化的升级路径，不在 v1 范围。
- 请求结果由 `mpsc` 回传；瓦片另有 moka 字节权重缓存（512 MiB）。
- worker 线程崩溃（C 层 abort 不可恢复）：进程级 `panic=abort` 下不可捕获，因此**每 worker 一个子进程**是可选加固（配置 `render.isolation = thread|process`，默认 `thread`，进程模式下用 `pdfium-render` 的独立二进制 + IPC）。v1 默认 thread，文档记录风险。

### 10.2 瓦片渲染

- 网格：`TILE_PX = 512`（物理像素）。`scale(z) = 0.5 * 2^(z/2)`，`z ∈ [0, 10]`（0.5× 至 16×）。
- 页面像素尺寸：`px_w = ceil(Dw * scale)`，`px_h = ceil(Dh * scale)`；列数 `cols = ceil(px_w / 512)`，行数同理。
- 渲染单块：构造矩阵 `M = S(scale) · T(-x*512, -(y*512)) · R(r)`（`R(r)` 为 §3.2 的 display 矩阵），bitmap 尺寸 `min(512, remaining)`，`FPDF_RenderPageBitmapWithMatrix` + `FPDF_ANNOT`。
- **v1 实现说明**：为降低 pdfium 绑定复杂度，当前实现先以 ≤4096 px 渲染整页再裁剪瓦片；极端缩放下清晰度有上限。逐块矩阵渲染是后续优化，不改变 API 或缓存键。
- 背景：白底（瓦片用于阅读，不透明）；格式 WebP。
- **瓦片刻意不渲染 PDF 注释**（`render_annotations(false)`）：客户端始终从 CRDT 叠加笔迹；若瓦片再渲染一次已烘焙注释，会出现亚像素重影。瓦片只负责页面底图，注释由 `/crop` 负责。
- 缓存键：`(doc_id, epoch, ink_rev, page, z, x, y)`；容量按字节加权，上限 512 MiB；`epoch` 或 `ink_rev` 变化即失效。

### 10.3 裁剪（`/crop`）

- 入参 `rect` 在 **C 空间**（铁律 1），`scale` 默认 2.0（144 dpi），上限 6.0；`pad` 为比例（默认 0.04，上限 24 pt）。
- 若请求带 `ink=1`（默认）：先 `FLUSH_HINT` + 等待该文档 `ink_rev` 前进（最多等 2 s；超时则用现有磁盘内容，并在 `X-Bake-Wait-Ms` 头标注）——保证 Obsidian 中粘贴的图片包含最新笔迹。
- 透明底：pdfium 不会为普通页面内容写入 alpha，因此先以**白底 + `/FPDF_ANNOT`** 渲染，再做 white-key 反预乘（`alpha = 255 - min(r,g,b)`，颜色反解），得到带抗锯齿的透明 PNG；此路径同时包含已烘焙的 `/AP` 笔迹。
- 输出 PNG（`format=png`）或 WebP（`format=webp`），`Content-Type` 严格匹配；`ETag = W/"<doc_id>-<ink_rev>-<page>-<rect>-<scale>-<ink>-<fmt>"`，命中 `If-None-Match` 返回 304。
- 响应头 `X-Ink-Rev`、`X-Bake-Wait-Ms`、`Cache-Control: no-cache`（必须每次校验，因为烘焙会改变内容）。

### 10.4 资源与配额

- 单请求最大输出像素 `4096×4096`（超出 400）。
- 每 IP 渲染并发 ≤ 8；队列满返回 429 + `Retry-After: 1`。
- pdfium `FPDF_InitLibrary` 在进程启动时一次；`FPDF_DestroyLibrary` 在优雅关闭时调用。

---

## 11. HTTP API 契约（`/api/v1`）

### 11.1 通用

- 认证：`Authorization: Bearer <INKLAYER_TOKEN>`；WS 允许 `?token=`。比较使用常量时间。
- 错误体（RFC 7807 风格）：

```json
{ "error": { "code": "E_DOC_NOT_FOUND", "message": "doc not indexed", "doc_id": "0000000000000000000000000000000000000000000000000000000000000000" } }
```

- `doc_id`：64 位小写 hex（BLAKE3 raw 32 B 的 hex）。
- 所有时间：Unix 毫秒（整数）。
- 幂等：GET/HEAD 幂等；`POST /flush`、`POST /scan` 幂等。

### 11.2 端点表

| Method | Path | 说明 |
| --- | --- | --- |
| GET | `/api/v1/health` | `{status, version, docs, uptime_ms}` |
| GET | `/api/v1/docs` | 文档列表；`?q=` 路径子串过滤；分页 `?limit=≤200&offset=` |
| POST | `/api/v1/docs/scan` | 触发根目录重扫；`{added, removed, updated}`；幂等 |
| GET | `/api/v1/docs/{doc_id}` | 文档详情（见 11.3） |
| GET | `/api/v1/docs/{doc_id}/manifest` | 页框、旋转、`page_box_sig`、`content_hash`、`ink_rev`、`epoch` |
| GET | `/api/v1/docs/{doc_id}/path` | 当前绝对路径 + `exists`（用于构造 Obsidian URI） |
| GET | `/api/v1/docs/by-path?path=` | 路径 → `doc_id`，按需建索引；默认接受服务端任意可读路径，`INKLAYER_RESTRICT_TO_WATCH_ROOTS=1` 时仅限 `watch_roots` |
| GET | `/api/v1/docs/{doc_id}/pages/{page}/tile` | WebP 瓦片（见 11.4） |
| GET | `/api/v1/docs/{doc_id}/crop` | 透明 PNG/WebP 裁剪（见 11.5） |
| GET | `/api/v1/docs/{doc_id}/strokes` | 笔画查询（见 11.6） |
| POST | `/api/v1/docs/{doc_id}/flush` | 强制烘焙；`?wait=1` 同步等待 ≤5 s；返回 `{ink_rev, pdf_size, waited_ms}` |
| POST | `/api/v1/docs/{doc_id}/reindex` | 丢弃缓存，按文件重建索引（隔离恢复用） |
| GET | `/api/v1/docs/{doc_id}/ws` | WebSocket Upgrade |
| GET | `/api/v1/events` | SSE：全局 `DOC_EVENT` 流（可选，Web 客户端用于跨标签页同步） |
| GET | `/api/v1/releases/latest` | 自托管客户端版本清单（`latest.json`，含文件 URL/SHA-256） |
| GET | `/api/v1/releases/download/{name}` | 下载清单中列出的安装包（Bearer 或 `?token=`） |

**只读原则**：笔画的新增/删除/修改**只能**通过 WS + CRDT。REST 没有任何写笔迹的接口（防止双写路径破坏单点写入）。

### 11.3 文档详情

```json
{
  "doc_id": "9f2c4a7b1e5d8036c9b2f6a4d7e18c3b5a9f0d2e4c6b8a1f3d5e7c9b0a2f4d6e",
  "path": "/vault/attachments/paper.pdf",
  "byte_size": 18432011,
  "page_count": 42,
  "epoch": 7,
  "ink_rev": 31,
  "status": "live",
  "ink_strokes": 1290,
  "page_box_sig": "5c1e9a3f7d2b8046e1c5a9f3d7b2e6c04a8f1d5e9b3c7a2f6d0e4b8c1a5f9d3e",
  "last_baked_at": 1765400000000,
  "quarantined_reason": null,
  "replicas": []
}
```

### 11.4 瓦片

`GET /api/v1/docs/{doc_id}/pages/{page}/tile?z=2&x=0&y=1`

| Param | 约束 | 默认 |
| --- | --- | --- |
| `page` | 1-based，`1..=page_count` | 必填 |
| `z` | `0..=10` | 2 |
| `x`,`y` | `< cols`,`< rows`（超出 404） | 必填 |

响应：`200 image/webp`，`ETag: "<content_tag>-<epoch>-<page>-<z>-<x>-<y>"`。瓦片刻意不渲染 PDF 批注（批注由客户端 CRDT 墨迹层叠加），因此 `ink_rev` 不参与 ETag/缓存键；`?v=` 仅为兼容保留并被忽略。
`content_tag` 是 manifest 中 `content_hash` 的前 16 位，客户端把它作为 `?c=` 放进瓦片 URL，避免数据库重建/epoch 回退时复用旧文件的不朽缓存。
URL 带 `?e=<当前 epoch>` 时返回 `Cache-Control: public, max-age=31536000, immutable`；
否则返回 `Cache-Control: no-cache` 并使用 `If-None-Match` 校验（外部修改会提升 `epoch`，旧 URL 自然失效）。
错误：`400 E_TILE_OUT_OF_RANGE`、`404`、`503 E_RENDER_BUSY`。

### 11.5 裁剪

`GET /api/v1/docs/{doc_id}/crop?page=3&rect=120.5,340.2,260,90&scale=2&pad=0.04&format=png&ink=1&bg=transparent`

| Param | 含义 | 约束 |
| --- | --- | --- |
| `rect` | `u,v,w,h`，C 空间 pt | `w,h > 0`，与页框相交非空 |
| `scale` | 输出倍率 | `0.5..=6`，默认 2 |
| `pad` | 外扩比例 | `0..=0.2`，默认 0.04 |
| `format` | `png` / `webp` | 默认 png |
| `ink` | 是否等待最新烘焙 | `0` / `1`，默认 1 |
| `bg` | `transparent` / `white` | 默认 transparent |

响应头：`ETag`、`X-Ink-Rev`、`X-Bake-Wait-Ms`、`X-Rect-Abs`（实际输出矩形，含 pad，C 空间）。

### 11.6 笔画查询

`GET /api/v1/docs/{doc_id}/strokes?page=3&bbox=100,300,400,450&ids=a,b&include_deleted=false&limit=5000`

```json
{
  "doc_id": "9f2c4a7b1e5d8036c9b2f6a4d7e18c3b5a9f0d2e4c6b8a1f3d5e7c9b0a2f4d6e",
  "ink_rev": 31,
  "encoding": "f32x2_u16x2_le_v1",
  "strokes": [
    {
      "id": "0193a1f2-7c4d-7e8a-9b1c-2d3e4f5a6b7c",
      "page": 3,
      "tool": "pen",
      "color": 4281545523,
      "width": 2.4,
      "bbox": [120.1, 340.0, 381.2, 430.9],
      "created": 1765399000123,
      "author": "c0ffee00-1a2b-4c3d-8e9f-001122334455",
      "deleted": false,
      "points_b64": "AAAAAAAAAAAAAAAA"
    }
  ]
}
```

`points_b64` 为 12 B/点编码的 base64（与 CRDT `points` 字节完全一致）。

### 11.7 深链接（Obsidian 图床）

服务端不生成链接，客户端套索导出时按下述模板拼装：

```
[![手写批注 P.{page}]({server_url}/api/v1/docs/{doc_id}/crop?page={page}&rect={x},{y},{w},{h})](vesselpdf://open?doc={doc_id}&page={page}&rect={x},{y},{w},{h})
```

- `rect` 保留 2 位小数（pt）。
- `server_url` 来自客户端配置（自部署地址），不含尾斜杠。
- 图片链接 `img` 的 `rect` 使用**套索 bbox + pad** 后的实际矩形（与 `X-Rect-Abs` 一致），保证图文对应。

### 11.8 `/open` Web 路由

`GET /open?doc=<id>&page=<p>&rect=<x,y,w,h>[&strokes=<csv>]`

- 静态 Web 客户端（Phase 3）解析 query → `DeepLinkRouter`。
- Tauri 客户端由 `vesselpdf://` 直接交给深链接插件，兼容旧 `inklayer://`，Web 路由仅作为浏览器降级入口。

### 11.9 深链接唤醒与聚焦动画契约（铁律 6）

**URI**：`vesselpdf://open?doc={doc_id}&page={page}&rect={x,y,w,h}&strokes={comma-separated-ids}`（兼容旧 `inklayer://`）

| 参数 | 必需 | 校验 | 语义 |
| --- | --- | --- | --- |
| `doc` | 是 | 64 hex | 目标文档 |
| `page` | 是 | `1..=page_count` | 1-based 页号 |
| `rect` | 否 | 4 个有限数，`w,h>0` | C 空间目标区域（pt） |
| `strokes` | 否 | UUIDv7 列表，≤ 256 个 | 需要额外高亮的笔画 |

**冷启动**：Tauri `deep-link` 插件在 `setup` 前缓存首个 URL；前端挂载后由 `DeepLinkRouter` 消费。
`ViewportFocusAnimator` 等待三件事后启动动画：① 文档 manifest 加载完成；② 目标页瓦片首帧可见；
③ yjs 本地水合完成（或 300 ms 超时，先动画后补全）。

**视口聚焦数学**：

- 目标矩形 `R`（C 空间）先按 §3.2 变换到 D 空间，得到 `Rd`；无 `rect` 时退化为整页。
- 可视区尺寸 `Vw × Vh`（canvas CSS 像素）。目标缩放 `s* = min(Vw / (Rd.w × 1.15), Vh / (Rd.h × 1.15))`，
  并夹在 `[minZoom, maxZoom]`；**1.15** 即四周各留 15% 呼吸边距。
- 目标平移使 `Rd` 中心对准可视区中心；`s` 与 `panX/panY` 在 **420 ms** 内以 `cubic-bezier(0.22, 1, 0.36, 1)`
  插值（`prefers-reduced-motion` 时直接跳转）。
- 高亮框：`1.8 s` 呼吸动画（透明度 0.15 → 0.55 → 0.15，周期 900 ms，共 2 个周期），随后 **300 ms** 淡出；
  若有 `strokes`，额外对命中笔画做轮廓描边脉冲（同节奏）。
- 动画结束事件 `inklayer:focus-complete` 供 UI/测试断言；重复深链接打断当前动画并从当前插值状态重新起步。

**单实例热唤醒**：第二实例把 argv 中的 URL 通过单实例插件回调转发给首实例（Phase 4 实现），
首实例走同一 `DeepLinkRouter` 路径；若文档已打开且 `doc_id` 相同，仅触发聚焦动画，不重新加载。

### 11.10 跨设备控制面（Flutter）

文档协作 WS 只在某文档打开后存在，不能驱动“文档库 → 打开某页”。Flutter 客户端因此额外维护一条控制 WS：

- `GET /api/v1/control/ws?client=<device>&kind=pc|android|ios&token=<token>`：长期连接，20s 服务端 Ping；客户端指数退避重连。
- `POST /api/v1/control/open`：`{doc_id, page, target, intent?, rect?, source?}`；`intent=edit|view`，服务端校验 doc 存在、`page ∈ 1..=page_count`，然后推送。
- `GET /open?doc=...&page=...&target=...&intent=...`：公开 landing，尝试唤起 `vesselpdf://`，失败时提供下载回退。
- `POST /api/v1/control/links`：生成短时效 `/edit?...&sig=...` 能力链接。
- `GET /edit?...&sig=...`：公开但验签，触发控制面投递，不返回 PDF。
- `GET /api/v1/control/clients`：列出在线 `client/kind`，用于指定单台设备。
- `GET /api/v1/control/requests/{request_id}`：查询 `queued/delivered/opened/editing/ended`。
- `POST /api/v1/control/requests/{request_id}/status`：目标客户端上报 `opened|editing|ended`。
- Obsidian 插件（`obsidian-plugin/`）在 PDF 视图标题栏注册发送按钮，只暴露两档：移动端向 `android` + `ios` 各发一次，PC 向 `pc` 发一次；菜单先本地渲染，选中档位后才解析 `doc_id` 并发送，未索引路径在通知中给出完整路径与 `INKLAYER_WATCH_ROOTS` 提示。
- `target`：`all` / `pc` / `android` / `ios` / 精确设备名；离线请求进入 300s TTL 队列并在连接时补发。
- 消息：`{"type":"open","request_id":"...","doc_id":"...","page":N,"rect":[...]?, "source":"..."}`。
- Flutter `AppShell` 把请求转成 `ViewerPage.initialPage` / `openRequestId`；同一文档的新请求调用 `ViewerController.goToPage(N)`，不重载 PDF。`page` 始终是 1-based PDF 页号，不做滚动偏移近似。
- 控制消息不进入 CRDT、live-stroke、PDF 烘焙或撤销栈；它只改变当前视图的页。
- 冷启动边界：该通道只覆盖仍在运行或后台保持 WS 的进程；Android 被系统杀死后需要 FCM/前台服务，不能靠局域网 WS 拉活。
- 原生深链：Windows 安装包注册 `HKCU\Software\Classesesselpdf` 与兼容的 `inklayer`，冷启动走 argv，热启动用 `Local\InkLayerFlutterSingleInstance` 互斥体 + `WM_COPYDATA` 转发到首实例并用 `ShowWindow/SetForegroundWindow` 置前；Android 用 `VIEW/BROWSABLE` intent-filter + `singleTop.onNewIntent`，通过 `app.inklayer.flutter/deeplink` MethodChannel 送入 `AppShell`。

---

## 12. 故障恢复矩阵

约定：**RPO** 针对笔迹数据（客户端 `y-indexeddb` 为最终副本），**RTO** 针对"磁盘 PDF 反映最新笔迹"。

| ID | 故障 | 检测 | 数据风险 | 自动恢复 | RPO | RTO | 运维动作 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| F01 | 服务端在 append 中途崩溃/断电 | 启动时 `bake_txn` 残留 + `size ≠ expected_size` | 文件尾部可能半截 | 截断到 `pre_size`，从 CRDT 重新 reconcile；`ink_rev` 不变 | 0（客户端持有） | ≤ 2 个防抖周期 | 观察 `bake_recovered_total` |
| F02 | 外部软件全量覆盖保存（Acrobat "另存为"覆盖），注释丢失 | Watcher 签名不匹配 + `inklayer_v1_` 注释数 < Ledger | 磁盘笔迹暂时丢失 | `epoch++` → 重解析 → reconcile 全量补写；`DOC_EVENT(annots_restored)` | 0 | ≤ 3 s + 烘焙 | 无 |
| F03 | 外部软件增量追加（保留注释） | 签名不匹配，但注释集合一致 | 无 | 仅更新 `expected_sig` 与 `epoch`，不重烘焙 | 0 | 即时 | 无 |
| F04 | 文件被移动/重命名 | inotify Remove+Create / 轮询 | 无（`doc_id` 由内嵌标记/哈希保持） | 身份解析命中 → 更新 `path`，watcher 重挂 | 0 | ≤ 30 s（轮询） | 无；双链不断 |
| F05 | 同一 `doc_id` 出现在两条路径（同步副本） | 扫描时哈希/标记冲突 | 有（双写会分叉） | 后到者标 `replica`，只读；`DOC_EVENT(replica_detected)` | 0 | 即时 | 选择主副本策略 |
| F06 | 加密 PDF（`/Encrypt`） | 解析 trailer | 不可写 | 隔离 `quarantined: encrypted`；CRDT 保留但不下发烘焙 | 不适用 | — | 解密后手动 reindex |
| F07 | PDF xref 损坏、无法解析 | `ParseFail` | 无法烘焙 | 隔离；保留 CRDT 快照；提供 `/reindex` 手工入口 | 0（CRDT） | 修复后手动 | 用 qpdf 修复后 reindex |
| F08 | 已签名 PDF（`/AcroForm /SigFlags`） | 解析时检测 | 签名失效（用户可见） | 默认拒绝写入（配置 `allow_signed_pdf=false`）；开启时先告警再烘焙 | 不适用 | — | 用户决策 |
| F09 | 磁盘满（ENOSPC） | `write_all` 错误 | 无（截断回滚） | 截断到 `pre_size`，保留 dirty，退避重试（200ms 起，上限 5 s），指标告警 | 0 | 释放空间后 ≤ 5 s | 清理空间 |
| F10 | 文件被 Acrobat 独占打开（锁不死） | `try_lock` 失败 / 写入 EACCES | 无 | `BakeConflict`，退避重试；UI 显示"文件被占用" | 0 | 解锁后 ≤ 5 s | 关闭占用程序 |
| F11 | SMB/NFS 上 mtime/size 缓存不一致 | 写后尾部校验失败 | 无 | 视为 `BakeConflict`，重读-重试（最多 3 次），仍失败则隔离 | 0 | 网络恢复后 | 建议本地磁盘 |
| F12 | 外部修改页框/旋转/页数 | `page_box_sig` 变化 | 视觉位置可能错位 | `/Rotate` 仅失效缓存；CropBox 平移按 `u′=u−Δx` 自动重映射并重烘焙；页尺寸/页数变化 → 隔离 + `DOC_EVENT(geometry_changed)` | 0 | 人工确认 | 引导 remap |
| F13 | 客户端长时间离线后合并 | 重连 `HELLO` state vector | 无（CRDT 收敛） | 差分同步；墓碑 LWW | 0 | 秒级 | 无 |
| F14 | 重复/乱序帧 | yrs 幂等合并 | 无 | 忽略重复；ACK 仅 UI | 0 | — | 无 |
| F15 | 恶意超大/畸形帧 | 帧校验 | 服务端内存 | `E_PAYLOAD_TOO_LARGE`/`E_DECODE`；连接级限流 | 无 | — | 指标告警 |
| F16 | 外部替换为完全不同的 PDF（同名） | 内嵌 `doc_id` 不匹配且内容哈希不匹配 | CRDT 成为孤儿 | 隔离原文档，新文件按新 `doc_id` 索引；`DOC_EVENT(geometry_changed)` | 0 | 人工 | 重新关联 |
| F17 | watcher 事件风暴/自触发 | 事件计数 + 签名匹配 | 无 | 命中 expected 即丢弃；>4 次/s 自动降频 | 0 | — | 无 |
| F18 | CRDT 快照损坏 | 加载 `apply_update` 失败 | 服务端内存态 | 丢弃快照，从客户端 state vector 重灌；若全端离线则空文档（PDF 仍有已烘焙笔迹） | ≤ 已烘焙部分（PDF 可回读） | 重连后 | 备份 SQLite |
| F19 | `/NM` 碰撞（第三方伪造同名） | 去重时同一 NM 多个对象 | 误删（仅影响我们前缀） | 删除时移除**所有**匹配 NM；写入新 NM 前查重（UUIDv7 不可能碰撞） | 低 | — | 记录告警 |
| F20 | 服务端 OOM | 进程退出 | 无（客户端持有 + 快照） | 重启；`bake_txn` 恢复；重连差分 | 0 | 启动 + 重连 | 限制 `max_active_docs` |
| F21 | 同一目录启动两个服务进程 | `<data_dir>/instance.lock` 排他锁失败 | 双写风险 | 第二个进程启动即退出（exit 17），不触碰任何文件 | 0 | 即时 | 修正编排/端口 |

### 12.1 端到端收敛承诺

- 单端书写：笔落即渲染（本地 0 延迟），远端 ≤ 120 ms p95（局域网），磁盘 PDF ≤ 10 s（硬上限）。
- 双端并发书同一页：CRDT 收敛后两端笔画并集一致（字节级 state vector 相等）。
- 服务端崩溃后：客户端数据不丢；重启 ≤ 5 s 恢复 `Live`；磁盘收敛 ≤ 15 s。

---

## 13. 安全与部署

### 13.1 认证与网络

- 单一静态 Bearer token（`INKLAYER_TOKEN`，≥ 32 字节随机），常量时间比较。
- 默认绑定 `127.0.0.1:7801`；对外暴露需显式 `INKLAYER_BIND=0.0.0.0:7801` 并建议置于 TLS 反代（Caddy/Traefik）。
- CORS：`INKLAYER_ALLOWED_ORIGINS` 逗号分隔；默认允许同源、Tauri 壳 origin（`http://tauri.localhost` / `tauri://localhost`）与本地 Vite（5173）。Web 部署需显式列出前端 origin。
- WS 必须带 token（query 参数，浏览器无法设置 header）。

### 13.2 文件系统边界

- `watch_roots`：自动发现与文件监听范围（可多个），启动时 `canonicalize`；不构成访问边界。
- `by-path` 按需索引：默认接受服务端进程可读的任意 PDF 路径（先 `canonicalize`，要求是普通文件），入库后所有访问仍走 `doc_id`。
- `INKLAYER_RESTRICT_TO_WATCH_ROOTS=1` 可恢复旧行为：拒绝 `canonicalize(path).starts_with(canonical_root)` 之外的路径。
- 文件以 `OpenOptions::new().read(true).write(true)` 打开；烘焙时 `try_lock_exclusive`；不改变文件权限、不移动文件（除非 compaction 原子替换）。
- **进程级单实例锁**：启动时对 `<data_dir>/instance.lock` 取 `fs4` 排他锁；获取失败立即退出（exit code 17），
  防止两个服务进程在同一目录上双写 SQLite、重复挂 watcher、并行烘焙。
- 最大文件：默认 2 GiB（`max_pdf_bytes`），超出不索引。

### 13.3 容器

- 多阶段：`rust:1.100-bookworm` 构建 → `debian:bookworm-slim` 运行；pdfium 动态库随镜像打包（`libpdfium.so`）。
- 非 root（uid 10001）；`/data` 与 `/vault` 挂载；`/data` 需可写（SQLite + 锁文件），`/vault` 只需读写 PDF 文件。
- 健康检查 `GET /api/v1/health`。
- 配置全部经环境变量，无配置文件依赖（`inklayer.toml` 可选）。

### 13.4 隐私

- 无遥测、无外呼。渲染与索引全本地。
- 日志默认不记录笔迹内容与文件路径全文（路径仅记录 `doc_id` + basename，可配置 `log_paths=true`）。

---

## 14. 性能预算

### 14.1 前沿笔迹预测

Flutter 客户端在真实采样之后维护一个独立的、仅用于绘制的短尾迹：

- 输入只用最近 6 个真实 `PointerEvent`（`timeStamp` 微秒单调时钟）；
- 每轴使用常加速度 Kalman（状态 `[p,v,a]`，自适应过程噪声），处理可变采样间隔和设备抖动；
- 外环用归一化预测残差通过 PID 调整前导比例（限幅 0.72–1.25），收敛窗口只有几个采样；
- 以 Kalman 状态做 6–14 ms 外推，并对预测方向做 18° 曲率限幅；普通笔迹最多前导 10px，快速直线且高置信时自适应放宽到约 28ms / 22px；
- 预测尾迹按约 8ms（≥120Hz）的节奏在真实采样之间继续推进，避免“采样冻结 → 下一采样跳变”的闪移；帧间推进不参与 PID 学习；
- Android 原生 `InkOverlayView` 实验已移除：它无法复用 Flutter 的 Kalman/PID，导致两套预测、命中区和宽度不一致。当前所有平台统一走 Flutter PointerEvent + 唯一预测器。
- Kalman 位置方差映射为置信度，置信度低时预测尾迹自动变淡；
- 转角超过 50° 直接不预测，25°–50° 将时域和加速度权重减半；
- 低速、起笔前两个点、抬笔、橡皮、暂停 48 ms 后不预测；
- 预测点只进入 `PredictedInk` / `PagePainter`，**不进入** `ActiveInk.points`、live-stroke WS、CRDT、PDF 烘焙或撤销栈；
- 工具栏可关闭；关闭只影响半透明尾迹，已提交/同步笔迹不变。


| 指标 | 目标（p95） | 测量点 |
| --- | --- | --- |
| 本地笔迹渲染延迟（input → paint） | ≤ 8 ms | 客户端 `performance.mark` |
| 远端墨水可见（WS 发出 → 对端 paint） | ≤ 120 ms（LAN） | 客户端埋点 |
| UPDATE 应用到广播 | ≤ 25 ms | 服务端 metrics |
| 单次增量烘焙（≤50 笔新增，2 MB PDF） | ≤ 60 ms | `bake_duration_seconds` |
| 单次增量烘焙（100 MB PDF，≤50 笔） | ≤ 120 ms（不重解析时） | 同上 |
| 首次索引 100 MB PDF | ≤ 2.5 s（后台） | `index_duration_seconds` |
| 瓦片（缓存命中） | ≤ 5 ms | `tile_cache_hit` |
| 瓦片（冷渲染 512²） | ≤ 90 ms | `tile_render_seconds` |
| `/crop`（含等待烘焙） | ≤ 450 ms | `crop_duration_seconds` |
| 常驻内存（100 个活跃 10 MB 文档） | ≤ 1.2 GB | RSS |

优化开关：`bake.parse_cache_threshold_bytes = 67108864`；`render.threads`；`crdt.snapshot_every_updates = 100`。

---

## 15. 测试策略（Phase 2/3 落地）

| 层 | 内容 | 工具 |
| --- | --- | --- |
| 单元 | 坐标四向变换往返；xref 偏移；`/NM` 解析；签名判定表 | Rust `proptest` / Vitest |
| 黄金字节 | WS 帧、增量 PDF 字节流（`tests/fixtures/*.pdf.sha256`） | `insta` |
| PDF 兼容 | 增量写后 `lopdf` 重载、pdfium 重渲染、注释枚举；删除后 `/Annots` 无残留 | `pdfium-render` 集成测试 |
| 自愈 | 模拟外部覆盖（脚本清空 `/Annots` 后写回）→ 触发 reconcile → 注释数恢复 | 集成测试 |
| 自写抑制 | 烘焙后 2 s 内 watcher 事件数必须为 0 次重烘焙 | 集成测试 |
| CRDT | 双端离线并发编辑 → 双端 state vector 相等；乱序/重放幂等 | `yrs` 双文档 fuzz |
| 端到端 | 平板书写 → 磁盘 PDF 在 Obsidian 中显示 → 点击图床双链唤醒 | Playwright + Tauri driver |
| 性能 | 上述预算表 | `criterion` + 客户端 benchmark |

测试语料：`server/tests/fixtures/`（线性化 PDF、带 ObjStm+xref stream 的 PDF 1.7、CropBox 偏移页、四种 `/Rotate` 页、10 MB 与 100 MB 大文件、加密 PDF、损坏 xref PDF）。所有语料由脚本生成或来自公开域文档，不提交受版权保护的书籍。

---

## 16. Monorepo 结构（完整目标树）

```
Vessel PDF/
├─ ARCHITECTURE.md                     # 本文档（契约源）
├─ README.md                           # 项目说明 / 快速开始
├─ .editorconfig
├─ .gitignore
├─ rust-toolchain.toml                 # 固定 Rust 工具链
├─ package.json                        # pnpm workspace 根（脚本）
├─ pnpm-workspace.yaml
├─ tsconfig.base.json                  # 严格 TS 基线（strict, noUncheckedIndexedAccess）
│
├─ contracts/
│  ├─ protocol.json                    # 机器可读契约（帧/错误码/限额/矩阵/几何参数）
│  └─ README.md                        # 生成规则与漂移检查
│
├─ docs/
│  ├─ adr/
│  │  ├─ 0001-identity-anchoring.md
│  │  ├─ 0002-reconcile-not-replay.md
│  │  ├─ 0003-xref-stream-incremental-append.md
│  │  ├─ 0004-polygon-ap-compatibility.md
│  │  └─ 0005-stroke-crdt-schema.md
│  └─ diagrams/                        # 独立 mermaid 源（可选导出）
│
├─ server/                             # Phase 2
│  ├─ Cargo.toml
│  ├─ Dockerfile
│  ├─ migrations/
│  │  ├─ 0001_init.sql
│  │  └─ 0002_bake_txn.sql
│  ├─ src/
│  │  ├─ main.rs                       # 启动、配置、优雅关闭
│  │  ├─ lib.rs                        # 模块导出（供集成测试）
│  │  ├─ config.rs                     # 环境变量 / toml
│  │  ├─ error.rs                      # ApiError / WsError 映射
│  │  ├─ state.rs                      # AppState（DashMap / moka / pool）
│  │  ├─ doc_index.rs                  # 身份解析 / docs / pages / aliases
│  │  ├─ pdf_baker.rs                  # reconcile + 防抖 + bake_txn
│  │  ├─ watcher_guard.rs              # notify 订阅 + ExpectedWriteSignature / classify
│  │  ├─ sync_hub.rs                   # SyncHub：DocSlot 生命周期、广播、背压
│  │  ├─ render_pool.rs                # pdfium worker 池
│  │  ├─ api/
│  │  │  ├─ mod.rs                     # Router
│  │  │  ├─ health.rs
│  │  │  ├─ docs.rs                    # 列表/详情/manifest/flush/reindex/by-path
│  │  │  ├─ tiles.rs                   # 瓦片
│  │  │  └─ crop.rs                    # 裁剪 / ETag
│  │  ├─ ws/
│  │  │  ├─ mod.rs                     # upgrade + 会话循环
│  │  │  ├─ frame.rs                   # 帧编解码（黄金字节测试）
│  │  │  └─ protocol.rs                # HELLO/WELCOME/SYNC_* 结构体
│  │  ├─ crdt/
│  │  │  ├─ mod.rs
│  │  │  ├─ schema.rs                  # Y.Map 键名常量、笔画编解码
│  │  │  └─ snapshot.rs                # SQLite 快照/水合
│  │  ├─ pdf/
│  │  │  ├─ mod.rs
│  │  │  ├─ geometry.rs                # CropBox//Rotate、矩阵、page_box_sig
│  │  │  ├─ serializer.rs              # 最小 PDF 对象序列化 + CountingWriter
│  │  │  ├─ incremental.rs             # 增量追加（xref stream / 经典 xref）
│  │  │  ├─ appearance.rs              # /AP Form XObject + Polygon annot dict
│  │  │  ├─ ink_geom.rs                # 确定性轮廓（与服务端共享算法）
│  │  │  └─ compactor.rs               # 全量重写
│  │  └─ store/
│  │     ├─ mod.rs
│  │     ├─ baked.rs                   # baked_strokes 账本
│  │     └─ db.rs                      # sqlx pool + 迁移
│  ├─ tests/
│  │  ├─ wire_golden.rs
│  │  ├─ incremental_pdf.rs            # 增量写 + 重载 + 按 /NM 擦除
│  │  ├─ reconcile_selfheal.rs
│  │  └─ watcher_guard.rs
│
├─ client/                             # Phase 3
│  ├─ package.json
│  ├─ vite.config.ts
│  ├─ tsconfig.json                    # extends ../tsconfig.base.json
│  ├─ index.html
│  ├─ public/
│  │  ├─ manifest.webmanifest          # PWA 安装元数据
│  │  ├─ sw.js                         # 离线 shell 缓存
│  │  └─ icons/                        # 192/512 图标
│  ├─ src/
│  │  ├─ main.tsx
│  │  ├─ model.ts                      # 笔画模型 + UUIDv7 + 12B 点编码
│  │  ├─ engine/
│  │  │  ├─ coord/CoordTransformer.ts  # 铁律 1 唯一出口/入口
│  │  │  ├─ render/TriLayerCanvas.ts   # base/ink/ui 三层 OffscreenCanvas
│  │  │  ├─ render/InkRenderer.ts      # 确定性轮廓 + 批绘制
│  │  │  ├─ spatial/QuadTree.ts        # 命中测试 / 范围查询
│  │  │  ├─ spatial/SpatialTools.ts    # 橡皮 / 套索 / 移动 / 导出链接
│  │  │  ├─ gestures.ts                # 双指缩放/平移（旋转感知）
│  │  │  └─ InkSurface.ts              # 指针管线 / 掌压防误触 / undo
│  │  ├─ sync/SyncManager.ts           # WS + yjs + indexeddb + 重连
│  │  ├─ sync/StrokeStore.ts           # strokes/tombstones 视图
│  │  ├─ sync/frames.ts                # IK v1 编解码（与 contracts 对齐）
│  │  ├─ pdf/TileSource.ts             # manifest / 视口瓦片 + LRU
│  │  ├─ deeplink/DeepLinkRouter.ts    # vesselpdf:// + legacy + /open 解析
│  │  ├─ deeplink/ViewportFocusAnimator.ts
│  │  ├─ platform/tauri.ts             # 深链接 / 单实例桥
│  │  ├─ ui/App.tsx                    # 文档选择 / 工具栏 / 状态
│  │  ├─ styles.css
│  │  └─ **/*.test.ts                  # vitest（坐标 / 四叉树 / 空间 / 帧）
│  └─ src-tauri/                       # Phase 4
│     ├─ Cargo.toml
│     ├─ build.rs
│     ├─ tauri.conf.json
│     ├─ capabilities/default.json
│     ├─ icons/                        # 由 scripts/gen-icons.py 生成
│     └─ src/
│        ├─ main.rs
│        └─ lib.rs                     # 单实例 + deep-link 转发
│
├─ packages/
│  └─ protocol/                        # 由 contracts/protocol.json 生成的 TS 类型与常量
│     ├─ package.json
│     └─ src/index.ts
│
├─ scripts/
│  ├─ contracts-check.mjs              # 校验两侧常量与 contracts 一致
│  ├─ gen-fixtures.mjs                 # 生成测试 PDF 语料
│  └─ dev.ps1                          # 一键起服务端 + 客户端
│
└─ infra/
   ├─ docker-compose.yml               # 自部署编排（服务端 + 卷）
   └─ Caddyfile.example                # TLS 反代示例
```

**命名与分层规则**：

- Rust crate 名固定为 `inklayer-server`（`cargo test -p inklayer-server`）；TS 客户端包名固定为 `@inklayer/client`，共享契约包为 `@inklayer/protocol`。
- `server/src/pdf/` 是唯一允许拼接 PDF 字节的模块；其他模块只能调用其类型化 API。
- `client/src/engine/coord/` 是唯一允许 `clientX/clientY/devicePixelRatio` 的模块（ESLint 边界规则）。
- `contracts/protocol.json` 是唯一允许出现魔法数字的契约文件；两侧代码从它生成或引用常量。
- 每个 Phase 的产物必须可直接 `cargo test` / `pnpm test` 通过，不依赖未交付的后续 Phase（用桩或 feature flag 隔离）。

---

## 16.1 Flutter 原生客户端（Phase 5）

WebView 客户端（`client/`）保留为回退版本；Flutter 客户端（`client_flutter/`）不加载 WebView，
用平台原生输入/合成路径承载 PDF 与墨迹。

```
inkcore/                             # 共享 crate，不依赖 axum/sqlx/tokio
  src/model.rs                       # InkPoint/Tool/StrokeRecord/TextRecord/NM_PREFIX
  src/crdt/schema.rs                 # yrs schema v1（点编码、tombstone、文本）
client_flutter/
  rust/                              # inklayer-ffi（cdylib/staticlib）
    src/api/store.rs                 # opaque InkStore：本地操作返回 Yjs update
  lib/src/core/                      # 坐标、手势、轮廓、wire 编解码（Dart）
  lib/src/sync/                      # WebSocket 会话 + 本地状态文件
  lib/src/render/                    # 512px 瓦片、InkPageModel、PagePainter
  lib/src/viewer/                    # 视口/输入状态机、工具栏、页面栏
```

所有权边界：

- **CRDT**：Dart 不实现 Yjs；`InkStore` 用与服务端相同的 `yrs` 版本，HELLO 状态向量、
  `SYNC_STEP2` diff、`UPDATE` 和 tombstone 语义全部走 Rust。
- **PDF**：仍由服务端单写入者烘焙；Flutter 只拉瓦片和 manifest，不写本地 PDF。
- **坐标**：Dart `CoordTransformer` 是唯一 C/D/S 变换入口；FFI 只接收 canonical PDF 点。
- **离线**：本地 Yjs 全量状态按 `doc_id` 写入 app support 目录，关闭文档不删除；
  重连用 state-vector diff 合并，避免 Web 版关闭时销毁 IndexedDB 的行为。
- **渲染**：瓦片按 DPR 提升 z；已提交笔画缓存 `Path`，活动笔迹每帧重建轮廓；
  `CustomPaint` 必须 `ClipRect`，高缩放下不得覆盖工具栏。
- **发布**：Flutter app id `app.inklayer.flutter`，在核心 MVP 验收前不写入
  `releases/latest.json`，避免与 Tauri 0.2.1 通道混发。

## 17. Phase 交付映射

| Phase | 交付 | 验收（可执行） |
| --- | --- | --- |
| 1（本文） | `ARCHITECTURE.md` + 目录骨架 + `contracts/protocol.json` + ADR | `node scripts/contracts-check.mjs` 通过；文档内无占位符 |
| 2 | `server/` 全量代码、Dockerfile、compose、测试 | `cargo test` 全绿；集成测试验证增量写、`/NM` 擦除、自愈、自写抑制 |
| 3 | `client/` 引擎与 UI | `pnpm typecheck`（无 `any`）+ `pnpm test`；手动验收笔迹/橡皮/套索/离线 |
| 4 | Tauri 配置、单实例、深链接路由与动画 | 冷启动与热唤醒均定位正确；1.8 s 呼吸高亮 |

---

## 18. 决策索引

| ADR | 结论 |
| --- | --- |
| 0001 | `doc_id` 采用"基线哈希 + 内嵌 `/InkLayerDocId`"两段式锚定，解决增量写导致哈希漂移 |
| 0002 | Baker 采用 reconcile（期望态 ⇄ 磁盘态 ⇄ 账本）而非事件回放，天然自愈 |
| 0003 | 增量段优先 xref stream（含 `/Type /XRef`、`/W [1 8 2]`），经典 xref 仅用于老文件 |
| 0004 | `/Subtype /Polygon` 同时提供 `/AP` 与 `/Vertices`+`/IC`，覆盖 PDF.js 与其他阅读器 |
| 0005 | 笔画是不可变值；变换走 copy-on-write + 墓碑；z 序按 `(created, author, id)` 确定性排序 |

---

## 附录 A：HELLO 帧字节示例（锁定编解码实现）

示例：iOS 客户端、`client_build=0x0100`、`client_uuid=00..0f`、`doc_id=aa×32`、
`last_ack_server_seq=0`、空 state vector、`caps=0x03`（zstd + live-ink）、设备名 `"iPad"`。

**帧头（16 B）**

```
49 4b 01 01 00 00 00 00 00 00 00 44 00 00 00 00
│  │  │  │  └──┬──┘ └──┬──┘ └────┬────┘ └────┬────┘
│  │  │  │   flags   reserved  payload_len    seq
│  │  │  └─ type = 0x01 (HELLO)
│  │  └─ version = 0x01
│  └─ magic1 'K'
└─ magic0 'I'
```

**Payload（68 B）**

| 偏移 | 字节 | 字段 |
| --- | --- | --- |
| 0 | `00 01` | proto = 1 |
| 2 | `01 00` | client_build = 0x0100 |
| 4 | `00 01 02 03 04 05 06 07 08 09 0a 0b 0c 0d 0e 0f` | client_uuid |
| 20 | `aa` × 32 | doc_id |
| 52 | `00 00 00 00` | last_ack_server_seq |
| 56 | `00 00 00 00` | sv_len = 0 |
| 60 | `04` | device_kind = ios |
| 61 | `03` | caps = zstd \| liveInk |
| 62 | `00 04` | name_len = 4 |
| 64 | `69 50 61 64` | `"iPad"` |

黄金测试断言：`payload_len == 68`、`header[11] == 0x44`、解码后 `magic == 'IK'`、拒绝 `reserved != 0`、
拒绝 `payload_len > 8 MiB`、未知帧类型（`0x0E..=0x7F`）必须被跳过而不是报错。
