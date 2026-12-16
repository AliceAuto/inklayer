# 客户端构建与发布

Flutter 客户端位于 `client_flutter/`，通过 `flutter_rust_bridge` 调用
`inkcore` 的 Rust CRDT 实现。

## 工具链

| 工具 | 版本 |
| --- | --- |
| Flutter | 3.50.2（stable，Dart 3.14.2） |
| Rust | 1.100.1（`rust-toolchain.toml` 固定） |
| Node.js | 20+（仓库脚本与 Obsidian 测试） |
| Windows | Visual Studio 2022 + Desktop development with C++ |
| Android | SDK 36、NDK 27、JDK 17 |

Flutter SDK 路径通过 `FLUTTER_ROOT` 指定，例如：

```bash
export FLUTTER_ROOT=/d/flutter
export PATH="$PATH:$FLUTTER_ROOT/bin"
```

## Windows

```bash
cd client_flutter
flutter pub get
flutter analyze
flutter test
flutter build windows --release --dart-define=APP_VERSION=0.4.58
```

产物：

```text
build/windows/x64/runner/Release/
```

生成 NSIS 安装包（需要 `makensis`）：

```bash
powershell -ExecutionPolicy Bypass -File ../scripts/build-flutter-installer.ps1 -Version 0.4.58
# artifacts/VesselPDF_0.4.58_x64-setup.exe
```

安装包会注册 `vesselpdf://` 与兼容的 `inklayer://` 协议、开始菜单/桌面快捷方式和卸载项，安装到当前用户目录。

## Android

```bash
export ANDROID_HOME=/path/to/Android/Sdk
export NDK_HOME="$ANDROID_HOME/ndk/27.0.12077973"

cd client_flutter
flutter build apk --release --target-platform android-arm64 --dart-define=APP_VERSION=0.4.58
# build/app/outputs/flutter-apk/app-release.apk
```

`rust/rust-toolchain.toml` 已声明 Android 与 Windows 的 Rust target；
首次构建时 rustup 会自动安装。
从 debug/热重载切到 release 构建时，若报
`程序包 dev.flutter.plugins.integration_test 不存在`，先删除生成文件
`android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java`
（或执行 `flutter clean`）再重建：IDE 的 debug 构建会把 `integration_test`
写进该注册文件，而 release 变体里没有这个插件。


### 签名

仓库**不包含**任何 keystore 或口令。发布包需要在本机创建
`client_flutter/android/key.properties`：

```properties
storeFile=/absolute/path/to/your-release.keystore
storePassword=<your-store-password>
keyAlias=<your-key-alias>
keyPassword=<your-key-password>
```

该文件与 `*.keystore` / `*.jks` 已在 `.gitignore` 中。没有 `key.properties` 时
Gradle 会回退到 debug 签名，只适合本地测试，不能用于分发。

### 本地 HTTP 联调

Android release 默认拒绝明文 HTTP。调试可二选一：

```bash
# 方式 A：adb reverse，让手机访问宿主机的 127.0.0.1
adb reverse tcp:7801 tcp:7801

# 方式 B：使用 HTTPS 反代（推荐）
```

连接页填写 `http://127.0.0.1:7801`（方式 A）或你的 HTTPS 地址。

## iOS

`client_flutter/ios/` 工程已生成，但当前维护者在 Windows 环境，未完成实机编译与
签名验证。预期步骤：

```bash
cd client_flutter
flutter build ios --release --no-codesign
```

需要在 macOS 上用 Xcode 配置 Team、Bundle ID 与 `vesselpdf://` / `inklayer://` URL Scheme，
并验证 Rust static library 的链接。欢迎提交实测结果。

## FFI 绑定

Rust 侧接口在 `client_flutter/rust/src/api/`，Dart 绑定在
`client_flutter/lib/src/rust/`。修改 Rust API 后重新生成：

```bash
cd client_flutter
export CARGO_MANIFEST_DIR="$(pwd)/rust"
flutter_rust_bridge_codegen generate
dart format lib/src/rust
```

提交生成文件，保证干净 clone 无需额外代码生成即可构建。

## 版本与发布

版本号以 `client_flutter/pubspec.yaml` 为准，例如 `0.4.58+68`
（`versionName=0.4.58`，`versionCode=68`）。发版前同步：

1. `client_flutter/pubspec.yaml` 的 `version`；
2. `client_flutter/lib/src/platform/updates.dart` 的 `defaultValue`；
3. `README.md` 中的 `MVP x.y.z`；
4. `client_flutter/rust/Cargo.toml`（建议与客户端一致）；
5. 运行 `npm run check:version`。

发布构建必须显式传 `--dart-define=APP_VERSION=<version>`。`updates.dart` 里的
`defaultValue` 只是开发回退值：0.4.55 的 APK 安装包版本号是 0.4.55，但应用内
`APP_VERSION` 仍是 0.4.54，状态栏和更新比较都会读到旧值。

构建后发布自托管通道：

```bash
node scripts/publish-flutter-release.mjs 0.4.58 --notes "修复 ..."
```

脚本把**与目标版本同名**的安装包/APK 从 `artifacts/` 复制到 `releases/`，并生成
`latest-flutter.json`（含 SHA-256）；旧版本产物不会被改名冒充新版本。服务端从
`INKLAYER_RELEASES_DIR/latest-flutter.json` 读取该通道，客户端请求
`/api/v1/releases/flutter/latest`，所以发布后还需要确保服务端的 `releases_dir`
指向这个目录（或同步部署文件）。
`releases/` 与 `artifacts/` 默认不提交；GitHub Release 与自托管通道是两条独立路径。
