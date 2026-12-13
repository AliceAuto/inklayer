# Security Policy

## Supported versions

| Version | Supported |
| --- | --- |
| 0.4.x（当前 Flutter 客户端） | ✅ |
| 0.2.x（Tauri 回退客户端） | 仅严重问题 |
| 更早版本 | ❌ |

服务端与客户端应尽量保持同一发布周期。

## 报告漏洞

**不要开公开 issue 描述漏洞细节。**

请使用 GitHub 仓库的 **Security → Report a vulnerability**（Private vulnerability
reporting）提交。如果该入口不可用，请先开一个不含技术细节的 issue，请求维护者提供
私下沟通方式。

报告中请包含：

- 受影响版本与服务端/客户端平台；
- 复现步骤或 PoC（请勿包含真实 token、用户 PDF 或个人信息）；
- 影响评估：未授权访问、数据损坏、代码执行、拒绝服务等；
- 你希望的披露时间（如有）。

## 响应流程

1. 维护者在 7 天内确认收到并给出初步评估；
2. 双方协调修复与验证；
3. 修复发布后，在 GitHub Security Advisory 中披露，并在 CHANGELOG 中注明。

## 范围

### 在范围内

- 认证绕过、token 比较/时序问题；
- 路径穿越、越权读取任意可读文件（`by-path` 的预期行为见
  [docs/security-model.md](docs/security-model.md)）；
- PDF 增量写入导致文件损坏、注释注入或解析崩溃；
- WebSocket/HTTP 的未授权访问、请求走私、内存耗尽；
- 客户端 token 泄漏、深链注入、越界读写；
- 依赖中的已知高危漏洞（请附 CVE 与影响路径）。

### 通常不在范围内

- 需要物理接触设备或已获得 root/管理员权限；
- 仅影响过期版本且已在最新版修复；
- Windows 未签名安装包的 SmartScreen 提示（已知限制）；
- 默认开发 token `dev-token-change-me` 被用于生产（部署配置问题，见文档警告）；
- 自托管方把无 TLS 的端口直接暴露到公网。

## 安全部署

请阅读 [docs/security-model.md](docs/security-model.md) 的部署检查清单。最低要求：

- 设置强随机 `INKLAYER_TOKEN`；
- 公网访问使用 HTTPS/WSS；
- 限制可读 PDF 范围；
- 保护 `data/` 与 PDF 目录的文件系统权限；
- 不从不可信来源下载客户端或 pdfium。
