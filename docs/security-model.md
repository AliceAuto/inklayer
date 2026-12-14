# 安全模型

Vessel PDF 是单用户/小团队的自托管工具，不是多租户 SaaS。理解它的认证边界比堆砌
安全功能更重要。

## 信任边界

```text
[浏览器/客户端] --Bearer Token--> [反向代理] --> [inklayer-server] --> [本地 PDF / data]
```

- **服务端信任持有 token 的任何人。** 没有用户、角色或按文档 ACL。
- **PDF 不以加密形式存储。** 文件系统权限就是主要访问控制。
- **没有端到端加密。** 服务端需要读取 PDF 才能烘焙注释与渲染瓦片。
- **没有云依赖。** 除你配置的反代/更新源外，服务端不向外部服务发送数据。

## 认证

- 所有 `/api/v1/*` 端点（除 `/health` 和 CORS 预检）都要求
  `Authorization: Bearer <INKLAYER_TOKEN>`。
- Token 使用常量时间比较；未设置时服务端使用不安全的开发 token 并记录警告。
- 为兼容无法设置请求头的图片/下载场景，也接受 `?token=` 查询参数。
  **这会进入反代访问日志**；生产环境应避免使用，或在反代层过滤查询串。
- 修改 token 后，所有客户端需要重新连接；已建立的 WebSocket 不会被立即断开，
  但重连时会失败。

## 文件系统边界

`by-path` 允许按绝对路径打开服务端进程可读的 PDF，方便 Obsidian 附件目录等场景。
这意味着：

- 持有 token 的人可以请求服务端有权限读取的任意 PDF；
- 多人共用服务端时，应设置 `INKLAYER_RESTRICT_TO_WATCH_ROOTS=1`，把可访问范围限制在
  `INKLAYER_WATCH_ROOTS` 内；
- 更严格的做法是把服务端放进容器/独立用户，只挂载目标 PDF 目录。

服务端不会执行 PDF 中的 JavaScript，但 PDF 解析本身仍可能有历史漏洞；
不要对不可信来源的 PDF 开放服务。

## 传输

- 公网/跨网访问必须使用 HTTPS/WSS；Android release 默认拒绝明文 HTTP。
- 反代需要正确转发 WebSocket Upgrade。
- 不要把 `INKLAYER_BIND` 直接暴露到公网而不加 TLS。

## PDF 签名

默认拒绝对已签名 PDF 做增量写入。设置 `INKLAYER_ALLOW_SIGNED_PDF=true`
会允许写入，但增量保存会使原有数字签名失效。这是有意的安全取舍。

## 签名编辑链接

`POST /api/v1/control/links` 生成的 `/edit?...&sig=...` 是一个短时效能力链接：

- 签名由 `INKLAYER_TOKEN` 派生，绑定文档、页码、目标、意图和过期时间；
- 默认 1 小时，最长 24 小时；
- 链接只触发控制面请求，不包含 PDF 内容，也不包含 token；
- 点击者无需安装客户端；
- 轮换 token 会让所有未过期链接失效；
- 把链接发到不可信渠道等于把“请求某设备打开某文档”的权限暂时交出去。

## 更新与二进制

- 自托管更新清单包含 SHA-256，但不提供密码学签名。
- Windows 安装包未做代码签名，SmartScreen 可能提示未知发布者。
- 只从你信任的 GitHub Release 或自己的 `INKLAYER_RELEASES_DIR` 获取二进制。
- 发布脚本不会把 keystore、token 或 `.env` 打进仓库；请自行保护签名材料。

## 本地客户端

- Token 存放在系统安全存储（Flutter `flutter_secure_storage`）中，服务端地址在
  `SharedPreferences`。
- 预测遥测默认关闭；开启后只写入本机 JSONL，不上传。详见 README 的“预测遥测”章节。
- `vesselpdf://` / `inklayer://` 深链只携带文档 ID/页码/矩形，不携带 token。

## 部署检查清单

- [ ] `INKLAYER_TOKEN` 是 32 字节以上的随机值，未使用默认值。
- [ ] 公网访问经 HTTPS/WSS 反代，WebSocket Upgrade 已配置。
- [ ] `data/` 与 PDF 目录权限仅授予服务端用户。
- [ ] 多人环境设置 `INKLAYER_RESTRICT_TO_WATCH_ROOTS=1`。
- [ ] 反代日志不记录 token/查询串。
- [ ] 备份 `vault/` 与 `data/`，并定期验证恢复。
- [ ] 不使用 `INKLAYER_ALLOW_SIGNED_PDF=true`，除非明确接受签名失效。
- [ ] 客户端从可信来源安装，并核对 Release 中的 SHA-256。

## 报告漏洞

请使用 GitHub 仓库的 **Security → Report a vulnerability** 私下报告，不要开公开 issue。
如果私密报告不可用，先开一个不含细节的 issue 请求维护者联系方式。
我们会在确认后评估影响并协调修复与披露时间。
