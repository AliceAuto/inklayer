# Vessel PDF 文档

本目录面向使用者、部署者和贡献者。架构契约（Wire Protocol、坐标、CRDT schema、
并发与故障恢复）仍在仓库根目录的 [ARCHITECTURE.md](../ARCHITECTURE.md)。

## 使用

| 文档 | 适合谁 | 内容 |
| --- | --- | --- |
| [engine.md](engine.md) | 集成者 / 二次开发 | 引擎边界、HTTP/WS/深链集成面、参考实现 |
| [handnote-parity.md](handnote-parity.md) | 产品规划 | 与 HandNote 的功能对照、架构差距和分阶段路线 |
| [edit-session-protocol.md](edit-session-protocol.md) | 集成者 / 协议设计 | 编辑会话 begin/end、租约、缓存与快照策略（草案） |
| [getting-started.md](getting-started.md) | 第一次使用 | Docker 启动、放置 PDF、连接客户端、第一条笔迹 |
| [configuration.md](configuration.md) | 运维 / 部署 | 全部服务端环境变量、客户端构建参数 |
| [self-hosting.md](self-hosting.md) | 自托管用户 | TLS 反代、备份、升级、更新通道、运行边界 |
| [backup-restore.md](backup-restore.md) | 运维 / 自托管 | 停止/flush、备份、校验、恢复演练 |
| [security-model.md](security-model.md) | 所有部署者 | 威胁模型、认证边界、加固清单 |
| [troubleshooting.md](troubleshooting.md) | 遇到问题的人 | 连接、渲染、文本、构建与同步故障 |
| [handwriting-acceptance.md](handwriting-acceptance.md) | 真机验收 | 手写质量、掌压、保存与性能清单 |
| [performance.md](performance.md) | 性能 / 大文档 | 500 页压测、渲染缓存与客户端渲染优化 |

## 开发

| 文档 | 内容 |
| --- | --- |
| [client-builds.md](client-builds.md) | Windows / Android / iOS 构建、签名、FFI 重生成、发版 |
| [../CONTRIBUTING.md](../CONTRIBUTING.md) | 开发环境、提交规范、PR 要求 |
| [../ARCHITECTURE.md](../ARCHITECTURE.md) | 系统拓扑、协议、并发模型、恢复矩阵 |
| [adr/](adr/) | 架构决策记录 |
| [../contracts/protocol.json](../contracts/protocol.json) | 机器可读协议契约 |

## 约定

- 文档中的命令以仓库根目录为工作目录，除非另有说明。
- `INKLAYER_TOKEN` 等敏感值只放在本机 `.env` 或环境变量中，不写进仓库。
- 版本号以 `client_flutter/pubspec.yaml` 为准；`npm run check:version` 会检查
  README、客户端内版本和发布清单是否一致。
