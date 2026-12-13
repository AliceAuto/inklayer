# ADR-0004：`/Polygon` 同时提供 `/AP` 与 `/Vertices`+`/IC` 双通道

- **状态**：Accepted
- **日期**：2026-12-11
- **上下文**：铁律 2 要求外观流 `/AP` 以保证外部阅读器渲染。但不同阅读器对 `/Polygon` 的处理差异显著：

| 阅读器 | 行为 |
| --- | --- |
| Acrobat / Preview / pdfium | `/AP` 存在时直接绘制外观流；缺失时按 `/Vertices` 画描边，不填充 |
| PDF.js（Obsidian 内置） | `PolygonAnnotationElement` 读取 `/Vertices` 生成 SVG path，**不一定**使用 `/AP` |
| SumatraPDF（mupdf） | 优先 `/AP`；缺失时回退基础类型绘制 |

若只写 `/AP`，PDF.js 可能画出一个与笔锋无关的细线多边形；若只写 `/Vertices`，PDF.js 会描边而不填充，
丢失实心笔迹的视觉。两者都写并保持几何一致，是唯一能同时满足"任何阅读器都好看"的方案。

## 决策

每个笔画注释同时包含：

1. `/AP << /N <Form XObject> >>`：外观流，路径 = 轮廓多边形，`m/l/h/f` 填充，`/BBox` 精确贴合，
   高亮通过 `/ExtGState /ca /CA` 控制透明度。
2. `/Vertices`：与外观流相同的轮廓（Douglas-Peucker 简化到 ≤192 点，容差 0.15 pt），用于 PDF.js SVG 路径。
3. `/IC`：与填充色相同的内部颜色数组，使 PDF.js 的填充路径可见。
4. `/C`：描边色，作为最后的兜底。
5. `/Rect`：轮廓 bbox + 1 pt 外扩，`/BBox = [0 0 Rect.w Rect.h]`，外观流坐标 = 页坐标 − Rect 左下角。

## 后果

- ✅ PDF.js（Obsidian PDF++ / 原生 PDF 视图）与 Acrobat 系列视觉一致。
- ✅ `/Vertices` 保留可被第三方工具读取的几何语义（符合 ISO 32000 `/Polygon` 要求）。
- ⚠️ 注释体积约为仅 `/AP` 的 1.3–1.6 倍；192 点上限使其可控（单笔通常 20–80 点）。
- ⚠️ `/Vertices` 简化后与原轮廓存在 ≤0.15 pt 偏差；仅在 `/AP` 不可用时可见，可接受。
- ⚠️ PDF.js 的 SVG 路径不响应 `/CA` 透明度（高亮在 PDF.js 中可能偏实）；已在 `tool=highlighter` 时
  对 `/IC` 做白底预乘近似（`c' = 1 - alpha*(1-c)`），使两种渲染观感接近。

## 验证

`tests/incremental_pdf.rs` 与 `tests/fixtures/` 中的黄金语料：

1. 写入后 pdfium 重渲染，笔迹像素覆盖率 > 99%；
2. 枚举注释断言 `/NM` 前缀、`/Subtype`、`/AP`、`/Vertices`、`/Rect` 均存在且自洽；
3. 删除后 `/Annots` 无残留、`/NM` 不可再检索。
