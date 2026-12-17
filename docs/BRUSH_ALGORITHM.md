# 手写笔刷算法调研：Notability / GoodNotes / Freenotes

> 结论先行：Notability、GoodNotes、Freenotes 的墨迹引擎都是闭源的，公开渠道没有它们
> 的确切算法参数。能查到的是它们暴露给用户的工具与设置（笔型、压感、稳定器、笔尖
> 形状等），以及 Apple Pencil / PencilKit / PDFKit 的公开能力。本项目据此**重构**了一套
> 原理相同、参数可调的自研墨迹引擎，而不是复制任何一家的私有代码或素材。

## 1. 三家可观察到的设计

### Notability
- 工具：圆珠笔（恒定粗细）、钢笔（粗细随压力/角度变化）、铅笔（压感 + 倾斜涂抹、
  矢量墨迹）、荧光笔（半透明、位于墨迹下方不压暗字迹）、橡皮擦（整笔 / 局部两种，
  整笔模式可只擦荧光笔）、套索、文本框；可保存常用工具组合（Favorites）。
- 12 档粗细、24 个默认颜色 + 自定义颜色；Apple Pencil Pro 挤压切换橡皮擦。
- 体验关键：低延迟、矢量笔画可无损缩放、荧光笔不遮挡下层墨迹。

### GoodNotes
- 钢笔工具三种笔型：**钢笔**（压感）、**圆珠笔**（无压感、恒定粗细）、**毛笔**
  （强压感，适合书法与标题）。
- 可调参数（官方支持文档）：笔尖锐度（Tip Sharpness）、压感灵敏度（Pressure
  Sensitivity）、笔尖扁平度（Tip Flatness）、笔画稳定器（Stroke Stabilization，
  平滑小抖动）；另有虚线/点线、粗细预设、画后停顿成形（Draw and Hold）。
- 橡皮擦、套索、形状、胶带、尺子、放大书写窗、收藏预设。

### Freenotes
- 闭源；压感笔、笔画稳定、防误触、套索、胶带、尺子、形状识别、无限画布、
  PDF 批注（高亮/下划线/评论）、手写 OCR 搜索、Apple Pencil Pro 低延迟。
- 免费版有笔记数量等限制，AI 功能为付费项——这也是自研一个无广告、无订阅、
  本地优先的 PDF 手写应用的动机。

## 2. 墨迹引擎的通用原理（重构依据）

一支“好写”的笔，本质是下面这条流水线，每一步都有明确的数学工具：

1. **高频采样**：Apple Pencil 每个触点带位置、时间戳、压力（force）、倾斜角
   （altitude）、方位角（azimuth）。用 `coalescedTouches` 拿到帧间合并的全部采样点，
   用 `predictedTouches` 画一小段预测线掩盖延迟——预测点只显示、不落盘。
2. **防抖滤波（稳定器）**：One Euro Filter。低速时强平滑去手抖，高速时自动降低
   平滑避免拖尾：
   `cutoff = minCutoff + beta * |dx/dt|`，`alpha = 1 / (1 + tau/dt)`，
   `tau = 1 / (2π·cutoff)`。位置与压力分别滤波。
3. **曲线重采样**：Catmull-Rom 样条按弧长等距重采样（步长约笔宽的 0.35 倍），
   同时插值压力/倾斜/速度，得到光滑且点数可控的中心线。
4. **宽度模型**：每点宽度由压力曲线、速度、方向共同决定（见第 3 节公式）。
5. **缎带多边形渲染**：沿中心线法线方向按半宽偏移出左右轮廓，拼成填充多边形；
   两端加圆帽并按“笔尖锐度”做收锋（taper），避免起笔/收笔的钝头。
6. **分层与缓存**：荧光笔永远先画（在墨迹下方）；已完成笔画渲染进缓存图，
   实时笔画单独绘制，保证长文档下依然跟手。
7. **矢量存储**：笔画存为带压力/倾斜/时间的点列（JSON），缩放、导出不糊；
   橡皮擦局部模式按点切分笔画，整笔模式按命中删除整笔。

Apple 官方 PencilKit 也是同一思路（`PKStrokePoint` 含 location / timeOffset /
size / opacity / force / azimuth / altitude），且 PDFKit 自 iOS 16 起提供
`PDFPageOverlayViewProvider`，可把手写画布作为覆盖层贴到每一页上。本项目没有直接
用 PencilKit 的现成笔刷，而是自研引擎以获得 GoodNotes 式的可调参数（稳定器、压感
曲线、笔尖角度/锐度、速度变细），覆盖层与 PDF 处理则用 PDFKit 官方机制。

## 3. 本项目的笔刷公式

记基础笔宽为 `W`，归一化压力 `p ∈ [0,1]`，速度 `v`（pt/s），笔画方向角 `θ`。

- **压感曲线**：`p' = p^γ`，γ 由“压感灵敏度”s∈[0,1] 映射：`γ = 1.6 - 1.05s`。
  灵敏度低时轻压更细、需要更用力才变粗；高时轻压即出粗线（接近毛笔）。
- **钢笔**：`width = W · (0.25 + 1.35p') · nib(θ) · vel(v)`
  - 笔尖方向因子 `nib(θ) = 0.30 + 0.70·|sin(θ - nibAngle)|`：扁笔尖与笔画方向
    垂直时最宽、平行时最细，这是钢笔/书法笔的粗细来源之一，nibAngle 可调。
  - 速度因子 `vel(v) = clamp(1.15 - v/2500, 0.55, 1.10)`（可关）：写快变细、
    停顿处墨迹堆积变粗。
- **圆珠笔**：`width = W · (0.92 + 0.08p)`，近恒定，适合日常速记。
- **铅笔**：`width = W · (0.55 + 0.75p') · (1 + 0.8·tilt)`，
  `alpha = 0.25 + 0.65p`，其中 `tilt = 1 - altitude/(π/2)`：越斜放笔杆越宽越淡
  （涂抹）；再叠加确定性随机颗粒（种子由笔画 ID 决定，导出与屏幕一致）模拟石墨质感。
- **荧光笔**：恒定宽 `W`、方头、`alpha = 0.38`、永远画在其他墨迹下方；
  轻微方向因子模拟扁头马克笔。
- **收锋**：起笔/收笔各在 `min(12pt, 笔画长×15%)` 内用 smoothstep 把宽度从
  `1 - 0.85·sharpness` 渐变到 1，sharpness 即“笔尖锐度”。
- **橡皮擦**：整笔模式删除被擦中（点到中心线距离 < 半径+半宽）的整笔，
  可选“仅擦荧光笔”；局部模式删除半径内的点并把笔画切成保留片段。

## 4. 默认参数（可直接在 App 内调）

| 工具 | 默认宽 | 颜色 | 说明 |
|---|---|---|---|
| 钢笔 | 2.2 pt | 近黑 #1C1C1E | 稳定器 35%、压感 55%、笔尖角 45°、锐度 60%、速度变细开 |
| 圆珠笔 | 1.8 pt | 蓝 #0A5CFF | 近恒定宽 |
| 铅笔 | 3.0 pt | 石墨 #3A3A3C | 倾斜涂抹 + 颗粒 |
| 荧光笔 | 14 pt | 黄 #FFD60A | alpha 0.38，下层渲染 |
| 橡皮擦 | 18 pt | — | 整笔/局部可切换 |

## 5. 参考来源

- GoodNotes 官方支持：Pen tool 的笔型与 Tip Sharpness / Pressure Sensitivity /
  Tip Flatness / Stroke Stabilization 设置
  https://support.goodnotes.com/hc/en-us/articles/7353756785679-Write-and-customize-ink-with-the-Pen-tool
- Apple PencilKit 文档（PKStrokePoint 字段、墨迹类型）
  https://developer.apple.com/documentation/pencilkit
- Apple WWDC22 “What's new in PDFKit”（页面覆盖层 + PencilKit 批注保存）
  https://developer.apple.com/videos/play/wwdc2022/10089/
- Freenotes App Store 页面（功能清单、闭源、内购）
  https://apps.apple.com/us/app/freenotes-ai-notes-taking/id6464237904
- 墨迹引擎通用原理综述（低延迟、压感/倾斜、Catmull-Rom 平滑、预测渲染）
  https://sodio.tech/blogs/how-to-make-an-app-like-notability
