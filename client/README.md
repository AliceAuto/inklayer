# Vessel PDF Tauri / Web Client

TypeScript + React + yjs 的 WebView 客户端，保留为 Flutter 原生客户端的回退实现，
同时用于协议对照与浏览器访问。

> 新功能以 `client_flutter/` 为主；本目录当前对应 0.2.1 Tauri 通道。

## 开发

```bash
npm install
npm run typecheck
npm test
npm run dev        # http://127.0.0.1:5173
npm run build
```

连接自托管服务端：打开页面后填写服务端地址与 token。
Web 部署需要把服务端 `INKLAYER_ALLOWED_ORIGINS` 配置为页面 Origin。

## Tauri 桌面壳

```bash
cargo run --manifest-path src-tauri/Cargo.toml
npx tauri build --bundles nsis
```

Tauri 版本使用独立的 `releases/latest.json` 更新通道；Flutter 客户端使用
`releases/latest-flutter.json`，两者互不干扰。

完整构建、深链与发布说明见 [../docs/client-builds.md](../docs/client-builds.md)。
