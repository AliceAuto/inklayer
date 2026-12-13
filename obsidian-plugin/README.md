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

## 功能

- 低频轮询文档元数据；`ink_rev` 变化时请求 Obsidian 重新加载当前 PDF。
- 在 PDF 视图标题栏添加发送按钮：
  - **移动端**：同时向 `android` 与 `ios` 目标发送打开请求；
  - **PC**：向 `pc` 目标发送。
- 通过 `POST /api/v1/control/open` 精确到当前 PDF 页码。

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
