# Contributing to Vessel PDF

感谢你愿意参与。Vessel PDF 是一个 local-first 的 PDF 手写与同步项目，改动会直接影响
用户磁盘上的文件，因此我们优先保证**数据完整性、协议兼容性和可复现验证**。

## 开始之前

- 先搜索现有 issue / discussion，避免重复。
- 大功能（协议、CRDT schema、PDF 烘焙、客户端架构）请先开 issue 说明设计与取舍。
- 安全问题不要开公开 issue，见 [SECURITY.md](SECURITY.md)。
- 提交即表示你同意以 [Apache-2.0](LICENSE) 授权你的贡献。

## 开发环境

| 组件 | 版本 |
| --- | --- |
| Rust | 1.100.1（由 `rust-toolchain.toml` 固定） |
| Flutter | 3.50.2 / Dart 3.14.2 |
| Node.js | 20+ |
| Windows | Visual Studio 2022 C++ 工具链 |
| Android | SDK 36、NDK 27、JDK 17 |

```bash
git clone https://github.com/AliceAuto/vessel-pdf.git
cd vessel-pdf

cargo test --workspace
cd client_flutter
flutter pub get
flutter analyze
flutter test
```

服务端与客户端联调见 [docs/getting-started.md](docs/getting-started.md)。

## 工程门禁

提交 PR 前至少运行：

```bash
npm run verify:fast   # Dart 格式/分析/测试 + 版本一致性
```

完整门禁（Rust fmt/test、契约校验）：

```bash
npm run verify
```

CI 会执行：

- `cargo fmt --all -- --check`
- `cargo test --workspace`
- Dart format、`flutter analyze`、`flutter test`
- `node scripts/check-version.mjs`
- `node scripts/contracts-check.mjs`
- Windows release 构建与 Android arm64 debug APK 构建
- Docker 构建（见 `.github/workflows/verify.yml`）

Windows 本地可能因页面文件不足无法跑完整 `cargo test --workspace`；以 CI 为准，
但请确保改动对应的 crate/测试在本地至少能编译。

## 代码风格

- Rust：`cargo fmt`；错误用 `anyhow`/`thiserror`，不要 `unwrap()` 处理可恢复错误；
  新增公共 API 写文档注释。
- Dart：`dart format`；遵循 `flutter_lints`；UI 文案保持中文与现有风格一致。
- TypeScript（回退客户端）：`npm run typecheck`，遵循现有 ESLint/Prettier 配置。
- 注释解释**为什么**，不要复述代码；临时方案标注 TODO 与 issue 编号。

## 协议与 PDF 写入

任何涉及以下内容的改动都需要额外审查：

- `contracts/protocol.json`、帧类型、限额；
- `inkcore` 的 CRDT schema；
- PDF 增量写入、xref、`/NM` 命名、`/AP` 外观流；
- canonical 坐标变换与量化。

要求：

1. 更新 `ARCHITECTURE.md` 对应章节与 ADR（如涉及决策）；
2. 运行 `npm run contracts:check`；
3. 增加/更新 Rust 与 Dart 测试，覆盖错误路径；
4. 保持向后兼容；破坏性变更必须提升协议版本并写迁移说明。

## 测试

- Rust：`cargo test -p inklayer-server`、`cargo test -p inklayer-core`。
- Flutter：`flutter test`；涉及同步的集成测试需要真实服务端：
  ```bash
  flutter test test/integration/viewer_sync_test.dart \
    --dart-define=INKLAYER_INTEGRATION=true
  ```
- 不要提交真实用户 PDF、token、keystore 或包含个人路径的日志。
- 测试 PDF 放在 `server/tests/fixtures/`，优先脚本生成。

## 提交与 PR

- 提交信息使用 Conventional Commits：`feat:`, `fix:`, `docs:`, `test:`, `refactor:`,
  `perf:`, `build:`, `ci:`, `chore:`。
- 一个 PR 聚焦一件事；避免混入无关格式化。
- PR 描述写清：问题、方案、取舍、验证命令、已知限制。
- UI 改动附截图/GIF；协议或 PDF 改动附前后对比与测试输出。
- 不要自行修改版本号或发布清单，除非 PR 目的就是发版。

### PR 检查清单

- [ ] 已阅读相关 ADR / 架构章节
- [ ] 新增行为有测试，失败路径有覆盖
- [ ] `npm run verify:fast` 通过（涉及 Rust 时跑完整 `npm run verify`）
- [ ] 文档已更新
- [ ] 没有提交密钥、keystore、`.env`、构建产物
- [ ] 没有破坏协议兼容性，或已说明迁移方案

## 发布

维护者按 [docs/client-builds.md](docs/client-builds.md#版本与发布) 更新版本、构建
Windows/Android 产物、生成 `releases/latest-flutter.json` 并创建 GitHub Release。
发布前必须确认 `npm run check:version` 通过。

## 行为准则

参与本项目即表示同意遵守 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。
