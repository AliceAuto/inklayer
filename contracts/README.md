# `contracts/` — 机器可读契约

`protocol.json` 是 `ARCHITECTURE.md` 的机器可读镜像，是**唯一允许出现魔法数字**的地方。

## 规则

1. 任何帧类型、错误码、限额、矩阵、几何参数、端点的修改，**先改这里**。
2. 然后运行：

   ```bash
   node scripts/gen-protocol.mjs      # 生成 packages/protocol/src/index.ts
   node scripts/contracts-check.mjs   # 校验 JSON 结构 + 生成物是否最新
   ```

3. 两侧代码通过生成物引用常量，禁止手抄数字：
   - TS：`import { FRAME_TYPES, ERROR_CODES } from "@inklayer/protocol"`
   - Rust：`server/src/ws/protocol.rs` 以 `include_str!` 读取本文件并在 `build.rs` 中校验关键值
     （Phase 2 落地；校验失败则编译失败）。

## 字段分组

| 分组 | 内容 |
| --- | --- |
| `meta` | 协议/CRDT/外观流版本 |
| `wire` | 帧头、帧类型、flags、错误码、关闭码、设备类型、能力位 |
| `crdt` | Y.Map 名称、笔画字段、点编码、墓碑策略 |
| `geometry` | 旋转矩阵、量化、perfect-freehand 参数 |
| `bake` | 防抖、硬上限、压实阈值、退避 |
| `tiles` / `crop` | 瓦片网格、裁剪默认值与上限 |
| `identity` | 哈希参数、`/NM` 前缀、`/Info` 键名 |
| `limits` | 所有协议级上限 |
| `deeplink` / `api` | URI scheme、Web 路由、端点模板 |

## 漂移检查

`scripts/contracts-check.mjs` 会：

1. 校验 JSON 结构（必填分组、帧类型值唯一、错误码不重复、矩阵数量为 4、限额为正）；
2. 在内存中重新生成 `packages/protocol/src/index.ts`，与磁盘文件逐字节比较；
3. 校验 `ARCHITECTURE.md` 中声明的关键常量与 JSON 一致（帧头 16 B、payload 8 MiB、
   `/NM` 前缀、防抖 3 s/10 s、深链接 1.8 s、15% padding）；
4. 任何一项失败以非 0 退出。

CI 在每次 PR 上运行该脚本；不通过则禁止合并。
