# Markable — iPad PDF 手写批注

**作者 / Author:** Lou (real-reb)
**仓库 / Repository:** https://github.com/real-reb/inkpage-ipad
**版权 / Copyright:** © 2026 Lou (real-reb). All rights reserved.
未经版权人书面许可，禁止商用、复制、分发与修改；专有许可详见 [LICENSE](LICENSE)。

> ⚠️ 专有软件，保留所有权利：未经版权人书面许可，禁止商用、复制、分发与修改。详见 [LICENSE](LICENSE)。

一个本地优先、无广告、无订阅的 iPad 手写应用：导入 PDF 或新建笔记，用
**钢笔 / 圆珠笔 / 铅笔 / 荧光笔 / 橡皮擦**批注，导出带批注的 PDF。
笔刷与功能设计参考 Notability、GoodNotes、Freenotes 的公开行为重构，
算法细节见 [`docs/BRUSH_ALGORITHM.md`](docs/BRUSH_ALGORITHM.md)。

## 功能（v1.1）

- **套索选择**（GoodNotes 式）：圈选笔画/文本/图片/胶带，拖动移动，
  操作栏可删除、复制、改色、缩放
- **文本框**：点按添加/编辑，字号、颜色、粗体可调
- **形状**：直线、箭头、矩形、椭圆、三角；手绘后停顿自动吸附成规整形状
- **图片插入**：从照片图库插入，套索可移动缩放
- **胶带**：涂抹遮盖答案，点按揭示/隐藏（背单词、刷题）
- **页面缩略图侧栏**、复制当前页（含批注）
- **录音笔记**：边写边录，回放时同步高亮当时写下的笔画
- **搜索**：PDF 文本搜索 + 手写内容 OCR 识别搜索（中文/英文）
- **导出选项**：批注 PDF 全部页 / 当前页、当前页 PNG、原文件 PDF

- **工具**：钢笔（压感 + 笔尖方向 + 速度变细）、圆珠笔（恒定宽）、铅笔
  （压感 + 倾斜涂抹 + 石墨颗粒）、荧光笔（半透明、永远在墨迹下方）、
  橡皮擦（整笔 / 局部、可选仅擦荧光笔）、手型（滚动缩放）
- **手感参数**：笔画稳定器（One Euro 滤波）、压感灵敏度、笔尖锐度、
  钢笔笔尖角度、速度变细开关；每种工具独立颜色与粗细，3 个收藏笔预设
  （点按切换、长按保存）
- **输入**：Apple Pencil 书写、手指滚动/缩放（防误触）；可选手指书写；
  双击 Pencil 切换橡皮擦，Pencil Pro 挤压按住为橡皮擦、松开返回
- **PDF**：导入（文件 App / 分享“用 Markable 打开”）、连续滚动、缩放、页码跳转、
  添加空白页、删除页、清空本页批注、纸张模板（空白/横线/方格/点阵）
- **数据**：矢量墨迹（带压力/倾斜/时间）自动保存到本机，缩放导出不糊；
  导出为扁平化 PDF（原文 + 模板 + 批注合成，任何阅读器可看）
- **撤销/重做**、深色模式适配、iPad 横竖屏

系统要求：iPadOS 16.0 或更高（PDF 页面覆盖层 API 的最低版本）。

## 怎么得到可安装的 IPA

iOS 应用必须在 macOS 上用 Xcode 编译，并用证书签名后才能安装。
本仓库提供两条路，产物都是**未签名 IPA**，再用爱思助手以你自己的
Apple ID 签名安装：

### 路线 A：GitHub Actions 云端编译（不需要 Mac）

1. 把本目录推到一个 GitHub 仓库（公开仓库的 macOS runner 免费）。
2. 打开仓库的 **Actions → Build unsigned IPA → Run workflow**
   （推到 `main` 分支也会自动触发）。
3. 构建完成后在该次运行的 **Artifacts** 里下载 `InkPage-unsigned-ipa`，
   解压得到 `InkPage-unsigned.ipa`。

### 路线 B：本地 Mac 编译

```bash
brew install xcodegen
./scripts/build-unsigned-ipa.sh
# 产物: build/InkPage-unsigned.ipa
```

也可以 `xcodegen generate` 后用 Xcode 打开 `InkPage.xcodeproj`，
在 Signing & Capabilities 里选你的个人团队直接真机运行。

## 用爱思助手签名安装

1. 电脑安装爱思助手，数据线连接 iPad 并在 iPad 上点“信任”。
2. 打开爱思助手的 **IPA 签名** 功能，导入 `InkPage-unsigned.ipa`。
3. 用**你自己的 Apple ID** 生成个人证书并签名，然后安装到 iPad。
   不要把 Apple ID 密码发给任何人，也不要用陌生人的共享账号。
4. 首次打开若提示未受信任：iPad **设置 → 通用 → VPN 与设备管理**，
   信任对应的开发者描述文件。
5. **免费个人证书约 7 天有效**，到期应用打不开是正常现象（Apple 的机制，
   不是爱思助手的限制）：重新连接电脑，用爱思助手重签并覆盖安装即可，
   数据一般保留。付费开发者账号可延长到约一年。

常见问题：

- **签名失败 / App ID 冲突**：把 `project.yml` 里的
  `PRODUCT_BUNDLE_IDENTIFIER` 改成你自己的唯一值（如 `com.你的名字.inkpage`）
  后重新编译；爱思助手签名时也可能要求修改 Bundle ID，保持一致即可。
- **装上闪退**：先确认 iPadOS ≥ 16；再确认签名没过期（重签一次）。
- **免费账号装不了更多自签应用**：免费 Apple ID 同时可签的应用数量有限，
  删掉不用的自签应用再试。

## 项目结构

```
InkPage/
  App/        SwiftUI 入口
  Models/     工具、笔画、文档数据模型（Codable 矢量墨迹）
  Engine/     BrushMath（One Euro / Catmull-Rom / 宽度模型 / 缎带多边形）
              StrokeRenderer（屏幕与导出共用渲染）、EraserEngine
  Views/      书库、编辑器工具栏、PDF 覆盖层画布、笔刷设置
  Services/   DocumentStore（本地书库、导入、页面操作、扁平化导出）
docs/BRUSH_ALGORITHM.md   笔刷算法调研与公式
.github/workflows/        云端编译未签名 IPA
scripts/                  本地 Mac 编译脚本
project.yml               XcodeGen 工程定义（.xcodeproj 由它生成，不入库）
```

## 已知限制与下一步

- 导出为扁平化 PDF：批注与原文合成一层，原文文字层不保留（原文件不受影响）。
- 暂无套索、形状识别、文本框、手写转文字、录音同步；可在 v2 加入。
- 旋转过的 PDF 页面（90°/270°）批注位置可能偏移，普通竖版 PDF 不受影响。
- 本代码在无 Xcode 的环境中编写，未做真机编译验证；首次云端构建若报错，
  把 Actions 日志发回来即可修复。
