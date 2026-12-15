# Vessel PDF Sync（Obsidian 集成示例）

这是一个**参考集成示例**，不是引擎运行的必要组件，也不是唯一支持的阅读器形态。
它让 Obsidian 内置 PDF 视图在 Vessel PDF 增量烘焙后自动刷新，并把当前 PDF 的当前页码
发送到在线的 PC / 移动端继续编辑。

> 状态：实验性。逻辑已实现，但尚未在所有 Obsidian 版本与平台上完成完整验收。
> 遇到问题时请附 Obsidian 版本、插件版本与脱敏日志。

## 安装

1. 把 `obsidian-plugin/` 复制到：

   ```text
   <vault>/.obsidian/plugins/inklayer-pdf-sync/
   ```

   > 目录名与 manifest `id` 保留 `inklayer-pdf-sync`，以兼容已有安装和升级。

2. 在 Obsidian → 设置 → 第三方插件 中启用 **Vessel PDF Sync**。
3. 打开插件设置，填写：
   - **Server URL**：例如 `http://127.0.0.1:7801`
   - **Token**：与服务端 `INKLAYER_TOKEN` 一致
   - **Poll seconds**：默认 2 秒
   - **Refresh mode**：自动 / 手动

## 插件在资源绑定中的定位

本地 PDF 是**宿主资源**：它保存页面和烘焙后的外观，但不能保存可编辑的笔迹历史。
真正的可编辑笔迹状态在服务端的 `crdt_snapshots` 里，以 `doc_id` 为键。

逻辑分层是：

1. 资源宿主层：本地 PDF；
2. 绑定 / 适配层：本插件（path → doc_id、历史、覆盖编辑、写回）；
3. 服务端编辑资源层：`crdt_snapshots`、PDF Baker、渲染、控制面；
4. 编辑客户端层：Android | PC。

插件物理上跑在 Obsidian（PC）里，但逻辑上是第 2 层，不是 Android/PC 的同级客户端。

因此插件的目标角色不是单纯的“PDF 刷新器”，而是**本地资源与服务端资源的绑定管理器**：

1. 用 `path → /api/v1/docs/by-path → doc_id` 建立绑定；
2. 用 `doc_id` 从服务端拉取笔迹历史 / CRDT 状态；
3. 把笔迹覆盖到 Obsidian 的 PDF 页面上进行编辑；
4. 把变更写回服务端；服务端烘焙 PDF 后，再刷新本地视图。

Android 与 PC 是同一类编辑客户端，可二选一或并存；插件不是替代品，而是 Obsidian
侧的绑定/历史/编辑适配器。

当前实现边界：

- ✅ `by-path` 解析 `doc_id`；
- ✅ 轮询 `ink_rev` 并刷新内置 PDF；
- ✅ `control/open` 唤起 Android / PC；
- ✅ 托管副本上传 / 下载命令；
- ○ 完整笔画历史拉取（现有 `/strokes` 只有元数据）；
- ○ Obsidian 内覆盖渲染与笔迹编辑；
- ○ 自动目录同步与冲突处理。

## 上传-烘焙-回传模式（基础自动同步已实现）

如果服务端无法直接访问 vault 路径，插件应采用“托管副本”模式：

1. 扫描目录，把 PDF 上传到服务端；
2. 服务端保存副本并返回 `doc_id`；
3. 编辑通过 CRDT 写服务端，服务端烘焙副本；
4. 插件检测 `ink_rev` 变化，下载烘焙后的 PDF；
5. 写临时文件后原子替换本地 PDF，并记录 `path ↔ doc_id ↔ last_ink_rev/hash`，
   防止回传文件被再次当成“新文件”上传。

当前已实现：

- ✅ 命令 `上传当前 PDF 到 Vessel PDF 托管副本`（`POST /api/v1/docs/import`）；
- ✅ 命令 `下载服务端烘焙后的 PDF 并替换本地`（`GET /api/v1/docs/{id}/download`）；
- ✅ 设置中的 `自动同步 PDF`：监听 vault 中新建/修改的 PDF 自动上传；`ink_rev` 变化时
  自动下载并替换本地；
- ✅ 本地绑定记录 `path → doc_id → ink_rev → localHash`；
- ✅ 桌面端 >8 MB 文件走 Node `fs` 流式分块上传，不再整文件进内存；
- ✅ 回传循环抑制：写入前更新 `localHash` 并加 10 秒写保护，`modify` 事件命中同一 hash 时跳过；
- ✅ 已绑定文件在本地被外部修改时跳过自动上传并提示，避免覆盖服务端笔迹。

仍未实现：

- ○ 自动上传发生冲突后的解决 UI（本地覆盖服务端 / 服务端覆盖本地 / 新建副本）；
- ○ 大文件分块上传/断点续传；
- ○ 多设备同时替换同一本地文件时的锁；
- ○ 完整笔画历史拉取与 Obsidian 内覆盖编辑。

## 上传由谁触发

服务端不能隔着网络直接读 Obsidian 的本地目录，所以“上传”必须由**本地进程**执行。
插件就是 Obsidian 里的那个本地执行器。常见触发源：

1. **文件监听**：开启 `自动同步 PDF` 后，vault 中新增/修改 PDF，插件计算 hash 后
   `POST /api/v1/docs/import`；
2. **用户命令**：命令面板/ribbon 手动“上传当前 PDF”；
3. **服务端指令**：插件连控制面 WebSocket，服务端下发 `sync`/`refresh` 指令，
   插件收到后检查本地文件并上传或下载；
4. **外部 CLI/daemon**：不装插件时，用独立同步进程做同样的事。

无论哪种方式，实际文件 I/O 都发生在本地：

```text
本地文件事件 / 用户命令 / 服务端 control 指令
                    │
                    ▼
        Obsidian 插件（本地执行器）
        read file → POST /import
        GET /download → 临时文件 → 原子替换
                    │
                    ▼
              Vessel PDF 服务端
```

如果完全没有插件、CLI 或 daemon，就没有东西能读取本地文件并发出上传请求；
服务端只能通过共享路径模式直接读文件。

## 功能

- 低频轮询文档元数据；`ink_rev` 变化时请求 Obsidian 重新加载当前 PDF。
- 在 PDF 视图标题栏添加发送按钮：
  - **移动端**：同时向 `android` 与 `ios` 目标发送打开请求；
  - **PC**：向 `pc` 目标发送。
- 通过 `POST /api/v1/control/open` 精确到当前 PDF 页码。

## 关于 `![[...]]` 嵌入

`![[paper.pdf]]`（以及 `![[paper.pdf#page=3]]`）是 **Obsidian 自带的 PDF 嵌入**，
不是本插件注册的语法。即使不安装本插件，Obsidian 也会用内置 PDF 视图渲染本地文件。

本插件当前做的是：

- 轮询 `ink_rev`，让内置 PDF 视图重新读取磁盘上的 PDF，从而看到最新烘焙笔迹；
- 在 PDF 视图标题栏提供“发送到移动端 / PC”的唤起按钮；
- 不把 PDF 转成图片，也不替代 Obsidian 的 PDF 查看器。

如果目标是“在笔记里直接看到服务端当前渲染结果”，有两种不同产品形态：

1. **本地 PDF + 自动刷新（当前）**：`![[paper.pdf]]` 仍由 Obsidian 渲染，插件只负责重载。
   保留 PDF 的缩放、选中、链接等交互，但要求服务端与 Obsidian 能访问同一份文件。
2. **服务端渲染图片嵌入（未实现）**：把嵌入替换为 `/crop?ink=1` 返回的页面 PNG，
   按 `ink_rev` 自动刷新。适合移动端和不想暴露本地 PDF 的场景，但会失去 PDF 交互。
   实现时需要处理 `internal-embed` 的版本差异、带 token 拉取图片（`requestUrl` + Blob URL）
   以及 `#page=` 页码解析；更稳妥的入口是显式 `vessel-pdf` 代码块。

## 它只是控制面的一个适配器

没有这个插件也能工作。插件只是把 Obsidian 的“当前 PDF 路径 + 当前页码”翻译成服务端请求。
裸协议可以直接做同样的事：

```bash
# 按路径解析 doc_id，再请求目标设备打开第 3 页
INKLAYER_TOKEN=<token> node scripts/open-remote.mjs   --link "notes/paper.pdf#page=3" --target android
```

或者直接调用：

```http
GET /api/v1/docs/by-path?path=<服务端可读的绝对路径>
POST /api/v1/control/open   { "doc_id": "...", "page": 3, "target": "android" }
```

插件额外提供的只有：Obsidian PDF 视图按钮、当前页码读取、以及 `ink_rev` 变化后的
PDF 视图刷新。它不参与 CRDT 同步，也不写入 PDF。

## 控制面与资源面

插件只负责两件事：让 Obsidian 重新读取本地 PDF，以及向服务端发送“打开这个文档的第 N 页”
控制请求。它**不传输 PDF**。

- 服务端可以和 Obsidian 不在同一台机器；
- 但服务端必须能读取该 PDF 的路径（本机、NAS 或共享挂载均可），否则
  `GET /api/v1/docs/by-path` 无法解析 `doc_id`；
- 如果 PDF 只在 Obsidian 所在机器、服务端无法访问，需要先让两边共享同一目录。


- 插件只访问你配置的 Vessel PDF 服务端；token 保存在 Obsidian 插件数据中。
- 服务端离线时插件会退避重试，不影响 PDF 阅读。
- 远程设备必须已经安装 Vessel PDF 客户端并连接到同一服务端。
- 这不是 Obsidian 官方插件，也不在社区插件市场中。

## 开发

插件是纯 JavaScript，无构建步骤：

```bash
# 语法检查
node --check obsidian-plugin/main.js
```

修改后复制到 vault 的插件目录，重载 Obsidian 或重启插件。
