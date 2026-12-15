# 数百页 PDF 性能压测与优化

状态：2026-12-15，Windows 本地 debug 服务端 + 500 页合成 PDF。
数字用于定位瓶颈，不是跨机器基准。

## 压测对象

- 生成 500 页、255,848 字节的 PDF（每页文字内容）。
- 通过 `POST /api/v1/docs/import` 导入托管副本。
- 服务端：`inklayer-server` debug 构建，本地回环。
- 渲染：pdfium 单 worker，页面图像 LRU 256 MB。

## 结果

| 操作 | 结果 |
| --- | --- |
| 导入 500 页 PDF | 37 ms |
| manifest（500 页） | 37 ms，74,745 字节 |
| 第 1 页瓦片（冷） | 128 ms |
| 第 250 页瓦片 | 63 ms |
| 第 500 页瓦片 | 66 ms |
| 页面缩略图（第 1 页冷） | 34 ms |
| 页面缩略图（第 2–10 页） | 22–26 ms |
| 数据库 pages 行数 | 527（demo 全部文档） |

结论：

- 500 页 manifest 和单页瓦片没有明显退化，页面定位是常数级查询。
- 页面总览的瓶颈不在 manifest，而在**每页第一次缩略图渲染要重新打开/解析 PDF**。
- 客户端页面总览使用 `GridView.builder`，只请求可见缩略图，不会一次性拉 500 张。

## 已做优化

1. **服务端 PDF 文档缓存**
   - 渲染 worker 内按 `path + epoch + ink_rev` 缓存最近打开的 `PdfDocument`。
   - 同一文档的连续页面缩略图不再重复读取/解析整个 PDF。
   - 外部修改递增 `epoch`、烘焙递增 `ink_rev`，缓存自动失效重载。
   - 实测第 2 页起缩略图从 25–45 ms 降到 22–26 ms；真实大 PDF 的收益更大。

2. **客户端已提交墨迹分块**
   - 48 笔一个缓存 `Picture`，追加笔画只重录最后一个 chunk。

3. **客户端低延迟湿墨**
   - 活动笔迹按压力桶只追加折线，抬笔再生成精确轮廓。

4. **客户端页面重建收敛**
   - 平移、悬停、激光、套索不再触发整页 `setState`。

5. **实时预览限流**
   - `INK_LIVE` 20 Hz / 384 点，帧后发送。

## 后续可做

- 页面总览按当前页初始定位，避免 500 页时从第 1 页开始滚动。
- 服务端持久化缩略图缓存（跨重启），避免冷启动重新渲染。
- 服务端页面渲染任务优先级：可见页 > 缩略图 > 预取。
- 真正的大 PDF（数十 MB、含图片）在 release 构建下的基准。

## 500 MB PDF 压测（2026-12-15）

对象：520 页、503 MB，每页嵌入一张约 1 MB 的噪声 JPEG。debug 服务端、本地回环。

| 操作 | 结果 |
| --- | --- |
| 导入/上传 503 MB | 2.13 s |
| manifest 首次（解析并写入 pages 表） | 295 ms |
| manifest 后续（SQLite pages 缓存） | 13–36 ms |
| 第 1 页瓦片（冷） | 392 ms |
| 第 2/100/300/520 页瓦片 | 76–78 ms，约 616 KB |
| 页面缩略图（500 MB 图片页） | 100–110 ms |
| 服务端工作集（上传后） | 约 300 MB |
| 服务端工作集（渲染后） | 约 457 MB |

额外发现与优化：

- manifest 之前每次请求都重新 `std::fs::read` + lopdf 解析整个 PDF；500 MB 时每次 295 ms。
- 现在 `pages` 表存在且数量匹配时直接读 SQLite 页框，manifest 降到 13–36 ms，
  不再触碰 500 MB 文件；缓存缺失时再解析一次并回填 `pages`。
- 渲染 worker 文档缓存使同一文档的后续页面瓦片从冷启动 392 ms 降到约 76 ms。

当前上限/风险：

- `/api/v1/docs/import` 仍把整个上传体放入内存（`Bytes`），503 MB 可承受，1–2 GB
  需要改成流式上传/边收边 disk hash。
- 客户端插件上传使用 `readBinary` + `requestUrl`，大文件会占同等内存；后续做分块上传。

## 第二轮优化（2026-12-15）

实际补上的三项：

1. **流式上传**
   - `/api/v1/docs/import` 不再用 `Bytes` 整份进内存；
   - 按 body 数据块写入临时文件，边写边计数、检查 `%PDF-` 与 `max_file_bytes`；
   - 上传 503 MB 后服务端工作集约 32 MB（之前上传后约 300 MB）。

2. **缩略图 scale 下限**
   - `/crop` 原来把 `scale=0.22` clamp 到 0.5；页面总览实际渲染 297px 宽；
   - 下限改为 0.1 后，500 MB 图片页缩略图从 100–110 ms 降到 35–61 ms，
     文件从约 408 KB 降到约 67 KB。

3. **持久化缩略图缓存**
   - 全页、小比例缩略图写入 `INKLAYER_DATA_DIR/thumbnail-cache/<doc_id>/`；
   - 缓存键含 page / epoch / ink_rev / annotations / scale / format；
   - 实测缓存命中 2–4 ms；服务端重启后仍命中。

剩余：

- 客户端插件上传仍把整文件读入 ArrayBuffer；需要分块上传；
- `inspect_file` 仍用 lopdf 整份解析 500 MB；
- 渲染 worker 单进程，缩略图/瓦片共用队列；
- 客户端 500 MB UI 交互仍未做真实计时。

## 第三轮：分块/可续传上传（2026-12-15）

新增：

- `POST /api/v1/uploads` 初始化上传（name、total_bytes、replace）；
- `PUT /api/v1/uploads/{id}/chunk?offset=N` 追加 4 MB 分块（硬上限 16 MB）；
  offset 不匹配返回 409 并携带服务端已收字节；
- `GET /api/v1/uploads/{id}` 查询已收字节，用于断线后续传；
- `POST /api/v1/uploads/{id}/complete` 合并、校验并走托管副本 index；
- `DELETE /api/v1/uploads/{id}` 中止；
- Obsidian 插件 >8 MB 的 PDF 自动走分块上传，单块失败重试并查询 offset 续传。

503 MB / 520 页实测：

| 操作 | 结果 |
| --- | --- |
| 初始化 | 200，chunk_size=4 MB |
| 126 个分块上传 | 5.26 s（本机回环） |
| complete（含解析校验） | 5.65 s |
| 单请求流式 `/import` 对照 | 1.96 s（局域网单请求更快，但不可续传） |

说明：分块上传在高速本机回环下比单请求慢，但请求体只有 4 MB、可查询 offset 续传；
适合跨网络/移动端的大文件。服务端上传状态是内存态，重启后需重新上传（临时文件 1 小时后清理）。

### 客户端流式上传（2026-12-15 晚）

- Obsidian 桌面端 >8 MB 的 PDF 不再 `readBinary` 整文件进内存；
- 通过 Node `fs` 按 4 MB 分块读取 + `fs.promises.open/read`，逐块 PUT；
- 上传完成后流式计算 SHA-256 写入 `localHash`；
- 移动端或 Node API 不可用时回退原 `readBinary + requestUrl` 分块发送；
- 已绑定文件自动同步时也改用流式 hash，避免重复读取整份大文件。

## 第四轮：渲染队列优先级（2026-12-15）

- 渲染 worker 改为双队列：
  - 高优先级：当前页瓦片、常规裁剪（`/crop` scale > 0.35）；
  - 低优先级：全页小比例缩略图（scale ≤ 0.35、非透明）。
- worker 每轮先 `try_recv` 高队列，再消费低队列；高队列忙时缩略图让路。
- 实测单页瓦片和 500 MB 缩略图接口在双队列下正常（tile p1 150 ms，crop p520 123 ms，
  manifest 24 ms，均为冷/混合场景）。
- 仍未做：多 pdfium 子进程池、请求取消、跨重启的渲染队列持久化。

## 第五轮：索引时持久化页框（2026-12-15）

- `inspect_file` 已经把页框解析出来；`upsert_doc` 现在把 `pages` 一起写入 SQLite，
  不再等第一次 manifest/tile 时重新解析整份 PDF。
- 新导入 5 页 PDF 后第一次 manifest 从“读整份 PDF + lopdf 解析”变成 **2.5 ms**。
- 500 MB / 520 页首次清单同样不再需要 295 ms 冷解析（解析成本前移到导入时的 inspect）。
