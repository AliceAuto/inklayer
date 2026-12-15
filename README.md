# Vessel PDF

**Local-first、可自部署的 PDF 手写与批注引擎。**
仓库提供 Flutter 原生客户端、Obsidian 集成示例和自托管服务端。
PDF 始终留在你的存储上；手写笔迹由引擎以增量保存的方式烘焙成原生 PDF 注释，
Obsidian（PDF.js）、Acrobat、Preview 无需插件即可查看带笔锋的批注。

[![verify](https://github.com/AliceAuto/vessel-pdf/actions/workflows/verify.yml/badge.svg?branch=main)](https://github.com/AliceAuto/vessel-pdf/actions/workflows/verify.yml)
[![license](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE)
[![release](https://img.shields.io/github/v/release/AliceAuto/vessel-pdf?display_name=tag&sort=semver)](https://github.com/AliceAuto/vessel-pdf/releases/latest)
![platforms](https://img.shields.io/badge/platforms-Windows%20%7C%20Android-informational)

> Vessel PDF is an open-source, self-hostable, local-first PDF handwriting and
> bidirectional-linking platform. Your PDFs never leave your disk, and every
> stroke is baked into native PDF annotations that any reader can display.

> **命名说明**：产品名是 **Vessel PDF**。为兼容已经烘焙的 PDF、既有客户端、
> Android applicationId、深链和更新通道，内部仍保留历史 `inklayer` 前缀：
> `/NM inklayer_v1_*`、`InkLayerDocId`/`InkLayerRev`、`inklayer.v1`、
> `app.inklayer.flutter` 与 Rust crate 名。它们不是用户可见品牌。
> 深链的规范 scheme 是 `vesselpdf://`，`inklayer://` 仅作为旧链接兼容。

---

## 为什么做这个项目

- **不把 PDF 交给云**：文件留在 Obsidian 附件目录、NAS 或任意可访问目录，引擎只做索引与增量写入。
- **不是“截图式批注”**：每一笔是原生 `/Polygon` 注释 + `/AP` 外观流，支持按 ID 擦除、可打印、可检索。
- **不是单机玩具**：yrs/yjs CRDT 实时同步，断网可写，重连自动收敛；桌面与平板可同时写。
- **没有账号体系**：一个自托管服务端 + Bearer Token，局域网或反代即可用。
- **原生客户端**：Flutter + Rust，不经过 WebView；Windows / Android 已可用。

## 功能

| 能力 | 说明 |
| --- | --- |
| 压感书写 | 钢笔 / 荧光笔 / 马克笔，硬件压感、掌压防误触、笔优先模式 |
| 原生 PDF 批注 | 增量追加 `/Polygon` + `/AP`，`/NM = inklayer_v1_<uuidv7>`；文本为 `/FreeText` |
| 实时协作 | yjs/yrs CRDT，WebSocket 二进制协议，离线状态按文档持久化 |
| 多端同步 | Windows / Android 原生客户端；Obsidian 插件按页唤起 |
| 文本 | 点击空白插入、点击已有文本编辑，可撤销，进入 CRDT 并烘焙进 PDF |
| 低延迟 | 常加速度 Kalman 预测 + PID 前导控制 + 曲率限幅 + 端侧自校准 |
| 按需渲染 | 512px WebP 瓦片、透明 PNG/WebP 裁剪，不下载整本 PDF |
| 书写状态 | 文档栏显示“保存中/已保存”，页面缩略图快速跳页 |
| 套索选择 | 闭合区域选笔迹，删除/取消，进入撤销栈 |
| 部分擦除 | 橡皮切断长笔画，保留两侧片段，可撤销 |
| 压感 | 柔和/线性/硬朗三档 + 0.5–2.0× 力度（默认 1.35×），时间归一化自适应滤波，原生/Flutter/PDF 烘焙同一曲线 |
| 原生湿墨 | Android 实验开关：平台 Canvas 直接绘制活动笔迹，抬笔回填 CRDT |
| PC 湿墨 | Windows 走 Flutter active painter，按下即逐点重绘，抬笔才提交 CRDT |
| 多 vault | 服务端注册 vault，`vault_docs` 绑定逻辑相对路径，多插件上传同名文件互不覆盖 |
| 资源目录树 | 文档库按 `vault_path` 组织文件夹；该路径始终是宿主 vault 的相对路径镜像 |
| 多用户 | `users` + bearer token，每用户独立 vault/doc 空间；文档、瓦片、控制面均按用户隔离 |
| 离线笔迹包 | `<pdf>.vessel.json` 保存 Yjs 状态 + 笔迹点，可离线读取并合并回服务端 |
| 形状笔 | 识别直线/箭头/矩形/椭圆/三角形并规整为普通笔迹 |
| 激光笔 | 临时光晕轨迹，自动淡出，不写入 PDF |
| 套索变换 | 移动、复制、缩放、旋转、改色、删除 |
| 页面导出 | 当前页 PNG（含笔迹）与 SVG（底图+矢量笔迹） |
| 托管副本 | 服务端 import/download；Obsidian 自动上传、回传替换与循环抑制；多端冲突按修改时间较新者覆盖 |
| 跨设备唤起 | `vesselpdf://open|edit?...&target=android`、`/open` HTTPS landing 或短时效 `/edit` 签名链接，精确到 PDF 页码 |
| 自托管更新 | 服务端扫描版本通道，客户端内更新横幅；也提供 GitHub Releases |
| 可审计 | 架构契约、Wire Protocol、ADR、故障恢复矩阵全部在仓库内 |

## 架构

```mermaid
flowchart LR
  subgraph Device["你的设备"]
    PDF[(PDF 文件<br/>Obsidian vault / 任意目录)]
    READER[PDF.js / Acrobat / Preview]
  end

  subgraph Server["自托管 Rust 服务端"]
    IDX[文档索引<br/>owner / vault / doc_id]
    SYNC[CRDT 同步中枢<br/>yrs + WebSocket]
    BAKE[单写入者烘焙<br/>增量 xref + /Polygon]
    TILE[PDFium 渲染池<br/>WebP 瓦片 / 裁剪]
    CTRL[控制面 / 更新通道]
  end

  subgraph Clients["客户端"]
    FL[Flutter Windows / Android<br/>Rust FFI]
    OBS[Obsidian 插件<br/>示例集成]
  end

  PDF --> IDX --> SYNC
  SYNC --> BAKE --> PDF
  PDF --> TILE --> FL
  FL <-->|"inklayer.v1"| SYNC
  OBS -->|"按页打开"| CTRL --> FL
  READER --> PDF
```

设计约束与完整协议见 [ARCHITECTURE.md](ARCHITECTURE.md) 和 [docs/adr/](docs/adr/)。

引擎本身不依赖 Obsidian 或任何特定 UI；客户端与插件都是参考集成。分层与扩展点见
[docs/engine.md](docs/engine.md)。

## 快速开始

### 1. Docker 启动服务端（推荐）

```bash
git clone https://github.com/AliceAuto/vessel-pdf.git
cd vessel-pdf
cp .env.example .env

# 生成一个强 token，填入 .env 的 INKLAYER_TOKEN
openssl rand -hex 32

mkdir -p vault data releases
docker compose up -d --build
curl http://127.0.0.1:7801/api/v1/health
```

把 PDF 放进 `vault/`（或在 `.env` 里把 `INKLAYER_VAULT` 指向现有 Obsidian 附件目录）。
服务端默认只监听 `127.0.0.1:7801`；对外提供服务前请阅读
[docs/self-hosting.md](docs/self-hosting.md) 配置 TLS 反代。

> 瓦片与裁剪需要 pdfium。Docker 镜像默认不带；把 pdfium 目录挂载到
> `/opt/pdfium` 即可启用渲染。没有 pdfium 时同步与烘焙仍可用，渲染接口返回 503。

### 2. 安装客户端

从 [Releases](https://github.com/AliceAuto/vessel-pdf/releases/latest) 下载：

- **Windows**：`VesselPDF_<version>_x64-setup.exe`
- **Android**：`vessel-pdf-<version>-arm64.apk`（arm64 真机）

打开客户端 → 填写服务端地址（如 `http://192.168.1.10:7801`）与 token →
选择 PDF → 开始书写。

### 3. 从源码运行

```bash
# 服务端（需要 Rust 1.85+）
export INKLAYER_TOKEN="$(openssl rand -hex 32)"
export INKLAYER_WATCH_ROOTS="$HOME/vault"
export INKLAYER_DATA_DIR="$HOME/.inklayer"
cargo run -p inklayer-server

# Flutter 客户端
cd client_flutter
flutter pub get
flutter run -d windows \
  --dart-define=INKLAYER_DEV_SERVER=http://127.0.0.1:7801 \
  --dart-define=INKLAYER_DEV_TOKEN=<token>
```

完整环境要求、Android/iOS 构建与签名见
[docs/client-builds.md](docs/client-builds.md)。

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/getting-started.md](docs/getting-started.md) | 首次部署、目录结构、第一条笔迹 |
| [docs/engine.md](docs/engine.md) | 引擎边界、集成表面、参考实现与扩展方式 |
| [docs/edit-session-protocol.md](docs/edit-session-protocol.md) | 编辑会话 begin/end、租约、缓存与快照（草案） |
| [docs/self-hosting.md](docs/self-hosting.md) | TLS 反代、备份、升级、更新通道 |
| [docs/backup-restore.md](docs/backup-restore.md) | 备份、SHA-256 校验、恢复演练 |
| [docs/configuration.md](docs/configuration.md) | 全部环境变量与默认值 |
| [docs/client-builds.md](docs/client-builds.md) | Windows / Android / iOS 构建、签名、FFI 重生成 |
| [docs/security-model.md](docs/security-model.md) | 威胁模型、认证边界、部署检查清单 |
| [docs/troubleshooting.md](docs/troubleshooting.md) | 常见故障与诊断命令 |
| [ARCHITECTURE.md](ARCHITECTURE.md) | 坐标系、CRDT schema、Wire Protocol、并发与恢复 |
| [docs/adr/](docs/adr/) | 架构决策记录 |
| [CHANGELOG.md](CHANGELOG.md) | 版本变更 |
| [ROADMAP.md](ROADMAP.md) | 已交付与下一步 |

协议契约是机器可读的：[contracts/protocol.json](contracts/protocol.json)。
修改协议后运行 `npm run contracts:check`。

## 仓库结构

| 路径 | 内容 |
| --- | --- |
| `server/` | Rust + Axum + yrs + lopdf + pdfium 单写入者服务端 |
| `inkcore/` | 客户端/服务端共享的笔迹模型与 CRDT schema |
| `client_flutter/` | Flutter 原生客户端（Windows/Android/iOS 工程，Rust FFI） |
| `obsidian-plugin/` | Obsidian 集成示例（刷新本地 PDF + 按页唤起） |
| `contracts/` | Wire Protocol / 限额 / 几何参数契约 |
| `docs/` | 使用、部署、安全与 ADR 文档 |
| `scripts/` | 契约校验、版本一致性、构建与发布脚本 |
| `infra/` | Caddy 反代示例 |
| `ARCHITECTURE.md` | 架构契约源 |

## 开发与验证

要求：Rust 1.85+、Flutter 3.50+、Node.js 20+；Windows 构建需要 Visual Studio
Desktop C++，Android 需要 SDK/NDK。

```bash
npm run verify        # 版本、格式、Flutter/Rust/Obsidian 测试、契约
npm run verify:fast   # 只跑 Dart 快速门禁
cargo test --workspace
cd client_flutter && flutter test   # 含压感像素渲染与湿墨/提交宽度一致性
npm run test:obsidian               # Obsidian 指针映射与压感宽度
```

CI 在 [.github/workflows/verify.yml](.github/workflows/verify.yml) 中执行同一套门禁。

贡献流程、提交规范与测试要求见 [CONTRIBUTING.md](CONTRIBUTING.md)。
安全问题请按 [SECURITY.md](SECURITY.md) 私下报告，不要开公开 issue。

## 状态

当前 **MVP 0.4.56**：Flutter 客户端已覆盖连接、文档库、PDF 瓦片、压感书写、
橡皮/撤销、文本、CRDT 同步、跨设备按页打开、端侧预测自校准与自托管更新。

已知限制：

- iOS 工程已生成但未在实机编译/验收；
- macOS / Linux 桌面包未发布；
- arm64 Android release 已签名，但压感笔与掌压仍需更多真机验证；
- Windows 原生湿墨层暂时停用（layered 子窗口与 ANGLE swapchain 合成顺序不可靠），
  PC 改走 Flutter 活动笔迹绘制；压感笔硬件尚未实机验收；
- 服务端已支持多用户 token 与用户级隔离，但还没有浏览器账号/注册 UI；新用户由管理员
  调 `POST /api/v1/users` 创建；
- 多用户隔离目前在文档/瓦片/控制面元数据层；vault root 的文件系统访问仍受服务端
  OS 权限与 `INKLAYER_RESTRICT_TO_WATCH_ROOTS` 约束，尚未实现每用户 root allowlist；
- Obsidian 插件已能缓存并恢复 `.vessel.json` 离线笔迹包，但内嵌 overlay 编辑器
  （在 Obsidian PDF 视图上直接书写）尚未实现；
- 套索裁剪双链、系统菜单/拖放、Android 被系统杀死后的远程唤醒尚未完成。

详见 [ROADMAP.md](ROADMAP.md)。

## 许可

[Apache-2.0](LICENSE)。第三方依赖与可选 pdfium 运行时的许可见
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
