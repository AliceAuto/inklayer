# Vessel PDF PDF Sync（Obsidian 插件）

让 Obsidian 内置 PDF 视图在 Vessel PDF 增量烘焙后自动刷新，并把当前 PDF 的当前页码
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

## 注意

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
