# 客户端构建与发布

Flutter 客户端位于 `client_flutter/`，通过 `flutter_rust_bridge` 调用
`inkcore` 的 Rust CRDT 实现。Tauri/Web 回退客户端位于 `client/`。

## 工具链

| 工具 | 版本 |
| --- | --- |
| Flutter | 3.50.2（stable，Dart 3.14.2） |
| Rust | 1.100.1（`rust-toolchain.toml` 固定） |
| Node.js | 20+（仓库脚本与 Tauri 客户端） |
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
flutter build windows --release
```

产物：

```text
build/windows/x64/runner/Release/
```

生成 NSIS 安装包（需要 `makensis`）：

```bash
powershell -ExecutionPolicy Bypass -File ../scripts/build-flutter-installer.ps1 -Version 0.4.44
# artifacts/VesselPDF_0.4.44_x64-setup.exe
```

安装包会注册 `vesselpdf://` 与兼容的 `inklayer://` 协议、开始菜单/桌面快捷方式和卸载项，安装到当前用户目录。

## Android

```bash
export ANDROID_HOME=/path/to/Android/Sdk
export NDK_HOME="$ANDROID_HOME/ndk/27.0.12077973"

cd client_flutter
flutter build apk --release --target-platform android-arm64
# build/app/outputs/flutter-apk/app-release.apk
```

`rust/rust-toolchain.toml` 已声明 Android 与 Windows 的 Rust target；
首次构建时 rustup 会自动安装。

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

版本号以 `client_flutter/pubspec.yaml` 为准，例如 `0.4.44+54`
（`versionName=0.4.44`，`versionCode=54`）。发版前同步：

1. `client_flutter/pubspec.yaml` 的 `version`；
2. `client_flutter/lib/src/platform/updates.dart` 的 `defaultValue`；
3. `README.md` 中的 `MVP x.y.z`；
4. `client_flutter/rust/Cargo.toml`（建议与客户端一致）；
5. 运行 `npm run check:version`。

构建后发布自托管通道：

```bash
node scripts/publish-flutter-release.mjs 0.4.44 --notes "修复 ..."
```

脚本把安装包/APK 复制到 `releases/` 并生成 `latest-flutter.json`（含 SHA-256）。
`releases/` 与 `artifacts/` 默认不提交；GitHub Release 与自托管通道是两条独立路径。

## Tauri / Web 回退客户端

```bash
cd client
npm install
npm run typecheck
npm test
npm run build

# 桌面壳
cargo run --manifest-path client/src-tauri/Cargo.toml
npx tauri build --bundles nsis
```

Tauri 版本当前为 0.2.1，适合作为 WebView 回退或协议对照实现；新产品功能以 Flutter
客户端为主。
