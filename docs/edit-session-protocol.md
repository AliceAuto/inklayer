# 编辑会话协议（草案）

> 状态：**HTTP 部分已实现，完整 Wire/控制面仍在设计**。
> 当前已有 `POST /api/v1/docs/{id}/sessions`、heartbeat、`end?flush=1`；
> 快照缺失导入仍未实现；控制请求状态与 `/edit` 签名链接已落地。

## 1. 为什么要单独做编辑会话

当前实现已经有两层状态：

- `SyncHub.docs`：按 `doc_id` 的热缓存 `DocSlot`，包含 yrs `Doc`、`epoch`、`ink_rev`、订阅者；
- SQLite `crdt_snapshots`：按 `doc_id` 持久化的完整 CRDT state。

但没有明确的“这次编辑是谁、从什么时候开始、什么时候结束、结束时是否已经落盘”的协议。
结果：

- 控制面只能表达“打开某页”，不能表达“请求编辑并等待开始/结束”；
- 客户端断开后，只能等 3–10 秒防抖自然烘焙，没有确定性的结束确认；
- 缓存驱逐只看 WebSocket 订阅者，无法表达一个正在编辑但暂时离线的会话；
- PDF 烘焙是投影，不能从 PDF 反推所有层信息，必须依赖 CRDT 快照。

## 2. 术语

| 术语 | 含义 |
| --- | --- |
| 打开 / view | 客户端拿到 manifest、瓦片和只读快照，不产生写入 |
| 编辑 / edit | 客户端获得 `session_id`，可以发送 CRDT update |
| 会话 / session | 一个客户端对一份文档的一次编辑生命周期 |
| 快照 / snapshot | 按 `doc_id` 持久化的完整 CRDT state |
| 烘焙 / bake | 把 CRDT 投影成 PDF 注释，写回 PDF 文件 |
| `doc_id` | 内嵌在 `/Info /InkLayerDocId` 的稳定文档身份，跨移动/重命名/增量烘焙不变 |

## 3. 状态机

```text
                 EDIT_BEGIN
   [closed] ─────────────────▶ [granted]
                                  │ 首个本地 UPDATE
                                  ▼
                               [editing]
                                  │ EDIT_END / 断线超时 / 空闲超时
                                  ▼
                               [closing] ──flush+bake+snapshot──▶ [closed]
```

- `granted`：服务端已分配会话、返回 state vector，但还没有收到本地修改。
- `editing`：收到该会话的第一条成功 `UPDATE` 后进入；这才是“开始编辑”。
- `closing`：停止接受新 update，执行最终同步、flush、snapshot。
- `expired`：租约过期；按 closing 流程兜底。
- `invalidated`：文件被替换、`doc_id` 变化或权限撤销；客户端必须重新打开。
- 多客户端可以同时处于 `editing`。这是 CRDT 协作，不是互斥锁；会话不是“文档锁”。

## 4. 逻辑消息

### EDIT_BEGIN

```json
{
  "doc_id": "<64 hex>",
  "client_id": "device-...",
  "mode": "edit",
  "base_state_vector": "<base64, optional>"
}
```

响应：

```json
{
  "session_id": "uuidv7",
  "lease_ms": 45000,
  "doc_id": "<64 hex>",
  "epoch": 27,
  "ink_rev": 116,
  "state_vector": "<base64>"
}
```


### EDIT_HEARTBEAT

```json
{ "session_id": "uuidv7" }
```

服务端刷新租约。建议客户端每 10–15 秒一次；45 秒无心跳视为过期。

### EDIT_END

```json
{ "session_id": "uuidv7", "flush": true }
```

响应：

```json
{
  "session_id": "uuidv7",
  "ink_rev": 117,
  "epoch": 27,
  "flushed": true
}
```

`flush=true` 表示服务端已等待 bake 完成并把 CRDT snapshot 写入 SQLite；
客户端只有收到这个响应才能认为“结束编辑且已落盘”。

### 可选：EDIT_STATE 事件

服务端可向同一文档的其他会话广播 `editing/idle/ended` 状态（不含笔画内容），
用于 presence 或“另一台设备正在编辑”的提示。

## 5. 控制面请求编辑

现有 `POST /api/v1/control/open` 只表达“打开”：

```json
{ "doc_id": "...", "page": 3, "target": "android" }
```

建议扩展为可表达意图：

```json
{
  "request_id": "uuid",
  "doc_id": "...",
  "page": 3,
  "target": "android",
  "intent": "edit"
}
```

客户端收到后：

1. 打开文档；
2. 自动 `EDIT_BEGIN`；
3. 上报 `EDIT_STARTED`（含 `session_id`）；
4. 结束编辑时上报 `EDIT_ENDED`（含 `ink_rev`/`epoch`）。

请求方（Obsidian 插件/脚本）可以通过 `GET /api/v1/control/requests/{request_id}`
查询 `queued/delivered/opened/editing/ended/expired`，而不是只拿到“已投递”。

## 6. 非 PDF 数据与缓存

### 6.1 PDF 是投影，不是完整状态

烘焙后的 PDF 保存的是可见结果：注释 ID（`/NM`）、几何、颜色、外观流。
它**不完整保存**：

- tombstone（哪些笔画被擦除）；
- author、created、pressure/time 采样；
- 精确 tool/width 语义（可能只能从 `/AP` 推断）；
- 未来可能出现的层、分组、链接。

所以不能从 PDF 反推完整 CRDT。权威状态必须是 `crdt_snapshots`。

### 6.2 缓存命中

```text
EDIT_BEGIN(doc_id)
   │
   ├─ SyncHub.docs 命中 doc_id ──▶ hot，复用 DocSlot/state vector
   │
   ├─ 未命中，crdt_snapshots 有记录 ──▶ hydrate，复用 snapshot
   │
   └─ 都没有 ──▶ new（需要决定是否从 PDF 注释导入）
```

缓存键是 `doc_id`，不是路径；因此移动/重命名 PDF 仍然命中。路径通过
`doc_aliases` 维护。

- `snapshot_version` 每次成功保存快照递增；`state_vector` 用来做增量同步。
- `epoch` 只在外部内容变化时递增；增量烘焙不递增。
- 热对象驱逐条件应加入“无活跃会话、无订阅者、无 pending bake”。

### 6.3 快照缺失但 PDF 已有注释

这是最危险的恢复场景。建议策略：

- 默认返回 `SNAPSHOT_MISSING`，允许只读打开，不静默用空 CRDT 重新烘焙；
- 管理员显式执行 `POST /api/v1/docs/{id}/import-annotations`，按 `/NM` 导入为
  最小可编辑笔画（tool/width/color 使用合理默认值），并标记 `adopted=true`；
- 导入是有损的，必须在响应/日志中说明丢失了哪些元数据。

### 6.4 外部修改

- 外部保存改变内容 → `epoch += 1`，保留 CRDT，reconcile 重新补齐被外部工具丢掉的注释；
- 文件被替换成不同 `doc_id` → 旧会话 `invalidated`，旧快照保留用于恢复；
- 文件移动/重命名 → `doc_id` 不变，更新 alias，热缓存命中。

## 7. 与当前代码的对应关系

| 能力 | 当前状态 |
| --- | --- |
| `doc_id` 稳定身份 | 已实现（`/Info /InkLayerDocId`） |
| 热缓存 `DocSlot` | 已实现（`SyncHub.docs`） |
| CRDT snapshot | 已实现（`crdt_snapshots`，烘焙后保存） |
| 外部修改 reconcile | 已实现（`epoch` + watcher） |
| 显式 session begin/end | 已实现（HTTP，`flush` 后返回） |
| 会话租约/心跳/过期 | 已实现（45 s TTL，过期后台 flush） |
| 控制请求状态查询 | 已实现（queued/delivered/opened/editing/ended） |
| 快照缺失导入策略 | **未实现** |

## 8. 兼容与落地顺序

1. ✅ HTTP session API（不改 Wire Protocol），客户端打开文档后调用；
2. ✅ `EDIT_END(flush=true)` 复用 `hub.flush` + snapshot；
3. ✅ 控制面 `request_id` 状态查询与客户端上报；
4. 再评估是否把 session 帧并入 `inklayer.v1`，需要协议版本号与旧客户端降级；
5. 最后做快照缺失导入与 sidecar 导出。

## 9. 测试清单

- 两个客户端同时编辑同一文档，各自 begin/end，CRDT 收敛；
- 编辑中断线，租约过期后自动 flush，快照可恢复；
- 热缓存命中 vs SQLite hydrate vs 全新对象；
- 外部修改后 `epoch` 变化、注释 reconcile、会话不丢；
- 文件移动后 `doc_id` 命中；
- 快照缺失但 PDF 有注释时的只读/导入策略；
- `EDIT_END(flush=true)` 返回前 snapshot 已落盘。
## 10. URI 入口：像 `onenote://`，但不是会话协议本身

`onenote://...` 这类自定义 scheme 解决的是**操作系统/浏览器把用户带到哪个应用、哪个页面**。
它适合做“打开/请求编辑”的入口，但不能替代 begin/end/lease 会话协议。

建议同时提供三种入口：

```text
vesselpdf://open?doc=<64hex>&page=3&rect=x,y,w,h
vesselpdf://edit?doc=<64hex>&page=3&target=android
vesselpdf://edit?doc=<64hex>&page=3&target=android&server=https%3A%2F%2Fhost&exp=...&sig=...
https://<server>/edit?...&sig=...
```

- `vesselpdf://open`：由本机 **link resolver** 处理，可以打开本地客户端，也可以转发到另一台设备；
- `vesselpdf://edit`：同上，但目标是进入 `EDIT_BEGIN` 的编辑端；
- `https://.../open`：服务端侧 resolver，适合浏览器、其他设备或没有注册自定义 scheme 的环境。

### 链接是逻辑入口，HTTP 可以被封装

“本地链接”不等于“只能打开本地编辑器”。更准确地说：

```text
vesselpdf://edit?doc=<id>&page=3&target=android
        │
        ▼
  本机 link resolver
        ├─ target=local / 省略  → 打开本机客户端
        ├─ target=pc/android/ios → 本机 resolver 调服务端 control API
        └─ target=device-xxxx    → 局域网直连或服务端 relay
```

当前客户端已实现这条转发：`vesselpdf://open|edit?...&target=android` 在本机解析后，
如果 target 不是 local，就调用 `POST /api/v1/control/open`（携带 intent），
由服务端控制面投递到目标设备；目标设备再打开文档并自动 `EDIT_BEGIN`。

用户看到的是一个本地 link；resolver 内部可以走 HTTP/WebSocket 到服务端，再由服务端唤醒
另一台设备。HTTP 是链接解析的实现细节，不是链接协议本身。

约束：

- 链接里只放 `doc_id`、页码、目标、意图；**不放 token**；
- resolver 使用本机已保存的凭证访问服务端；
- 目标离线时由服务端队列暂存，客户端上线后投递；
- `https://<server>/edit?...` 是同一逻辑请求的服务端 resolver 变体，适合跨网络分享。

跨设备有两种等价形式：

- 已安装客户端：`vesselpdf://edit?...&target=android&server=<origin>&exp=...&sig=...`，
  本机 resolver 访问该服务端的 `/edit` 验签入口；
- 没有客户端/浏览器：`https://<server>/edit?...&sig=...`，服务端直接验签并投递。

两者是同一个逻辑请求，HTTPS 只是没有自定义 scheme 注册时的 fallback。签名链接不包含
token；本机 resolver 也不会把本地 token 发给链接里的陌生 origin。

原始调用方仍可直接使用：

```http
POST /api/v1/control/open
{ "doc_id": "...", "page": 3, "target": "android", "intent": "edit" }
```

### 兼容策略

- 生成的新链接统一使用 `vesselpdf://`；
- 客户端同时接受历史 `inklayer://`，避免已复制到 Obsidian/笔记里的旧链接失效；
- Windows 安装包、Android intent-filter、iOS URL Types 同时注册两个 scheme；
- 服务端继续提供 `webRoute: /open` 作为浏览器 fallback。
## 11. 本地链接与远程/云链接

OneNote 的链接模型可以借鉴：本地用 `onenote://`，云端用 HTTPS；Vessel PDF 也应同时支持：

| 场景 | 链接形式 | 解析方 |
| --- | --- | --- |
| 本机已安装客户端 | `vesselpdf://open?doc=...&page=3` | 操作系统 → 本地客户端 |
| 笔记/浏览器/远程分享 | `https://<server>/open?doc=...&page=3` | 服务端 landing page |
| 远程请求另一台设备编辑 | `https://<server>/edit?doc=...&page=3&target=android` | 服务端控制面 |
| 旧笔记兼容 | `inklayer://open?...` | 客户端兼容解析 |

### HTTPS landing 的职责

`GET /open` 不应该只返回 302 到自定义 scheme（很多浏览器会拦截），而应：

1. 校验 `doc/page/rect`；
2. 尝试唤起 `vesselpdf://`；
3. 失败时显示“已安装客户端 / 下载客户端 / 复制链接”的 fallback 页面；
4. 不返回 PDF 内容，不要求 token 才能显示落地页。

### 远程编辑链接的认证

`GET /edit` 会触发控制面请求，不能只靠一个可猜测的 `doc_id`。当前实现：

```http
POST /api/v1/control/links
{ "doc_id": "...", "page": 3, "target": "android", "intent": "edit", "ttl_seconds": 3600 }
```

返回：

```json
{ "path": "/edit?doc=...&page=3&target=android&intent=edit&exp=...&sig=...", "expires_at": 176... }
```

- 签名由本机 `INKLAYER_TOKEN` 派生，绑定 `doc/page/target/intent/exp`；
- 默认 1 小时，最长 24 小时；
- 链接只触发控制面，不包含 PDF 内容，也不包含 token；
- 点击者不需要安装客户端；服务端直接投递到目标设备；
- 轮换 token 会让所有未过期链接失效。

生成链接：

```bash
INKLAYER_TOKEN=<token> node scripts/create-edit-link.mjs   --doc <64hex> --page 3 --target android --intent edit
# vesselpdf://edit?...&server=...&sig=...
# https://<server>/edit?...&sig=...
```

### 当前实现状态

- 已支持 `vesselpdf://` 规范 scheme，并兼容旧 `inklayer://`；
- 已实现 `GET /open` landing（尝试唤起客户端并提供下载 fallback）；
- 已实现控制请求状态：`GET /api/v1/control/requests/{id}` 与目标端
  `POST /api/v1/control/requests/{id}/status`；
- 已实现 `intent=view` 只读模式、重复链接去重与 `/edit` 短签名链接。

这三项是下一阶段的集成工作，不应塞进 CRDT 或编辑会话状态机里。


