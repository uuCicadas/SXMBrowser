# SXM Browser 项目进展评估与演进规划报告

当前版本：**`v3.0.0`**（Build 99，工作分支 `feat/v3.0.0`；已完成 M1–M4 数据可靠性底座、渲染与 IO 性能引擎、多窗口架构与系统集成、纯 Swift 动态原生 UI 全面重构）。  
实测验证（来自 [`design/v3.0-plan.md`](design/v3.0-plan.md) M2–M4 基线记录）：**≥ 450 项自动化测试通过**（M4 基线 **450/450** 全绿：[`SXMBrowserCoreTests`](native/SXMBrowserNative/Tests/SXMBrowserCoreTests) 87 项 + [`SXMBrowserAppCoreTests`](native/SXMBrowserNative/Tests/SXMBrowserAppCoreTests) 267 项 + [`SXMBrowserNativeUITests`](native/SXMBrowserNative/Tests/SXMBrowserNativeUITests) 96 项，M5 回归测试持续扩充并待封版验证）；512² 首帧渲染中位数 **`4.404 ms`** / 缩略图 **`2.196 ms`**，64 MP 极限文件峰值内存 **`514.94 MiB`**，1,000 `.sxm` + 3,000 `.dat` 目录主线程阻塞 **`< 43 ms`**，[`AppModel.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel.swift) 精简至 **`572` 行**（`< 600` 行），[`SXMBrowserSmoke`](native/SXMBrowserNative/Sources/SXMBrowserSmoke/main.swift) 标准样例（6 个 `.sxm` + 18 个 `.dat`，0 问题）与 6/6 调色板全部通过。

---

## 一、产品定位与核心准则（Product Positioning）

### 1.1 核心定位：纯粹的原生高速数据监看器（Pure Data Monitor）

**SXM Browser** 定位为专注 Nanonis 扫描探针显微实验数据（`.sxm` 扫描图与 `.dat` 点谱）的 **macOS 原生高速只读数据监看与分拣工具**——类似摄影工作流中的 Raw 样片监看台（Photo Mechanic 角色）：服务于实验人员在机台旁实时看片、快速核对物理采集参数、高保真预览原始形貌与谱线，以及高效筛选打标归档。

```mermaid
flowchart LR
    Instrument["Nanonis 实验采集
    (.sxm / .dat 原始落盘)"] --> Monitor["SXM Browser（本项目定位）
    高速只读监看 · 实时跟片 · 筛选打标"]
    Monitor --> Downstream["下游专业分析与制图工具
    (Gwyddion / SpectraFox / Python / Igor)"]
```

### 1.2 明确边界：有所为，有所不为（Non-Goals）

> [!IMPORTANT]
> 为保持代码精简、启动与切图极致轻快、界面纯粹无干扰，项目明确划定以下边界：
> - **不负责论文级排版出图**：不做烧录比例尺、Colorbar 色条、字体标注或谱点叠加的排版合成面板，不做 PDF/SVG/DPI 出版级制图导出（仅保留纯净像素级 sRGB PNG 快速导出供即时沟通）。
> - **不负责修图与重度科学后处理**：不做去划痕（Scar removal）、任意多项式背景修平、2D FFT 滤波与倒空间测量、任意方向高度截线（Line Profile）测量、Savitzky–Golay 平滑或数值微分分峰。
> - **绝不改写原始实验数据**：所有显示增强（如 `Plane linear fit`、`Subtract linear fit`、色阶拉伸）均为内存态实时监看滤镜，原始 `.sxm` / `.dat` 文件保持 100% 只读（仅支持用户显式确认移入系统废纸篓）。

### 1.3 三大演进目标支柱

后续全部开发工作严格收敛并落实到以下三个维度：

1. **数据可靠性（Data Reliability）**：空间方向、物理通道语义与色彩还原零失真；异常/停扫/截断文件安全兜底不崩溃；目录动态变化与元数据持久化严谨无损。
2. **程序性能优化（Performance & Responsiveness）**：消除全局无效重绘与冗余内存驻留；千级文件目录秒级检索、视口缩略图即时出图、单击与分栏拖拽零延迟跟手。
3. **UI 全面美观（Comprehensive UI Aesthetics）**：贯彻 macOS 14+ 原生视觉体系，画面留白克制、信息层级清晰、深浅色模式和谐、微交互细腻统一。

---

## 二、架构基线与已完成项目（Completed Progress）

### 2.1 当前总体架构基线

项目已稳定运行于 **纯原生 macOS 14+ 架构（Swift 6.0 + SwiftUI/AppKit + CoreAnimation + Accelerate + `@Observable`）**，Swift 源码总计 **86 个文件 / 40,788 行**（涵盖 4 个核心模块与 2 个验收工具，另有 3 个自动化测试目标、M4 基线 450 项测试）：

```mermaid
flowchart TD
    subgraph AppLayer["SXMBrowserNative (Executable Target, 1 文件, 320 LOC)"]
        AppEntry["SXMBrowserNativeApp.swift (@main 入口 / 多窗 WindowGroup / @FocusedValue 菜单 / AppTerminationDelegate)"]
    end

    subgraph UILayer["SXMBrowserNativeUI (Library Target, 33 文件, 23,115 LOC)"]
        AppModel["AppModel.swift (572 LOC 组合根) + SharedAppServices (每窗独立实例)"]
        Controllers["@Observable 域控制器
        DatasetSession / Selection / ImageViewer / Spectroscopy / TagAndDeletion
        DatasetMetadataTransfer / ThumbnailPipeline / SpectroscopyCurvePipeline / DatasetFolderWatcher"]
        Views["Views/ 按域模块化视图
        Root (纯 Swift 动态 AppTheme / bgStage) / Sidebar (全高 List) / Grid (SXMCardSummary)
        Inspector (3 标签 .grouped + 横向 LUT 直方图) / SingleViewer (滚轮缩放 / 屏幕色条 / 悬停读数) / Spectroscopy"]
        Bridges["NativeBrowserSplitView (allowsFullHeightLayout) / InstantClickOverlay / LayerImageView / ScreenScaleBar"]
    end

    subgraph AppCoreLayer["SXMBrowserAppCore (Library Target, 41 文件, 11,947 LOC, 0 AppKit)"]
        RenderCoord["RenderCoordinator (单飞渲染 + processedSample 零拷贝采样) + RequestGate"]
        Cache["MatrixLoadCache (.primary / .ephemeral 隔离 & 优先级转发) + ByteLRUCache + AsyncLimiter"]
        MetaStore["DatasetMetadataStore (mtime/size 缓存 + NSFileCoordinator + 损坏重建) + Transfer + ImportPlanner"]
        DomainState["SelectionState / ScanCoordinateTransform / ViewerTransform / SpectroscopyPresentation
        ScientificPlotTicks / InspectorMetadata (SXMCardSummary + Δf) / ManualSpectrumAssociations / BrowserKeyboardRouting"]
    end

    subgraph CoreLayer["SXMBrowserCore (Core Target, 9 文件, 4,124 LOC, 0 AppKit)"]
        Parsers["SXMParser (pread 零拷贝 + O(n) 增量扫头) + SpectroscopyParser (TaskGroup 读头) + POSIXDateParser"]
        Renderer["SXMRenderer (fastMinMax / Quickselect / 4096 LUT + vDSP 着色 / 零拷贝 CGDataProvider)"]
        Palettes["PaletteStore + PaletteLookup + palettes.json (6 套 257-stop 调色板：新增 Gwyddion / Coolwarm)"]
    end

    subgraph Tooling["质量门禁与发布脚本 (scripts/)"]
        Smoke["SXMBrowserSmoke (513 LOC, 标准样例契约)"]
        Bench["SXMBrowserBenchmark (769 LOC, 500x512x512 性能门禁)"]
        Checkpoints["version / backup / milestone / clean_builds (事务级备份与清理)"]
    end

    AppEntry --> AppModel
    AppEntry --> Views
    Views --> AppModel
    Views --> Controllers
    Views --> Bridges
    AppModel --> Controllers
    AppModel --> RenderCoord
    AppModel --> MetaStore
    AppModel --> DomainState
    ThumbnailPipeline --> Cache
    RenderCoord --> Cache
    RenderCoord --> Renderer
    RenderCoord --> Parsers
    Renderer --> Palettes
    Smoke --> CoreLayer
    Bench --> CoreLayer
```

**已沉淀的核心技术资产**：
- **数值与采样可靠性**：[`planeLinearFit`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift) 与 [`lineLinearFit`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift) 采用坐标归一化与 `Double` 中心化正规方程求解，保留皮米级原子台阶残差；`SXMParser` 全程基于 `pread` 文件描述符读取（严禁 `mmap`），配合 `O(n)` 增量 `[0x1a, 0x04]` 扫头与 UTF-8/ISO-Latin1 解码；`.dat` 解析在非目标辅助列允许 `Double.nan` 并在绘图阶段按 `(X, Y)` 断线重提。
- **极速渲染与缓存管线**：`fastMinMax` + Welford/分块可取消 Quickselect、4,096 项预打包 RGBA8888 LUT (`PaletteLookup`) + `Accelerate` (`vDSP`) 向量化着色、零拷贝 `CGDataProvider` 出图；`MatrixLoadCache` 隔离 `.primary`（512 MiB 主视图 LRU）与 `.ephemeral`（缩略图）预算并实现调用者优先级转发；`TaskGroup` 并发仅读 `.dat` 头与按需 `SpectroscopyCurvePipeline` 支撑千级目录流畅打开。
- **6 套 257-stop 科学监看色标**：保留 `Dusk Violet`（STM 默认）、`Ink Violet`、`Ember` 与 `Basic gray`（AFM/`Δf` 默认），并新增 257-stop `Gwyddion` 与发散色带 `Coolwarm`，支持单图或同类通道作用域实时切换。
- **多窗口隔离与系统集成**：每窗口独立 [`AppModel`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel.swift)（`572` LOC）+ `SharedAppServices` 共享缓存与 [`DatasetMetadataStore`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/DatasetMetadataStore.swift)（带 `(mtime, fileSize)` 缓存、`NSFileCoordinator` 保护及损坏备份重建）；支持 `.sxm`/`.dat` UTI 与 `application(_:open:)` 冷启动缓冲、FSEvents [`DatasetFolderWatcher`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/DatasetFolderWatcher.swift)（250 ms×2 稳定性与半写保护）、Sheet 删图确认与 `UndoManager`/Toast 无损还原、跨文件标尺锁定（`⌘L`）及 `⌥1–9` 快捷打标。
- **纯 Swift 动态设计系统与原生 UI**：纯 Swift `NSColor(name:dynamicProvider:)` 动态令牌适配 Light / Dark / High Contrast，统一中性舞台 `bgStage`，全高 `NSSplitViewController` 原生 `List(selection:)` 侧栏（`28×28` 缩略图与实时监听状态栏）、3 标签分组 Inspector（保留 `Δf Min/Max`）、横向 LUT 直方图（`Log Y` + VoiceOver 手柄）、光标锚定滚轮缩放、可选屏幕色条与默认关闭的 `(x, y, z)` 悬停读数条（由 `RenderCoordinator.processedSample` 零额外内存直读，绝不污染纯 PNG 导出）。

### 2.2 阶段零（`v2.4.1`–`v2.4.2`）已完成项目清单

截至 Build 93，**原审查报告中的全部 P0 缺陷（5/5）及基础可靠性优化均已交付验收**：

| 原编号 | 类别 | 已完成内容与代码落点 | 完成版本 |
| :--- | :--- | :--- | :--- |
| **D1 (P0)** | 数据可靠性 | **`:SCAN_DIR: up` 空间手性校准**：[`SXMParser.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMParser.swift) 解码阶段将向上扫描归一化为物理 `+Y` 朝上；[`SXMModels.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMModels.swift) 改为精确词元匹配；同步统一 [`ScanCoordinateTransform`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/ScanCoordinateTransform.swift) Y 轴映射并补齐回归测试 | `v2.4.1` (Build 92) |
| **D2 (P0)** | 数据可靠性 | **物理通道分类与默认处理校准**：[`SXMModels.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMModels.swift) 细分为 `.topography` / `.conductanceOrCurrent` / `.afm`，仅形貌高度通道（`Z` / `Height` / `Topography`）默认 `.planeLinear`，电导/电流与 AFM 保持 `.raw`，消除人为梯度伪影 | `v2.4.1` (Build 92) |
| **D3 (P0)** | 可靠性 / 性能 | **全链路显式 sRGB 与线程安全缩略图缩放**：[`SXMRender.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift) 统一绑定 `CGColorSpace.sRGB`，PNG 直出 `NSBitmapImageRep(cgImage:)`；移除后台 `NSImage.lockFocus()`，改为有限值箱式下采样 `downsampleMatrix` + `CGContext` 缩放 | `v2.4.1` (Build 92) |
| **D4 (P0)** | UI 交互 | **`ScaleField` 缓冲输入与 SI 工程后缀解析**：[`InspectorView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift) 采用 `@FocusState` + `draftText` 隔离输入态，提交/失焦时通过 [`SpectroscopyParser.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyParser.swift) `parseEngineeringDouble` 解析 `p`/`n`/`u`/`m` 等后缀与科学计数法 | `v2.4.1` (Build 92) |
| **D5 (P0)** | UI 交互 | **应用内右键 `Open` 与 `Cmd+A` 焦点分流**：右键 `Open` 改为应用内选中并切至 Single 视图；原 `AppModel+TagsAndDeletion.swift`（现 [`TagAndDeletionController.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/TagAndDeletionController.swift)）`selectAll` 识别 `NSText` 第一响应者优先全选输入框文本 | `v2.4.1` (Build 92) |
| **D6 局部** | 性能优化 | **空搜索词短路优化**：[`DatasetSessionController.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/DatasetSessionController.swift) 在搜索词为空时直接返回候选集，消除无搜索时的 `O(F × S)` 谱图关联遍历 | `v2.4.1` (Build 92) |
| **D7 局部 (P1)** | 性能 / 并发 | **`AsyncLimiter` 取消安全与缩略图失效完善**：重构 [`AsyncLimiter.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/AsyncLimiter.swift) 消除取消早于入队的挂起竞态；[`ThumbnailPipeline.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ThumbnailPipeline.swift) 支持多等待者引用计数取消传播及 `modifiedTime` 缓存键失效 | `v2.4.1` (Build 92) |
| **D8 (P1)** | 可靠性 / 性能 | **`.dat` 大文件/二进制护栏与日期解析缓存**：[`SpectroscopyParser.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyParser.swift) 增加 64 MiB 上限与 256 KiB 头部预检（拦截二进制 NUL 与无 `[DATA]` 文件）；新增锁保护的 [`POSIXDateParser.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/POSIXDateParser.swift) 复用 `DateFormatter` | `v2.4.1` (Build 92) |
| **D10 局部** | UI 美观 / 可靠 | **画布滤波、比例尺阴影、光标栈与删除元数据清理**：`LayerImageView` 启用 `.linear` 缩小滤波消除摩尔纹；`ScreenScaleBar` 增加双层暗色阴影适配亮底；`CursorModifier` 在 `onDisappear` 自动平衡 `NSCursor` 栈；批量删文件合并清缓存并同步清理孤儿 `manualAssociations` 与 `spectrumAxisPreferences` | `v2.4.1` (Build 92) |
| **D11 & D13** | 工程卫生 | **构建缓存治理与文档/分支同步**：新增 [`clean_builds.command`](scripts/clean_builds.command) 清空历史 `.build*` 缓存目录；补齐 [`test_all.command`](scripts/test_all.command) 缓存环境变量；同步更新 [README.md](README.md) | `v2.4.1`–`v2.4.2` |
| **色标精炼** | UI 美观 | **新增 `Ember` 暖铜调色板并收敛色标库**：引入符合经典 STM 审美语汇的 `Ember`（257-stop OKLCh），退役旧 `Flame` 与 `Deep Blue` 并平滑回退历史偏好 | `v2.4.2` (Build 93) |

### 2.3 阶段一（`v2.5.0` / Build 94）架构瘦身与极致性能打磨已完成项目

截至 Build 94，**架构瘦身、内存减半、`@Observable` 模块解耦与极速网格交互全部完成交付**：

| 原编号 | 类别 | 已完成内容与代码落点 | 完成版本 |
| :--- | :--- | :--- | :--- |
| **D9** | 性能 / 瘦身 | **清退死代码并减少 50% 活动大图矩阵内存**：移除 [`RenderCoordinator.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/RenderCoordinator.swift) 中 `ProcessedPayload.source` 与 `ProbePixelValues`，删除废弃文件 `ProbeReading.swift`、`ResponsivePaneLayout.swift` 及残留 `probeReading` / `manuallyAssignedSXMIDBySpectrumID` / `manualTargetPathByDATPath` 状态；抽出 [`ScanCoordinateTransform.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/ScanCoordinateTransform.swift) 专职服务 `.dat` 测量坐标映射 | `v2.5.0` (Build 94) |
| **D6 & D12** | 架构 / 性能 | **模块拆分、`@Observable` 域控制器与派生列表缓存**：通过 [`Package.swift`](native/SXMBrowserNative/Package.swift) 将 UI 编排拆入 `SXMBrowserNativeUI`（保留极薄 `@main` 入口 [`SXMBrowserNativeApp.swift`](native/SXMBrowserNative/Sources/SXMBrowserNative/SXMBrowserNativeApp.swift)）并新增 `@MainActor` 测试目标 [`SXMBrowserNativeUITests`](native/SXMBrowserNative/Tests/SXMBrowserNativeUITests)；将 `AppModel` 迁移为 macOS 14 `@Observable` 组合 [`DatasetSessionController`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/DatasetSessionController.swift)、[`ImageViewerController`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ImageViewerController.swift)、[`SpectroscopyController`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/SpectroscopyController.swift) 与 [`ThumbnailPipeline`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ThumbnailPipeline.swift)；为 `sortedFiles` / `visibleFiles` / `visibleDisplayItems` / `files(forTagID:)` 建立版本号驱动 O(1) 缓存；将原 `Views.swift` 拆分为 `Views/{Root,Sidebar,Grid,Inspector,SingleViewer,Spectroscopy}/` 并抽出 `SidebarStatusFooter` | `v2.5.0` (Build 94) |
| **D7 & D10** | 并发 / 交互 | **视口优先缩略图调度、零延迟单击与后台废纸篓清理**：[`AsyncLimiter.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/AsyncLimiter.swift) 新增 `.lifo` 排队模式并在 [`ThumbnailPipeline.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ThumbnailPipeline.swift) 启用（`limit: 4, order: .lifo`）；[`ThumbnailCard.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift) 采用 AppKit [`InstantClickOverlay.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/InstantClickOverlay.swift) (`GridCardClickAction.resolve`) 消除双击判定导致的 `~250ms` 单击迟滞；原 `AppModel+TagsAndDeletion.swift`（现 [`TagAndDeletionController.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/TagAndDeletionController.swift)）将 `FileManager.default.trashItem` 移至后台执行并引入 `isDeletingFiles` 并发忙锁与跨会话防护 | `v2.5.0` (Build 94) |

### 2.4 阶段一收官与阶段二（`v2.5.1`–`v2.6.0`）已完成项目清单

截至 Build 97，**无极直方图拖拽、关窗退出、Dark/Light 科学绘图、`NaN` 停扫底板、Inspector 参数卡片、2D 网格导航、主分支合入与系统应用同步均已交付验收**：

| 类别 | 已完成内容与代码落点 | 完成版本 |
| :--- | :--- | :--- |
| **生命周期与无极色阶** | 新增 `@MainActor AppTerminationDelegate` 实现关窗即退；[`ImageViewerController.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ImageViewerController.swift) `updateScale(min:max:)` 采用同矩阵原地保帧与单飞合并调度，[`PaletteStore.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/PaletteStore.swift) 提供 `PaletteLookup` O(1) 均匀查表着色与 `Gradient` 色条重绘 | `v2.5.1` (Build 95) |
| **深浅色主题与 `NaN` 棋盘底板** | [`AppTheme.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift) 定义深浅色面板/网格/直方图颜色令牌与 `MissingDataBackdrop`；[`SXMModels.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMModels.swift) 与 [`SXMRender.swift`](native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift) 新增 `transparentMissingValues`（单图与缩略图呈现透明棋盘格，PNG 导出保持不透明 sRGB） | `v2.6.0` (Build 96) |
| **科学绘图、直方图与比例尺** | 新增 [`ScientificPlotTicks.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/ScientificPlotTicks.swift) 计算 `1-2-5` 刻度，[`SpectroscopyPlotView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Spectroscopy/SpectroscopyPlotView.swift) 与 [`HistogramView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/HistogramView.swift) 适配深浅色模式及 7 号槽对比度替代色；[`PaletteStrip.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/PaletteStrip.swift) 改为 `LinearGradient`，[`ScreenScaleBar.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/SingleViewer/ScreenScaleBar.swift) 增加端线与对比描边 | `v2.6.0` (Build 96) |
| **Inspector 参数卡片与可检索 Header** | [`InspectorMetadata.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/InspectorMetadata.swift) 结构化解析偏压、反馈状态、Setpoint、扫描速度、温度、耗时与备注；[`InspectorView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift) 展示 `Acquisition & File` 2×3 卡片、可搜索 `Raw Header` 折叠区及网格模式紧凑提示条 | `v2.6.0` (Build 96) |
| **2D 混排网格导航与图例同步** | [`AdaptiveGridLayout.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/AdaptiveGridLayout.swift) 新增 `AdaptiveGridNavigation.targetFileID` 并接入 `AppModel.moveSelectionForArrow` 保障 `.sxm`/`.dat` 混排网格二维方向键导航；[`SingleSpectroscopyDrawer.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/SingleViewer/SingleSpectroscopyDrawer.swift) 修复 `SpectroscopyLegend.==` | `v2.6.0` (Build 96) |
| **分支合入与系统应用同步** | 将 `codex/sxm-ui-2.6` 快进合入 `main` 分支，同步 `README.md` / `ROADMAP.md` 架构行数基线，将签名后的 `2.6.0`（Build 97）安装至 `/Applications/SXM Browser.app` 并保留 `v2.5.1`（Build 95）备份链路 | `v2.6.0` (Build 97) |

### 2.5 阶段三（`v3.0.0` / Build 99，M1–M4 已交付）全量可靠性、性能、多窗口与原生 UI 重构

截至 `v3.0.0` M4（详见 [`design/v3.0-plan.md`](design/v3.0-plan.md)），审查计划中的全部 **46 项优化（`C-01~C-12`、`S-01~S-12`、`U-01~U-17`、`X-01~X-04`）**、遗留项 **D10 / D12** 及 **3 处隐藏缺陷（`H-01~H-03`）** 已完成并经自动化测试验证（M5 负责 `C-13` 补全与封版门禁）：

| 波次 | 核心交付与代码落点 | 实测基线 |
| :--- | :--- | :--- |
| **M1 · 数据可靠性底座** | `C-01~C-03`（标签迁移 `.completedWithIssues`、损坏备份重建、辅助列 `NaN` 保留）、`C-10~C-12`（`(mtime, fileSize)` 缓存、`O(n)` 扫头、Core/AppCore 零 `AppKit`）、`S-10`、`U-13`（`AppTheme.formattedSI`）、`U-16`（新增 257-stop `gwyddion`/`coolwarm`，AFM 保留 `Basic gray`）与 `H-01/H-02` | 354/354 测试全绿；Smoke 6/6；0 `AppKit` |
| **M2 · 渲染与 IO 性能** | `C-04~C-09`（`fastMinMax`/Quickselect、4,096 LUT + `Accelerate` vDSP、`MatrixLoadCache` 优先级转发与 `.primary`/`.ephemeral` 隔离、`pread` 定向直写 + 零拷贝 `CGDataProvider`、`TaskGroup` `.dat` 并发读头 + `SpectroscopyCurvePipeline`）及 `S-02/S-03` | 380/380 全绿；512² 首帧 `4.404 ms` / 缩略图 `2.196 ms`；64 MP `514.94 MiB`；千级目录 `< 43 ms` |
| **M3 · 架构与系统集成** | `S-01`（零闪白占位 + `>80 ms` 延迟进度 + `±1` 预取）、`S-04~S-09`/`S-11~S-12`（`SelectionController`、`AppModel` `< 600` LOC、每窗独立 `AppModel` + `SharedAppServices`、UTI 关联打开、Sheet 删图与 `UndoManager` 还原、严重度排序横幅）、`U-09`（`⌘C`/`Space`/`Open Recent`/`⇧⌘R`/`⌘R`/`⌘1`/`⌘2`/`⌘[`/`⌘]`/`⌘=`/`⌃⌘S`/`⌥⌘I`）、`X-01~X-04`（FSEvents 监听 + 半写保护、跨文件标尺/通道锁、`⌥1–9` 快捷打标、窗口/数据集恢复）、`D10`（`ManualAssociationRemovalPlan` + 侧栏重置入口）与 `H-03` | 416/416 全绿；`AppModel` 564 行；签名 `.app` 与 Smoke 通过 |
| **M4 · 设计系统与原生 UI** | `U-01~U-08`、`U-10~U-12`、`U-14~U-15`、`U-17`（纯 Swift 动态 `NSColor`、中性 `bgStage`、零点击跳动、值类型 `ThumbnailCard` + `SXMCardSummary`、全高原生 `List(selection:)` 侧栏 + `28×28` 缩略图、3 标签 `.grouped` Inspector 保留 `Δf Min/Max`、横向 LUT 直方图 + VoiceOver 手柄、统一调色板/作用域菜单、光标锚定滚轮缩放与缩放胶囊、可选屏幕色条与悬停 `(x, y, z)` 读数、1:1 编号谱点/图例与高对比浅/深色曲线及十字准星） | 450/450 全绿（Core 87 / AppCore 267 / UI 96）；`AppModel` 572 行；0 `.xcassets` |

---

## 三、现存待优化项盘点（Remaining Debt）

结合“纯粹数据监看器”定位，前期审查识别的 **D10（`.dat` 手动关联解除/重置入口）** 与 **D12（多窗口独立会话隔离）** 均已在 **`v3.0.0`（Build 99）** M3 中正式闭环：
- [`ManualSpectrumAssociations.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/ManualSpectrumAssociations.swift) 与 [`SidebarFileLists.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarFileLists.swift) 已提供 `"Reset to Automatic Association"` 右键重置及缺失目标提示；
- [`SharedAppServices.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/SharedAppServices.swift) 与 [`SXMBrowserNativeApp.swift`](native/SXMBrowserNative/Sources/SXMBrowserNative/SXMBrowserNativeApp.swift) 已落地每窗口独立 `AppModel` 实例与共享只读缓存。

> [!NOTE]
> `v3.0.0` 当前仅余 Wave M5 收尾工作（`C-13` 补齐 Golden Fixtures 与极限边缘回归测试，并完成 `validate_stage2.command` 封版门禁验收）；原有 P0/P1/D10/UI 设计系统债务已全部清零。

---

## 四、后续演进路线图（Roadmap）

摒弃复杂的修图、测量与排版导出包袱后，项目按三阶段稳步推进：

```mermaid
flowchart LR
    Done1["已完成: v2.4.1–v2.6.1
    P0 校准 · 架构瘦身 · Dark/Light 绘图 · Δf 极值"] --> Done2["v3.0.0 (Build 99): M1–M4 已完成
    可靠性底座 · 4ms 渲染引擎 · 多窗/FSEvents · 纯 Swift 原生 UI"]
    Done2 --> Next["M5 收尾与未来方向
    C-13 封版回归验证 · 按需扩展仪器格式只读兼容"]
```

---

### 阶段一：`v2.5` 架构瘦身与极致性能打磨（已完成：`v2.5.0` Build 94 → `v2.5.1` Build 95）

让应用在承载 **1,000+ 文件实验目录** 时依然保持零掉帧、低内存占用与瞬时点选响应：

- [x] **清退死代码并释放双倍矩阵内存（解决 D9）**
  - 移除 `RenderCoordinator.ProcessedPayload.source`、`ProbePixelValues`、`ProbeReading`、`PixelCoordinate`、`ResponsivePaneLayout` 及 `AppModel` 残留 `probeReading` / `manuallyAssignedSXMIDBySpectrumID` / `manualTargetPathByDATPath` 状态，抽出 `ScanCoordinateTransform` 并降低 **50%** 活动大图矩阵常驻内存。
- [x] **`@Observable` 细粒度状态架构与模块解耦（解决 D6 & D12）**
  - 将 `SXMBrowserNative` 拆分为极薄 `@main` 入口 + `SXMBrowserNativeUI` 库 Target，建立 `SXMBrowserNativeUITests` 单元测试目标。
  - 利用 macOS 14 原生 `@Observable` 宏将 `AppModel` 拆解为职责单一的域控制器（`DatasetSessionController`、`ImageViewerController`、`SpectroscopyController`、`ThumbnailPipeline`），消除跨领域无效重绘。
  - 为 `sortedFiles`、`visibleFiles`、`visibleDisplayItems` 与 `files(forTagID:)` 建立数据版本号驱动的 O(1) 派生缓存。
  - 将原 `Views.swift` 按视图域拆分为 `Root/`、`Sidebar/`、`Grid/`、`SingleViewer/`、`Spectroscopy/`、`Inspector/` 并抽出 `SidebarStatusFooter`。
- [x] **海量网格与文件操作极速响应（深化 D7 & D10）**
  - **视口优先缩略图调度（LIFO / Viewport Priority）**：`AsyncLimiter` 支持 `.lifo` 且 `ThumbnailPipeline` 默认启用。
  - **零延迟单击选中**：通过 AppKit `InstantClickOverlay` (`GridCardClickAction`) 替代双层 `TapGesture`，实现单击立即选中与双击进入 Single 视图。
  - **异步废纸篓清理**：`performDeleteFiles` 将 `FileManager.default.trashItem` 下放至后台执行，并加入 `isDeletingFiles` 并发忙锁及跨会话清理防护。
- [x] **无极直方图拖拽刷新与单窗退出生命周期优化（`v2.5.1`, Build 95）**
  - **关窗即退出**：通过 `@MainActor AppTerminationDelegate`（`NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:)`）与 `@NSApplicationDelegateAdaptor` 挂载到 [`SXMBrowserNativeApp`](native/SXMBrowserNative/Sources/SXMBrowserNative/SXMBrowserNativeApp.swift)，关闭最后一个窗口时直接退出应用，不在 Dock 栏残留。
  - **无极实时拖拽色阶**：移除 `updateScale(min:max:)` 的 70 ms 取消重睡防抖，改用同矩阵（`processedKey` 未变）原地保留 `renderedFrame` / `selectedStats`（消除 `"Rendering..."` 闪烁与拖拽手势中断）+ 零等待单飞合并调度（`inFlightCoalescedRequestID` / `hasPendingScaleRender`）+ [`PaletteLookup`](native/SXMBrowserNative/Sources/SXMBrowserCore/PaletteStore.swift) O(1) 均匀网格查表着色与 `Gradient` 色条重绘。

---

### 阶段二：`v2.6.0` UI 全面美化、科学绘图适配与交互细节完成情况（`v2.6.0` Build 96–97，已完成）

- [x] **Dark/Light 自适应设计令牌与 `NaN` 停扫底板**：[`AppTheme.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift) 引入统一的深浅色绘图与卡片表面色板、`MissingDataBackdrop` 细格棋盘及 SI/扫描范围/耗时格式化；`RenderOptions.transparentMissingValues` 在交互缩略图与单图画布中将非有限像素渲染为透明，纯净 PNG 导出保持不透明。
- [x] **谱图画布、直方图与比例尺升级**：新增 [`ScientificPlotTicks.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/ScientificPlotTicks.swift) 计算 `1-2-5` 刻度与紧凑科学标签，[`SpectroscopyPlotView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Spectroscopy/SpectroscopyPlotView.swift) 与 [`HistogramView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/HistogramView.swift) 全面适配深浅色模式及调色板 7 号槽高对比替代色；[`ScreenScaleBar.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/SingleViewer/ScreenScaleBar.swift) 与 [`PaletteStrip.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/PaletteStrip.swift) 完成精修。
- [x] **Inspector 采集参数卡片与可检索 `Raw Header`**：[`InspectorMetadata.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/InspectorMetadata.swift) 结构化解析偏压、反馈状态、Setpoint、温度、扫速、耗时与备注，[`InspectorView.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift) 采用 2×3 物理指标卡片、可搜索 `Raw Header` 折叠区及网格模式紧凑提示条。
- [x] **混排网格二维键盘导航与图例判等修复**：[`AdaptiveGridLayout.swift`](native/SXMBrowserNative/Sources/SXMBrowserAppCore/AdaptiveGridLayout.swift) 新增 `AdaptiveGridNavigation.targetFileID`，[`SingleSpectroscopyDrawer.swift`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/SingleViewer/SingleSpectroscopyDrawer.swift) 修复 `SpectroscopyLegend.==` 对比可见/全部 ID 与焦点状态。

### 阶段三：`v3.0.0` 全量可靠性、极致性能、多窗口监听与原生 UI 重构（Build 99，M1–M4 已完成，M5 收尾中）

- [x] **M1 数据可靠性底座与底层契约清理（`C-01~C-03`、`C-10~C-12`、`S-10`、`U-13`、`U-16`、`H-01/H-02`）**：旧标签迁移容错不复活、`metadata-v1.json` 损坏备份重建、辅助列 `Double.nan` 保留、`O(n)` 扫头与 Core/AppCore 零 `AppKit`、统一 `AppTheme.formattedSI`、新增 257-stop `gwyddion` 与 `coolwarm`（AFM/`Δf` 默认保留 `Basic gray`）。
- [x] **M2 渲染与 IO 性能引擎（`C-04~C-09`、`S-02/S-03`）**：`fastMinMax`/Quickselect、4,096 项 RGBA8888 LUT + `Accelerate` vDSP、`MatrixLoadCache` 优先级转发与 `.primary`/`.ephemeral` 隔离、`pread` 定向直写 + 零拷贝 `CGDataProvider`、`TaskGroup` `.dat` 并发读头 + `SpectroscopyCurvePipeline`、后台谱图关联与按路径缩略图精准失效。
- [x] **M3 架构瘦身、多窗口与系统集成（`S-01`、`S-04~S-09`、`S-11~S-12`、`U-09`、`X-01~X-04`、`D10`、`H-03`）**：`AppModel.swift` 瘦身至 572 LOC、`SharedAppServices` 每窗独立 `AppModel`、`.sxm`/`.dat` UTI 打开、窗口 Sheet 确认与 `UndoManager` 无损还原废纸篓、FSEvents [`DatasetFolderWatcher`](native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/DatasetFolderWatcher.swift)（250 ms×2 半写保护与 `⌘R`）、跨文件锁定与 `⌥1–9` 快捷打标、`Copy Image (⌘C)`、`Quick Look (Space)`、`Open Recent` 与侧栏 D10 重置关联。
- [x] **M4 设计系统与原生 UI 全面重构（`U-01~U-08`、`U-10~U-12`、`U-14~U-15`、`U-17`）**：纯 Swift 动态 `NSColor` 三外观自适应、中性 `bgStage`、零点击跳动、值类型 `ThumbnailCard` 与 `SXMCardSummary`、全高原生 `List(selection:)` 侧栏（`28×28` 缩略图与实时监听底栏）、3 标签 `.grouped` Inspector（完整保留 `Δf Min/Max`）、横向 LUT 直方图（`Log Y` + VoiceOver 手柄）、统一调色板/作用域菜单、光标锚定滚轮缩放与缩放胶囊、屏幕只读色条/悬停 `(x, y, z)` 读数与 1:1 编号高对比谱点/图例及悬停十字准星。
- [ ] **M5 全量回归与封版收口（`C-13` & Release `v3.0.0` Build 99）**：补齐 Golden Fixtures/边界与 WCAG 三外观回归测试，并完成 `scripts/validate_stage2.command` 门禁与主分支归档封版。

### 后续探索方向（`v3.0.0` 之后）

- 按需评估更多 Nanonis 编码（如小端序/整型 `.sxm` 与 `.3ds` 网格谱只读浏览）与系统 Quick Look 扩展（严格保持只读监看与 Non-Goals 边界）。
