# 故障排查

先看服务端日志：

```bash
docker compose logs -f inklayer
# 或源码运行时的终端输出
RUST_LOG=debug cargo run -p inklayer-server
```

健康检查是排查的第一步：

```bash
curl -s http://127.0.0.1:7801/api/v1/health
```

重点字段：`status`、`docs`、`render_available`、`watch_roots`。

## 客户端连不上

| 现象 | 检查 |
| --- | --- |
| `Connection refused` | 服务端是否启动；`INKLAYER_BIND` 是否监听正确地址；防火墙/端口映射 |
| 手机连 `127.0.0.1` 失败 | 手机上的 127.0.0.1 是手机自己。填宿主机局域网 IP，或 `adb reverse tcp:7801 tcp:7801` |
| 401 Unauthorized | token 与服务端 `INKLAYER_TOKEN` 是否一致；修改 token 后客户端需重新输入 |
| HTTPS 证书错误 | 使用受信任证书；自签 CA 需安装到设备信任库 |
| Android release 无法用 HTTP | release 默认禁止明文；用 HTTPS，或安装 debug 包配合 `adb reverse` |

## 文档库为空

1. 确认 PDF 在 `INKLAYER_WATCH_ROOTS` 下；
2. 确认服务端进程能读取（容器内路径是 `/vault`，不是宿主机路径）；
3. 手动触发扫描：
   ```bash
   curl -s -X POST -H "Authorization: Bearer $INKLAYER_TOKEN" \
     http://127.0.0.1:7801/api/v1/docs/scan
   ```
4. 查看日志中的 `quarantined`。损坏/加密/超大 PDF 会被隔离或跳过。

## 页面空白 / 瓦片 503

```bash
curl -s http://127.0.0.1:7801/api/v1/health | jq .render_available
```

为 `false` 时：

- 确认 `INKLAYER_PDFIUM_PATH` 指向包含 `pdfium.dll` / `libpdfium.so` 的目录；
- Docker 用户确认已挂载到 `/opt/pdfium` 且文件权限可读；
- 查看启动日志中的 pdfium 加载错误。

同步和 PDF 烘焙不依赖 pdfium；即使页面无法显示，已有笔迹仍会写入 PDF。

## 笔迹没有出现在 PDF 里

- 烘焙有 3 秒软防抖、最长 10 秒；先等待或调用 `flush?wait=1`；
- 确认 PDF 没有被其他程序以独占方式锁定；
- 已签名 PDF 默认拒绝写入，见 `INKLAYER_ALLOW_SIGNED_PDF`；
- 查看日志是否有 `bake`/`xref`/`permission` 错误；
- 如果外部编辑器改写了 PDF，`WatcherGuard` 会触发 reconcile；给它几秒再检查。

## 文本没有进入 PDF

- 服务端找不到可用 CJK 字体时，文本只留在 CRDT；
- 设置 `INKLAYER_TEXT_FONT` 指向 TTF/OTF/TTC，TTC 还需 `INKLAYER_TEXT_FONT_INDEX`；
- 查看启动日志中的 `no usable text font found`。

## 同步不实时 / 反复重连

- 反代是否转发 WebSocket Upgrade；
- `proxy_read_timeout` 是否过短（建议 ≥ 3600s）；
- 两端是否连接同一个服务端/同一 token；
- 客户端离线写入后会在重连时用 state vector 合并，不会丢失，但需要保持页面打开一段时间。

## 手写笔穿透按钮 / 误触

0.4.31 已修复浮动工具坞/提示条的命中穿透。如果仍出现：

- 确认版本号（设置页/关于）；
- 记录平台、设备型号、按钮位置，开 issue 并附截图；
- 掌压误触可在画笔设置中调整笔优先/预测选项。

## Windows 构建

| 错误 | 处理 |
| --- | --- |
| `LNK1104: cannot open file ...exe` | 先关闭正在运行的 Vessel PDF，再重新构建 |
| 找不到 Visual Studio | 安装 Desktop development with C++ 与 Windows SDK |
| Flutter 插件 symlink 失败 | 开启 Windows Developer Mode |

## 测试 / CI

- 本地 Windows 上 `cargo test --workspace` 可能因页面文件不足失败；CI 使用 Ubuntu。
- 只跑 Dart 门禁：`npm run verify:fast`。
- 集成测试默认跳过，需要真实服务端：
  ```bash
  cd client_flutter
  flutter test test/integration/viewer_sync_test.dart \
    --dart-define=INKLAYER_INTEGRATION=true
  ```

## 版本一致性失败

`npm run check:version` 会检查：

- `client_flutter/pubspec.yaml`
- `client_flutter/lib/src/platform/updates.dart`
- `README.md` 中的 `MVP x.y.z`
- `releases/latest-flutter.json`（存在时）

按提示同步版本号，或删除本地 `releases/` 后重跑。

## 仍然无法解决

开 issue 时请附：

- Vessel PDF 版本、平台、客户端类型；
- 服务端版本（`/api/v1/health`）；
- 脱敏后的日志；
- 复现步骤与是否使用 pdfium / 反代。

不要在 issue 中粘贴 token、PDF 内容或包含个人路径的完整日志。
