# ADR-0003：增量段优先使用 XRef Stream，经典 xref 仅作兼容回退

- **状态**：Accepted
- **日期**：2026-12-11
- **上下文**：增量保存需要追加"新对象 + 新交叉引用表 + 新 trailer（含 `/Prev`）"。PDF 1.5 之后存在两种交叉引用形式：

| 形式 | 适用 | 特点 |
| --- | --- | --- |
| 经典 `xref` 表 + `trailer` | PDF 1.4 及更早 | 人类可读，偏移固定 10 位（单段 ≤ 10 GB） |
| XRef Stream（`/Type /XRef`） | PDF 1.5+ | 支持对象流、`/W` 可变宽度、偏移可超 10 位 |

现代 PDF（扫描件、Office 导出、Chromium 打印）绝大多数使用 XRef Stream。若对 XRef Stream 文件追加经典表，
部分阅读器（尤其是严格实现）在链式解析时会困惑；反之对老文件追加 XRef Stream 则是合法的（1.5+ 阅读器都支持），
但会让老阅读器无法打开。

## 决策

1. 解析时记录**最后一个交叉引用段的类型**（经典表 / XRef Stream / 混合 `/XRefStm`）。
2. 追加段使用与**最后一个段相同**的类型：
   - 有 `/XRefStm` 或 `/Type /XRef` → 写 XRef Stream；
   - 否则 → 写经典 `xref` 表。
3. XRef Stream 参数固定：`/W [1 8 2]`（type 1 B，offset 8 B，gen 2 B），FlateDecode，无 Predictor
   （预测器收益小、实现风险高；对象流本身已压缩）。
4. 条目集合：所有本轮新增/覆写对象 + XRef Stream 自身；`/Size = next_obj_no + 1`；
   `/Prev` 指向旧 `startxref`；`/Root`、`/Info`、`/ID` 从旧 trailer 继承并更新 `/Info`。
5. 覆写位于 ObjStm 内的对象（page、`/Info`）时，以**同对象号顶层对象**写出；新 xref 段 type-1 条目覆盖旧条目。
6. 实现自研 `serializer.rs`（`CountingWriter` 记录偏移），`lopdf` 仅用于解析与测试期重载校验
   （`lopdf::Document::save` 是全量重写，禁止进入写路径）。

## 后果

- ✅ 与 Acrobat / Preview / PDF.js / pdfium 的增量链兼容性最好。
- ✅ 大文件（> 4 GB 理论场景）偏移不溢出。
- ⚠️ 需要同时维护两种写段实现；用同一组黄金测试对两种基线文件各跑一遍（`tests/incremental_pdf.rs`）。
- ⚠️ 若文件被外部工具改写成另一种 xref 形式，下一轮以新观测到的最后段类型为准（不缓存旧决策）。

## 被否决的方案

| 方案 | 否决理由 |
| --- | --- |
| 一律 XRef Stream | PDF 1.4 老阅读器无法打开；且对老文件而言无收益 |
| 一律经典 xref | 偏移字段 10 位是硬约束；对现代文件兼容性差 |
| `lopdf` 全量重写 | O(file) 内存与 IO，违背铁律 3；100 MB 文件不可接受 |
| qpdf 子进程 | 外部依赖、无法流式、容器体积与故障面增加 |
