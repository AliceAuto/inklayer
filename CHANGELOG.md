# Changelog

本项目从 0.1.0 起记录用户可见变更。早期内部迭代（0.1.0–0.4.27）未逐版本记录，
下面列出关键里程碑。

格式参考 [Keep a Changelog](https://keepachangelog.com/zh-CN/1.1.0/)，
版本号遵循语义化版本。

## [Unreleased]

### Fixed

- 选区拖动预览不再“松手才跳变”：overlay 在控制器通知时重建，移动/缩放/旋转
  手柄与文本框选能逐帧跟随指针；底图层改为结构比较 `shouldRepaint`，不会再因
  选区、工具栏或保存状态通知而重绘 PDF 瓦片和全部已提交笔迹。

### Performance

- 选区拖动路径优化：文本预览改用画布仿射变换并缓存 `TextPainter`，不再每帧
  重新排版；选区包围盒按选择集/提交版本缓存；批量加入笔迹只重建一次 chunk；
  拖动位移增加亚像素去抖，减少重复通知。

## [0.4.60] - 2026-12-16

### Fixed

- 形状笔识别容错：闭合判定放宽到路径 18% / 对角线 30%；多边形改用
  5.5%→7.5%→9.5% 自适应简化，并剪除近共线顶点和闭合尖刺；椭圆对
  圆度较高但抖动明显的闭合笔迹增加宽松回退。手绘圆形、圆角三角形和
  带缺口的矩形不再频繁退回自由笔迹。

## [0.4.59] - 2026-12-16

### Added

- 文档库顶栏新增“检查更新”按钮：立即请求服务端 release 通道并明确提示
  “已是最新版本 / 发现新版本 / 检查失败”，不再只能依赖后台轮询或更新横幅。

## [0.4.58] - 2026-12-16

### Changed

- 形状笔选中时在工具栏上方显示“形状笔已启用：抬笔后自动吸附（钢笔不会吸附）”
  提示，避免把普通钢笔当成智能图形工具。
- “图形资产”入口从形状笔旁边移到右侧操作区，减少与形状笔的误触和混淆。

## [0.4.57] - 2026-12-16

### Fixed

- 更新通道开箱可用：未设置 `INKLAYER_RELEASES_DIR` 时，若当前目录存在
  `releases/latest-flutter.json` 自动启用 `./releases`；Docker 编排默认只读挂载
  `./releases`；客户端更新检查失败会输出 HTTP 状态/异常日志。

## [0.4.56] - 2026-12-16

### Added

- 单用户多端冲突按时间顺序覆盖（LWW）：
  - 托管副本上传支持 `modified_ms`，服务端与 `last_seen_at` 比较，旧版本返回
    `superseded: true` 并保留较新版本；Obsidian 插件双向同步在本端与服务端都有修改时，
    按文件修改时间自动决定上传覆盖或下载覆盖，不再跳过或提示人工合并。
  - 同一 `doc_id` 出现在多条路径（同步冲突副本）时按文件 `mtime` 选主：较新文件保持/
    成为规范路径，较旧副本只记入 `doc_aliases`，vault 扫描不会因旧副本移动绑定。
- 形状智能绘制增强：支持任意角度的旋转矩形与椭圆、菱形/五边形/六边形等
  3–6 边闭合图形、近水平/垂直直线自动吸附；矩形与椭圆按拟合误差评分选择，
  箭头增加箭杆直线度校验；高倍放大下绘制的小图形按缩放放宽最小识别尺寸。
- 图形资产面板与直接变换：可插入直线、箭头、矩形、椭圆、圆、三角形、菱形、
  五边形、六边形、星形；插入后自动切到套索并选中，支持拖动移动、拖四角以对角
  为锚点等比缩放、拖上方手柄绕选框中心自由旋转，缩放/旋转复用现有撤销与同步。
- 文本对象纳入套索与选区变换：框选文本后可整体移动、拖角等比缩放、拖手柄旋转、
  改色、复制与删除；旋转角写入 `texts` 记录的 `rot` 字段（旧记录缺省为 0），
  Flutter 渲染、PDF 烘焙与 SVG 导出使用同一角度。
- 移动端功能对齐：窄屏工具栏新增“页面总览 / 适应页面 / 放大 / 缩小 / 100%”入口；
  套索与选区拖动可用手指操作（笔/鼠标仍优先，掌压窗口保持不变）；平板新增可持久化的
  “手指书写”开关，关闭时单指继续平移。
- Flutter 客户端文档导入：文档库新增“导入 PDF”，复用服务端分块上传
  `/api/v1/uploads`；Android 注册 `application/pdf` 的 VIEW/SEND intent，
  从文件管理器或分享面板打开 PDF 会复制到缓存、导入并自动打开。
- 选区操作新增“复制选区双链”（Markdown 图片 + `vesselpdf://` 深链），
  与 PC 客户端保持一致。
- Android 深链补齐 `vesselpdf://` / `inklayer://` 的 `open` 与 `edit` host；
  原生入口此前只接受 `inklayer` scheme，规范 `vesselpdf://` 链接会被丢弃。
- 压感灵敏度提升：轮廓压力系数从 `0.4+0.6p` 调整为 `0.2+0.8p`
  （`INK_GEOM_V2`），默认压感力度 1.35× 并修复力度未从设置恢复的问题；
  PC/Android/Obsidian 绘制与 PDF 烘焙使用同一曲线。
- 严格 vault 作用域身份：带嵌入 `InkLayerDocId` 的 PDF 首次进入另一个 vault 时
  分配新的 vault-scoped `doc_id`，避免两个 vault 共享一个宿主路径和一份 CRDT；
  同 vault 已绑定的文档保持原身份。
- 宿主文件缺失只标记 `missing`，扫描保留相对路径和 CRDT；恢复后按原 `doc_id`
  继续烘焙。
- 文档库默认资源目录树：首次加载自动选择最近活跃 vault，按 `vault_path`
  分组；`vault_path` 始终是宿主 vault 相对路径的镜像，`docs.path` 只负责
  物理定位，不提供与宿主结构脱钩的目录重组。
- Obsidian 内嵌笔迹编辑器：在原生 PDF 视图上叠加透明 Canvas，支持钢笔/荧光笔/
  橡皮/颜色/笔宽/撤销，抬笔后经 `POST /api/v1/docs/{id}/strokes` 写入 CRDT。
  覆盖层与 PDF++ 共存，编辑关闭时完全穿透。
- 服务端笔迹 HTTP API：`POST /strokes` 追加、`DELETE /strokes/{id}` 墓碑删除、
  `POST /strokes/{id}/restore` 恢复；同步广播、快照与烘焙复用原有 SyncHub。
- Obsidian 自定义 URI `obsidian://vesselpdf?path=...&page=N&action=open|send|refresh`
  与 `obsidian://open?path=...` 的边界说明。
- 宿主 PDF 路径重绑定：watch-root 扫描不再覆盖 vault 绑定的真实路径；`by-path`
  发现旧路径时重绑并强制一次烘焙，修复插件/宿主文件不更新的问题。
- `GET /api/v1/docs/{id}/download` 不再强制烘焙，避免托管客户端
  “下载 → ink_rev+1 → 再下载”的循环；Windows 覆盖已存在文件时回退为受保护直写。

- Windows 原生湿墨层：透明分层子窗口 + Flutter 视图子类化，支持鼠标/触控笔、
  历史指针采样、GDI+ 增量绘制，抬笔后按 canonical PDF 坐标回填 CRDT。
- 原生湿墨开关持久化，Android/Windows 重启后自动恢复；荧光笔使用统一 alpha
  合成，避免逐段叠加变深。
- 服务端用户/vault 作用域：`users`、`vaults`、`vault_docs` 表，
  `X-InkLayer-Vault` 请求头，vault 内扫描与相对路径绑定；新文档在没有嵌入
  `/InkLayerDocId` 时按 owner + vault + 内容 hash 生成 doc_id，避免多插件互相覆盖。
- 多用户认证：`users.token_hash` + role，管理员用 `POST /api/v1/users` 发放 token；
  文档、瓦片、裁剪、编辑会话、控制面连接和请求状态全部按用户隔离。
- 外用户烘焙副本处理：嵌入 `/InkLayerDocId` 属于其他用户时自动分配新的
  owner/vault 作用域 ID，不共享他人笔迹历史，下一次烘焙写回新 ID。
- 离线笔迹包：`GET/POST /api/v1/docs/{id}/state` 导出/合并 Yjs 状态；
  `strokes?points=1` 返回逐点数据；插件把 CRDT 状态、点数据和 `ink_rev` 写入
  PDF 同目录的 `<name>.pdf.vessel.json`，支持离线读取与恢复合并。
- Flutter 文档库增加仓库选择器；Obsidian 插件启动时注册稳定 `vaultId` 并在所有
  请求携带，托管上传使用 vault 相对路径绑定。

- Obsidian 桌面端大文件流式分块读取上传（Node fs，避免整文件进内存），移动端回退 ArrayBuffer。
- 分块/可续传上传 API `/api/v1/uploads`（init/status/chunk/complete/abort）；
  Obsidian 插件 >8 MB 自动分块上传，失败重试并按 offset 续传。
- 索引时直接持久化 `pages` 页框：新导入文档的第一次 manifest 无需再解析 PDF（5 页实测 2.5 ms）。
- 渲染 worker 双队列优先级：当前页瓦片/常规裁剪优先于全页缩略图。
- 服务端流式 PDF 上传（不把整个 body 放进内存）、持久化全页缩略图缓存、
  `/crop` 支持 0.1–6.0 缩放（页面总览缩略图从约 408 KB 降到 67 KB）。
- 500 MB / 520 页 PDF 压测记录见 `docs/performance.md`。

- 短时效 `/edit` 签名链接与 `scripts/create-edit-link.mjs`：没有本地客户端也能从浏览器触发远程编辑。
- `scripts/backup.mjs` / `backup-verify.mjs` 与备份恢复文档。
- CI 增加 Windows release 构建与 Android arm64 debug APK 构建。

### Changed

- 客户端布局优化：Flutter 桌面端可收起文档库（保留搜索/筛选状态），窄抽屉把次要操作
  收进溢出菜单，手机工具坞改为两行，文档栏文件名占满剩余空间；Obsidian 笔迹工具栏
  支持换行并增加分组分隔。

### Removed

- 移除 Tauri/Web 客户端（`client/`）、其 0.2.1 发布产物与 `latest.json` 更新通道，
  以及 `scripts/publish-release.mjs`；PC 端仅保留 Flutter Windows 客户端，
  自托管更新只提供 `latest-flutter.json`。

### Fixed

- Windows 湿墨只在鼠标抬起后出现：原生 layered 子窗口无法可靠合成在 Flutter 的
  ANGLE swapchain 上方。Windows 改为使用 Flutter active-ink painter，按下即显示
  逐点湿墨，抬笔再提交 CRDT；Android 原生湿墨层保持不变。

### Performance

- 压感算法重写：固定 `0.6/0.4` 逐点 EMA 换成一欧元自适应低通（按时间常数
  计算，60/120/240 Hz 手感一致）。白噪声纹波约降 37%，压力阶跃 90% 响应从
  约 21 ms 降到 4–8 ms（240 Hz），120/60 Hz 提升更大；力度增益改为端点保留的
  smoothstep 对比，默认 1.35× 不再把 `0–0.13` / `0.87–1` 压成死区；原生湿墨与
  Flutter 共用同一滤波与曲线，活动笔迹压力分档从 3 档提高到 16 档（Windows
  原生逐段连续）。
- Windows 原生湿墨层空闲时隐藏，抬笔立即隐藏，避免 DWM 每帧合成分层窗口；
  绘制期间 present 合并到约 120 Hz，DIB 仍逐点增量更新。
- 吞掉 `WM_POINTER(PT_MOUSE)`，避免 Flutter 与原生层对鼠标各起一笔；
  `commitNativeStroke` 清理残留的 Flutter active 笔迹。
- tile/crop 复用同一 docs 行做用户权限校验，去掉重复查询；预热瓦片约 2 ms。
- 同步重连成功后清除旧的连接错误横幅，保存类错误不受影响。
- 服务端单页渲染增加 8 MP 上限（`MAX_RENDER_PIXELS`），高倍 crop 不再无限放大
  内存；503 MB 文档压测不再因 16 MP RGBA 缓冲触发 OOM。
- demo 服务端切换到 Release 构建；页面裁剪从 75–85 ms 降到 20–36 ms。
- PDF 检查改用 `lopdf::load_filtered` 跳过图像 XObject，内容 hash 只读头/尾窗口；
  503 MB / 520 页 PDF 的 reindex 约 238 ms，服务端 RSS 从约 438 MB 降到约 77 MB。

### Planned

- iOS 实机编译与签名验证
- 套索裁剪 + Obsidian 双链
- 系统菜单 / 拖放打开
- 更多真实手写笔设备的延迟与掌压验收

## [0.4.54] - 2026-12-15

### Performance

- 笔迹采样去重改为屏幕空间 0.25 px：高倍缩放下不过度密集，低倍缩放下减少冗余点；
  Android 原生 overlay 同样按 view 像素去重。
- 采样时间戳直接使用 pointer event 的 `timeStamp`，不再每个采样调用 `DateTime.now()`。
- 汇总此前服务端/插件优化：500 MB 流式与可续传上传、manifest/pages 缓存、
  渲染优先级队列、持久化缩略图缓存、插件桌面端流式读取。

## [0.4.53] - 2026-12-15

### Performance

- 500 页 PDF 压测：manifest 37 ms/75 KB，单页瓦片 52–128 ms，缩略图 22–34 ms。
- 渲染 worker 新增 `PdfDocument` 缓存（path + epoch + ink_rev）：连续页面缩略图不再重复
  读取/解析整个 PDF；第 2 页起缩略图从 25–45 ms 降到 22–26 ms。
- 页面总览打开时自动滚动到当前页，500 页文档不再从第 1 页开始找。
- 新增 `docs/performance.md` 记录压测数据、缓存策略和后续项。

## [0.4.52] - 2026-12-15

### Added

- 压感力度滑块（0.50×–2.00×，持久化）：围绕 0.5 放大/压缩压力差，轻压与重压的粗细差可调。
- 压感 EMA 从 0.7/0.3 调整为 0.6/0.4，降低抬笔/换向时的迟滞。

### Fixed

- Android 原生湿墨现在也应用压感曲线与力度：湿墨绘制、live 上行、最终 commit 使用同一
  压力映射，不再出现原生模式压感曲线无效。

## [0.4.51] - 2026-12-15

### Added

- Android 原生湿墨 overlay 增加实时上行：约 20 Hz 把已采样点通过 MethodChannel 交给 Dart，
  复用现有 `INK_LIVE` 广播；其他设备在抬笔前也能看到原生笔迹。
- 原生 live 与最终 commit 使用同一个 strokeId，远端不会出现重复/孤立 live 笔画。

## [0.4.50] - 2026-12-15

### Added

- Android 原生湿墨 overlay（实验开关「原生湿墨（实验）」，默认关闭）：
  - 顶层透明 `NativeInkOverlayView` 在 PDF 画布区域接管触控笔事件；
  - 使用 Android Canvas + 硬件加速直接绘制湿墨，支持历史触控点采样（historical events）；
  - 通过 MethodChannel 把 canonical PDF 坐标、压力、时间回传 Dart，提交 CRDT/FFI；
  - 非触控笔事件、画布外的触控笔和关闭开关时全部透传给 Flutter。
- Windows 仍使用 Flutter 湿墨路径；原生 overlay 仅 Android 启用。

## [0.4.49] - 2026-12-14

### Performance

- ViewerPage 只在 UI 可见状态变化时重建：平移缩放、橡皮悬停、激光淡出、套索/选区拖动
  不再触发整页 `setState`，底图和工具栏保持稳定。
- 实时预览上行限流为 20 Hz / 384 点，且在帧后发送，避免序列化挤占本地湿墨帧预算。

## [0.4.48] - 2026-12-14

### Performance

- 低延迟湿墨：活动笔迹不再每帧构建完整变宽轮廓，而是按压力分 3 个桶维护只追加的
  `ui.Path` 折线；每个新采样点 O(1) 追加两条线段，抬笔后再用 `LiveOutline` 生成精确轮廓。
- 实时路径使用圆角描边近似压力宽度，提交后替换为精确的 PDF 对齐轮廓。
- 长笔画实时渲染不再随采样点数增长做 O(n) Dart 轮廓计算。

## [0.4.47] - 2026-12-14

### Performance

- 空笔预测帧不再重建整条活动笔迹的 O(n) 轮廓路径：`ActiveInk` 按采样点数缓存 `ui.Path`，
  预测帧只重绘缓存路径。
- 活动笔迹路径改用 `Path.addPolygon` 批量提交，减少逐点 `lineTo` 的 native 调用。
- 新增活动路径缓存测试。

## [0.4.46] - 2026-12-14

### Added

- 服务端托管副本：`POST /api/v1/docs/import` 上传 PDF 到 `INKLAYER_DATA_DIR/managed`，
  `GET /api/v1/docs/{id}/download` 下载烘焙后的 PDF。
- Obsidian 插件：上传/下载命令、`自动同步 PDF` 设置、目录监听自动上传、`ink_rev` 变化自动下载替换。
- 回传循环抑制：`localHash` + 10 秒写保护；已绑定文件被外部修改时跳过自动上传并提示冲突。

### Performance

- 已提交笔迹改为 48 笔一个缓存 Picture，追加笔画只重录最后一个 chunk，不再整页重录。
- PDF 底图层从监听整个 controller 改为监听 `viewportRevision + committedRevision + tile revision`，
  橡皮悬停、激光淡出、套索预览不再触发瓦片/底图重绘。

## [0.4.45] - 2026-12-14

### Added

- 套索改色：选中笔迹后可从 8 色调色板直接改色，保留几何与压感，进入撤销栈。
- 压感曲线设置补充持久化读取；新增套索缩放/旋转与压力曲线说明。

## [0.4.44] - 2026-12-14

### Added

- 套索变换：选中后可放大/缩小 10%、顺时针旋转 90°，围绕选区中心提交并进入撤销栈。
- 压感曲线：钢笔/形状笔设置中提供柔和、线性、硬朗三档，采样压力在进入 CRDT 前映射；
  设置持久化到本机，影响屏幕笔迹和 PDF 烘焙。
- 新增压感曲线与缩放/旋转的纯几何测试。

## [0.4.43] - 2026-12-14

### Added

- 形状笔（快捷键 S）：手绘后自动识别直线、箭头、矩形、椭圆、三角形并替换为规整笔迹；
  未识别时保留原手绘，结果仍是普通钢笔笔画，可直接烘焙进 PDF。
- 激光笔（快捷键 G）：本地临时光晕轨迹，自动淡出，不进入 CRDT/PDF。
- 套索拖动移动：选中笔迹后直接拖动，提交为删除+插入并进入撤销栈；Ctrl+D 复制选中。
- 当前页导出 PNG（含已烘焙笔迹）与 SVG（PDF 底图 + 矢量笔迹），桌面写入下载目录，
  Android 写入应用外部目录。
- 新增形状识别、SVG、激光淡出与导出 API 测试。

## [0.4.42] - 2026-12-14

### Added

- 部分擦除：橡皮命中长笔画时按采样段切分，保留两侧片段，而不是整笔删除。
- 片段使用独立 ID、保留原 tool/color/width/author；撤销会删除片段并恢复原笔画。
- 新增纯几何切分测试；补充与 HandNote 的功能对照和分阶段复现路线
  `docs/handnote-parity.md`。

## [0.4.41] - 2026-12-14

### Added

- 套索选择工具：手写笔/鼠标画闭合区域，选中区域内笔迹并高亮。
- 选中后工具坞出现“删除选中 / 取消选择”，支持 Delete/Backspace 删除、Esc 取消。
- 套索删除进入撤销栈，可恢复；只读模式不启用。
- 相关渲染测试；Flutter 测试增至 125 个。

## [0.4.40] - 2026-12-14

### Added

- 远程签名链接也使用 `vesselpdf://`：
  `server=<origin>&exp=...&sig=...` 由服务端生成；本机 resolver 不发送本地 token，
  直接访问该 origin 的 `/edit` 验签入口。
- HTTPS `/edit` 保留为浏览器 fallback；`create-edit-link.mjs` 同时输出两种形式。
- 新增“签名链接不携带 Bearer token”的单元测试；Flutter 测试增至 124 个。

## [0.4.39] - 2026-12-13

### Added

- `intent=view` 真正只读：通过只读链接打开时隐藏工具坞、不建立编辑会话、
  不产生笔迹，只允许缩放/平移，并显示“只读”状态。
- 跨设备链接的目标如果是本机类型或本机设备名，直接在本机打开，避免
  `本机 → 服务端 → 本机` 的无意义往返。
- 1 秒内相同 `(doc,page,target,intent)` 的重复链接去重，避免双击导致目标端重复打开。

## [0.4.38] - 2026-12-13

### Added

- 跨设备唤起状态回执：
  - 请求方查询 `GET /api/v1/control/requests/{id}`；
  - 目标客户端上报 `opened/editing/ended`；
  - Flutter 转发链接后轮询状态，显示“已打开/已开始编辑”。
- 控制请求记录保存 1 小时，带 TTL，避免无限增长。
- 编辑会话 `editing/ended` 状态与 `request_id` 关联，目标端关闭文档时可回报结束。

## [0.4.37] - 2026-12-13

### Added

- 跨设备链接唤起：`vesselpdf://open|edit?...&target=android|pc|ios|all|device-*`
  在同一套 URI 协议下解析；本机 resolver 通过服务端控制面转发到目标设备。
- 控制面 `POST /api/v1/control/open` 增加 `intent=edit|view`，命令下发时携带
  `target`/`intent`，目标客户端明确知道这是编辑请求。
- `GET /open` landing 保留 `target`/`intent` 并写入 `vesselpdf://` 链接。
- 新增 `vesselpdf://edit` 解析与跨设备链接测试。

## [0.4.36] - 2026-12-13

### Added

- 文档栏新增“已保存 / 保存中 / 待同步 / 保存失败”状态，直接反映服务端
  `BAKE_COMPLETED`，不再需要猜最后一笔是否落盘。
- 页面缩略图概览：按需加载服务端 `/crop` 低分辨率页面，点击跳页，当前页高亮。
- 手写验收清单 `docs/handwriting-acceptance.md`，覆盖真机、笔迹质量、掌压、
  保存和性能。
- 长直线笔迹回归测试（5000 点）与 121 个 Flutter 测试。

## [0.4.35] - 2026-12-13

### Added

- 显式编辑会话 HTTP API：
  - `POST /api/v1/docs/{doc_id}/sessions` 开始会话并返回 `state_vector`；
  - `POST /api/v1/sessions/{id}/heartbeat` 刷新 45 秒租约；
  - `POST /api/v1/sessions/{id}/end?flush=1` 最终同步、烘焙、保存 snapshot 后才返回；
  - 会话过期由服务端后台 flush，避免客户端异常退出时丢掉最后一笔。
- Flutter 客户端打开文档后自动 begin + heartbeat，关闭时调用 end(flush=true)；
  旧服务端没有会话端点时自动降级，不影响打开/书写。
- 规范深链 `vesselpdf://`，同时兼容旧 `inklayer://`；Windows 安装包、Android、
  iOS、Tauri 与 Web 解析全部更新。
- 服务端公开 `GET /open?doc=...&page=...` landing page：
  尝试唤起本地客户端，失败时提供下载/回退说明，不返回 PDF、不需要 token。
- 文档补充 URI 解析、编辑会话和资源面边界。

## [0.4.34] - 2026-12-13

### Fixed

- PDF 底图在打开、缩放或切换页面时闪白：当目标缩放级别的瓦片未齐时，
  优先绘制已缓存的完整较低 z 层；首次打开会额外预取一张低分辨率预览瓦片，
  等目标层完整后再原子切换。
- 外部修改触发的 manifest 刷新不再清空全部瓦片，也不再无条件重置缩放/平移；
  只有页面几何真正变化时才重新适配页面。
- 新增瓦片回退回归测试，Flutter 测试增至 120 个。

## [0.4.33] - 2026-12-13

### Fixed

- 应用内品牌图标与系统/安装包图标不一致：连接页、顶部栏和空文档页此前使用
  通用手势图标，现在统一使用 Vessel PDF 应用图标。
- 图标资源生成脚本的旧品牌描述与 favicon 无障碍标签更新为 Vessel PDF。

## [0.4.32] - 2026-12-13

### Changed

- 产品与 GitHub 仓库正式更名为 **Vessel PDF**（`AliceAuto/vessel-pdf`）。
- Windows 安装包、开始菜单/桌面快捷方式、卸载项、Android/iOS 显示名、
  Web/Tauri 标题统一为 Vessel PDF。
- 发布资产改名为 `VesselPDF_<version>_x64-setup.exe` 与
  `vessel-pdf-<version>-arm64.apk`。
- 新增旧 InkLayer 安装目录的迁移清理，避免升级后出现两份程序。

### Compatibility

- `app.inklayer.flutter`、`inklayer.v1`、`inklayer://`、`/NM inklayer_v1_*`、
  `/Info` 的 `InkLayerDocId`/`InkLayerRev`/`InkLayerSchema` 与 Rust crate 名保持不变，
  以保证已烘焙 PDF、已有客户端和更新通道兼容。

## [0.4.31] - 2026-12-13

### Fixed

- 手写笔点击浮动工具坞、同步错误条、文本提示条时，不再穿透到画布产生笔迹。
- 工具坞整个可见区域（含内边距与按钮间隙）现在吸收指针事件。
- 控制器在落笔/滚轮前增加浮动 UI 命中保护，防止平台重复投递事件。

### Tests

- 集成测试新增“受保护区域不创建活动笔迹”断言。
- Flutter 测试 119 个通过。

## [0.4.30] - 2026-12-13

### Changed

- 端侧预测自校准改为隔离区（`Isolate.run`）执行，不阻塞抬笔后的主线程。
- 参数搜索收敛为单一前导系数，同时作用于预测时长与前导上限，避免共线参数漂移。
- 使用最近 12 笔滑动窗口；前 9 笔拟合、最近 3 笔验证；训练误差需改善 >2%
  且验证误差不得恶化 >2% 才接受。
- 系数限制在 0.75–1.25；每笔最多保留 160 个采样点；按平台/DPR 本机持久化。
- 设置页增加“端侧自校准”状态与一键重置。

### Fixed

- 修复加载、保存、重置之间的竞态，重置后不会被迟到的旧结果覆盖。

## [0.4.28] - 2026-12-13

### Added

- 端侧预测自校准初版（本地近笔迹、有界参数、无上传）。
- 文本插入/编辑与两阶段撤销。
- 预测遥测（本地 JSONL，默认关闭）与离线回放工具。

## [0.4.21] - 2026-12-12

### Changed

- 移除 Android 原生笔迹覆盖层与重复的 Java 预测器，统一回 Flutter 输入/预测路径。
- 修复原生层导致的工具按钮吞事件、抬笔变粗、坐标偏移与预测缺失。

## [0.4.0] - 2026-12-11

### Added

- Flutter + Rust 原生客户端 MVP：Windows / Android 构建。
- PDF 512px 瓦片、缩放/平移、压感钢笔/荧光笔/马克笔、橡皮、撤销。
- `inklayer.v1` WebSocket、yrs CRDT 同步、离线状态持久化。
- 原生 `inklayer://` 深链、单实例与 Windows 前台激活。
- 服务端远程控制面：按设备/页码打开文档。

## [0.2.1] - 2026-12-12

### Added

- Tauri 桌面安装包与 Android arm64 包。
- 文档库、PDF 渲染、书写与同步的 WebView 版本。

## [0.1.0] - 2026-12-11

### Added

- Rust + Axum 服务端、yrs CRDT、增量 PDF 烘焙、pdfium 渲染池。
- 机器可读协议契约与架构决策记录。
- 坐标变换、笔迹几何、同步与烘焙测试基线。

[Unreleased]: https://github.com/AliceAuto/vessel-pdf/compare/v0.4.54...HEAD
[0.4.54]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.54
[0.4.53]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.53
[0.4.52]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.52
[0.4.51]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.51
[0.4.50]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.50
[0.4.49]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.49
[0.4.48]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.48
[0.4.47]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.47
[0.4.46]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.46
[0.4.45]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.45
[0.4.44]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.44
[0.4.43]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.43
[0.4.42]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.42
[0.4.41]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.41
[0.4.40]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.40
[0.4.39]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.39
[0.4.38]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.38
[0.4.37]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.37
[0.4.36]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.36
[0.4.35]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.35
[0.4.34]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.34
[0.4.33]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.33
[0.4.32]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.32
[0.4.31]: https://github.com/AliceAuto/vessel-pdf/releases/tag/v0.4.31
