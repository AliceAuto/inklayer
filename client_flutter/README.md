# Vessel PDF Flutter Client

原生 Flutter + Rust 客户端，不使用 WebView。负责 PDF 瓦片、手势、压感笔迹、
文本、预测渲染与服务端同步；CRDT 通过 `flutter_rust_bridge` 调用共享的
`inkcore`。

- Windows / Android 已构建并可用；iOS 工程已生成但未实机验收。
- 入口：`lib/main.dart`；核心输入/渲染在 `lib/src/viewer/` 与 `lib/src/render/`。
- Rust FFI：`rust/src/api/`，Dart 绑定在 `lib/src/rust/`。

## 构建

```bash
flutter pub get
flutter analyze
flutter test
flutter build windows --release
# Android arm64
flutter build apk --release --target-platform android-arm64
```

完整环境、签名与 FFI 重生成步骤见
[../docs/client-builds.md](../docs/client-builds.md)。

## 连接服务端

客户端连接页填写自托管服务端地址与 token。开发时可用：

```bash
flutter run -d windows \
  --dart-define=INKLAYER_DEV_SERVER=http://127.0.0.1:7801 \
  --dart-define=INKLAYER_DEV_TOKEN=dev
```

`--dart-define` 只在本地尚未保存配置时生效；不要把真实 token 提交到仓库。
