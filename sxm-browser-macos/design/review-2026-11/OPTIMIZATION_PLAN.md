# SXM Browser（macOS 版 `v2.6.1` Build 98）严格审查与可执行优化方案

> **审查目标**：严格对照项目在 [`ROADMAP.md`](../../ROADMAP.md#L12-L29) 中确立的定位——**「Nanonis `.sxm` / `.dat` 原生高速只读数据监看与分拣工具（Photo Mechanic 角色）」**，对 macOS 原生版代码实现、架构维护性、渲染/IO 性能、控制流畅度、界面布局、配色审美及无障碍进行全面审计，并给出分阶段可落地的重构方案与交互式视觉预览（[`preview.html`](./preview.html)）。
>
> **边界声明**：本报告严格遵守产品 Non-Goals——**不建议**引入论文排版级出图（烧录色条/比例尺/矢量 PDF）、重度图像修图（去划痕、任意多项式拟合、FFT 滤波）或任意方向截线（Line Profile）测量，避免拖慢启动与切图速度。

---

## 0. 摘要与评分

SXM Browser（macOS）的底层解析防线与异步状态防抖（`RenderRequestGate`、`DatasetSessionGate`、`AsyncLimiter(.lifo)`、sRGB 全链路、原子元数据写）体现出很强的工程严谨性，但在**长期数据演进容错、交互首帧速度、控制连续性以及 macOS 视觉原生态**四个层面存在明显短板。

### 维度评分表（满分 10 分）

| 评估维度 | 评分 | 核心评语 |
| --- | :---: | --- |
| **代码健壮性** | **8.0** | 二进制越界/溢出检查与原子写机制扎实，但旧标签迁移复活、坏元数据整库连坐与 `.dat` 单列 NaN 丢弃整行属于 P0 隐患。 |
| **架构可维护性** | **6.0** | 虽然拆分了 4 个 `@Observable` 控制器，但 `AppModel` 仍保留 ~4,480 行与 46 个 forwarder 成为事实上的 God object。 |
| **渲染 / IO 性能** | **7.0** | 支持偏置寻址单矩阵读取与 LIFO 缩略图调度，但首帧仍被全量 `finite.sort()`、逐像素 Double 着色与多次数组拷贝拖慢。 |
| **控制流畅度** | **6.0** | 单击强行居中跳动（`scrollTo(.center)`）、切图清零 `renderedFrame = nil` 闪白与缺乏连发节流/预取，破坏了「实时看片」手感。 |
| **界面布局** | **6.0** | 侧栏内嵌圆角卡片割裂材质，Inspector 将高频直方图压到第 3 节且使用顶置标签与竖向 240 pt 布局，空间利用率低。 |
| **配色审美** | **6.5** | 蓝灰舞台底偏色，存在 13 个零散字号、11 种圆角；浅色模式下状态徽标（1.9:1）与亮色光谱曲线（2.2:1）未达 WCAG 标准。 |
| **用户体验 / 工作流** | **6.0** | 缺少文件夹实时监听、滚轮缩放、双击 Fit/100%、Copy ⌘C、Quick Look、文件关联与删除撤销，尚未发挥 Mac 原生效率。 |
| **无障碍** | **5.5** | `HistogramView` 无任何 accessibility 修饰且无法键盘微调，侧栏用 `Button` 堆叠而非原生 `List` 导致失去列表语义与焦点环。 |

### 最该先做的 5 件事

1. **封堵 3 处数据可靠性漏洞（C-01 / C-02 / C-03）**：修正旧版标签迁移重复复活、坏记录导致整份 `metadata-v1.json` 瘫痪、`.dat` 非目标列含 NaN 丢弃整行。
2. **消除切图闪白与拖拽卡顿（S-01 / U-02）**：切图时保留缩略图或上一帧占位，对键盘连发做 30–50 ms trailing 节流并后台预取 `±1` 矩阵；收敛 `ThumbnailCard` 过度失效。
3. **移除单击跳动（U-01）**：取消 `GridBrowserView` 与 `SidebarFileLists` 点击选中时的 `scrollTo(anchor: .center)`，仅在键盘导航且目标离开视口时最小幅度滚动。
4. **落地实时文件夹监听（X-01）**：补齐机台旁实时看片最核心的 `DispatchSource` / FSEvents 监听与半写保护（`⌘R` 辅助手动刷新）。
5. **重构设计令牌与 Inspector 布局（U-03 / U-06 / U-07）**：切换至中性灰舞台 + 动态语义色 + 高对比状态/曲线色板，将常用显示与横向直方图提至 Inspector 第一屏。

---

## 1. 审查范围与方法

- **源码范围**：[`sxm-browser-macos/native/SXMBrowserNative`](../../native/SXMBrowserNative) 下全部 4 个核心模块（`SXMBrowserCore`、`SXMBrowserAppCore`、`SXMBrowserNativeUI`、`SXMBrowserNative`），约 20,000 行有效应用源码，以及 57 个测试文件（322 项测试）。
- **审查方法**：采用「核心引擎（Core + AppCore）」「应用状态与控制流」「UI 布局与视觉规范」三路并行源码审计，并对关键路径（`SXMRender.swift`、`SpectroscopyParser.swift`、`LegacyTagMigration.swift`、`AppModel+SpectroscopyAndViewer.swift`、`GridBrowserView.swift`、`SingleImageView.swift`、`InspectorView.swift`、`AppTheme.swift`）逐行复核。
- **环境基线**：检查环境为 macOS 27.2.1（arm64）、Swift 6.4.2；工程声明最低运行目标为 macOS 14.0（`Package.swift`）。
- **视觉还原限制说明**：在无桌面交互权限的运行环境下，`screencapture` 无法捕获真实应用窗口图像（`could not create image from display`）。因此，[`preview.html`](./preview.html) 及后文截图中的「现状」界面，**是基于当前 SwiftUI / AppKit 源码尺寸、边距、字号与 `AppTheme.swift` 色值 1:1 精确复原的渲染结果，而非实机窗口截图**；页面上的 9 张 `.sxm`（含 2 张 512² STM 与 7 张 112² nc-AFM，含真实 NaN 停扫像素）与 18 条 `.dat` 均来自 `examples/` 目录真实二进制数据解码。

---

## 2. 做得好的地方（工程基线亮点）

在深入列举缺陷前，必须肯定现有代码库中已建立的高水准基础设施（后续重构应予以保留，不可回退）：

- **完备的异步过期结果拦截**：`DatasetSessionGate`、`renderRequestGate`、`filenameSearchRequestGate` 以及 `requestID` 令牌在所有 `await` 返回点均有校验，杜绝旧异步任务回写新会话。
- **单飞渲染与视口优先调度**：`RenderCoordinator` 支持复用 `processedKey` 与拖动色阶时的无延迟单飞合并调度；`ThumbnailPipeline` 采用 `AsyncLimiter(limit: 4, order: .lifo)` 配合多等待者引用计数取消与有界 `NSCache`。
- **科学的解析安全护栏与方向归一化**：`SXMParser` 对像素维数（≤ 16,384）、总像素（≤ 64M）、乘法溢出、payload 长度、`FLOAT MSBFIRST` 均做严格校验；解码期对 `:SCAN_DIR: up` 自动纵向翻转并对齐 `ScanCoordinateTransform`；`.dat` 解析具备 64 MiB 上限与 256 KiB 二进制 NUL 预检。
- **全链路显式 sRGB 与 `NaN` 透传**：缩略图、单图画布与纯 PNG 导出全部显式绑定 `CGColorSpace.sRGB`，停扫像素采用棋盘格透传，双精度去中心化 `planeLinearFit` 具备相对秩检查。
- **安全的文件删除与原子持久化**：文件删除调用 `FileManager.default.trashItem` 移入废纸篓并列出全量文件名确认；`DatasetMetadataStore` 采用临时文件原子写 + 回读校验 + 失败回滚；322 项测试覆盖取消、门控与解析安全性。
- **色盲友好的双编码**：光谱曲线使用 Okabe-Ito 7 色叠加 4 种虚实线型，在色觉障碍场景下具备良好的曲线可分辨性基础。

---

## 3. 问题清单（按严重度与模块分级）

> 下面所有文件路径均相对于 [`native/SXMBrowserNative/Sources/`](../../native/SXMBrowserNative/Sources/)。

### 3.1 P0 · 数据可靠性（直接导致标签丢失、数据损坏假象或谱线截断）

- **C-01 · [P0] 旧版标签迁移遇部分异常时不写完成标记，导致用户已删除的标签每次启动「复活」**
  - **证据**：[`SXMBrowserAppCore/LegacyTagMigration.swift:233-270, 615-657`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/LegacyTagMigration.swift#L233-L270)
  - **影响**：只要老版本 `UserDefaults` 中存在任意一条解析失败的旧条目（`issues` 非空），合法部分虽然已被持久化到 `metadata-v1.json`，但迁移完成标记不会被写入。此后每次启动应用都会重新执行按名 `mergeTag`，用户在界面中主动删除的标签或移除的文件关联会反复重新出现。现有测试仅覆盖两次运行间「无用户修改」的场景。
  - **修复方案**：只要 `metadataStore.transaction` 持久化成功即写入迁移完成标记（或按已成功迁移的 key 粒度记录/清理旧 key），将 `issues` 仅作为非阻塞警告呈现给用户；补充自动化测试：`迁移（含 1 条坏记录）→ 用户删除标签 → 再次运行迁移` 断言标签不复活。
  - **验收标准**：构造含 1 条格式错误旧标签的 `UserDefaults` 启动两次并在中间删除标签，第二次启动后被删标签不再恢复且无错误重复弹窗。

- **C-02 · [P0] `metadata-v1.json` 单条校验失败即判定整份文档损坏，且缺乏前向兼容与恢复通道**
  - **证据**：[`SXMBrowserAppCore/DatasetMetadataModels.swift:730-760, 864-880`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/DatasetMetadataModels.swift#L730-L760)、[`SXMBrowserAppCore/DatasetMetadataStore.swift:339-361, 390-412`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/DatasetMetadataStore.swift#L339-L361)
  - **影响**：解码会对文档内每个数据集与每条记录做严格校验（扩展名、重名标签、关联冲突）；跨数据集历史记录中只要有一条不合法，整份 `metadata-v1.json` 就会返回 `corruptDocument`，导致所有数据集的标签与轴偏好全部无法读取、无法写入且没有 UI 恢复出口。同时 `tags`、`manualAssociations` 等数组字段使用 `decode` 而非 `decodeIfPresent`，未来版本新增字段极易破坏向后/向前兼容。
  - **修复方案**：将数组/可选容器字段改为 `decodeIfPresent ?? []`；将校验细化到「记录级容错」（跳过并隔离损坏记录、保留其余正常数据集并提示详情）；若 JSON 语法级损坏无法解析，自动备份为 `metadata-v1.corrupt-<timestamp>.json`，弹出带「查看备份」操作的可恢复横幅后以空文档重新初始化，避免应用功能锁死。
  - **验收标准**：向多数据集 `metadata-v1.json` 注入 1 条非法标签或语法截断后重启，应用能正常读写其他数据集或完成备份重建，不出现全库读写锁死。

- **C-03 · [P0] `.dat` 单行中任意一列为 `NaN` 即整行丢弃，导致有效谱线被静默截断**
  - **证据**：[`SXMBrowserCore/SpectroscopyParser.swift:176-190`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyParser.swift#L176-L190)
  - **影响**：Nanonis 中途停扫或存在未启用 lock-in 辅助通道时，`.dat` 某一行往往会在无关辅助列输出 `NaN`。现行解析器要求整行所有列均有限才收录，导致用户正在查看的 `Bias` / `Current` 有效曲线也被截断，严重时抛出 `insufficientValidRows` 致使整个 `.dat` 文件不可用。
  - **修复方案**：解析阶段按列存储 `Double`（允许单格存为 `Double.nan`），不再因为辅助列为 `NaN` 丢弃整行；在构造具体 `(X, Y)` 曲线序列及绘图统计时再按当前选定列过滤非有限点。
  - **验收标准**：构造第 3 列含 `NaN` 但第 1、2 列完整的 `.dat` 文件，解析后可完整绘制第 1–2 列曲线全部数据点，切换至第 3 列时优雅跳过 `NaN` 片段。

---

### 3.2 P1 · 控制流畅度、渲染与 IO 性能

- **S-01 · [P1] 切换文件时强制清空画布闪白、按键连发无节流、缺乏邻近预取**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift:800-821, 861-868`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift#L861-L868)
  - **影响**：`.started` 事件在 `processedKey` 不匹配时立即执行 `renderedFrame = nil`，长按 `→` / `↓` 快速浏览时会连续出现空白或加载旋转器；`commitSelection` 未对 `NSEvent.isARepeat` 做节流，每帧连发都触发全尺寸重渲染；同时全仓库没有任何邻近文件预取逻辑。
  - **修复方案**：(1) 切图等待期间优先显示 `ThumbnailPipeline` 中已缓存的缩略图（或保留上一帧微降透明度做占位），仅当新帧未命中缓存且超过 80 ms 才展示轻微进度指示；(2) 对 `isARepeat == true` 的键盘切换做 30–50 ms trailing 节流后再发起全尺寸 `refreshSelectedImage`，列表与卡片高亮依然 0 ms 即时跟手；(3) `.imageReady` 后以 `.utility` 优先级预热 `index ± 1` 的矩阵缓存。
  - **验收标准**：按住 `→` 连续浏览 30 张 512² SXM，画布全程无空白闪屏，选中态延迟 `< 16 ms`。

- **S-02 · [P1] 谱图关联与搜索过滤在主线程执行 $O(N \cdot S)$ 字符串匹配与反复 URL 标准化**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift:1070-1162`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift#L1070-L1162)、[`SXMBrowserNativeUI/Controllers/DatasetSessionController.swift:211-228, 351-372`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/DatasetSessionController.swift#L211-L228)、[`SXMBrowserNativeUI/Controllers/SpectroscopyController.swift:117-126`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/SpectroscopyController.swift#L117-L126)
  - **影响**：`associateSpectra` 在 MainActor 对每个谱图做前缀匹配与多次 `localizedStandardCompare`；搜索防抖触发后 `filesMatchingSearch` 对每个 SXM 调用 `associatedSpectraProvider` 全量过滤谱图数组；排序比较器内部每两两比较都调用 `standardizedFileURL` 系统调用。在千级 SXM + 数千 `.dat` 目录中会引发明显键入卡顿。
  - **修复方案**：将 `associateSpectra` 迁入 `runDetachedCancellable`（仅捕获值类型快照），完成后在控制器维护 `[SXMID: [String]]` 关联文件名索引供搜索 $O(1)$ 查询；排序采用 decorate-sort-undecorate 预先提取 `standardizedFileURL` 与排序键。
  - **验收标准**：模拟 1,000 个 `.sxm` + 3,000 个 `.dat` 数据集打开与搜索过滤，Instruments Hangs 无 `> 100 ms` 主线程阻塞。

- **S-03 · [P1] 删除文件调用 `invalidateAll()` 清空全库缩略图，并引发卡片永久空白 bug**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel+TagsAndDeletion.swift:548`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+TagsAndDeletion.swift#L548)、[`SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift:995-996`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift#L995-L996)、[`SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift:252-255`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift#L252-L255)
  - **影响**：删除 1 个文件时把其余几百张缩略图缓存一并清空；更严重的是 `cancelAll()` 会导致当时正在加载的其他卡片收到 `nil`，而 `ThumbnailCard` 的 `.task(id: thumbnailTaskID)` 标识未变，SwiftUI 不会重试，导致这些卡片执行 `image = nil` 后**永久空白**直至重建视图。
  - **修复方案**：在 `ThumbnailPipeline` 维护 `path -> Set<CacheKey>` 索引，删除或变更文件时仅精准剔除相关路径；当 `thumbnail(for:)` 返回 `nil` 且 `!Task.isCancelled` 时允许触发一次有限退避重试或携带失效版本号触发重算。
  - **验收标准**：在 100 张缩略图加载中途删除其中 1 张，其余 99 张不清空缓存且最终 100% 出图，无永久转圈或空白卡片。

- **C-04 · [P1] 统计阶段执行全量 $O(n \log n)$ 排序阻塞首帧，且缩略图全量白跑**
  - **证据**：[`SXMBrowserCore/SXMRender.swift:55-99, 272-276, 329-333`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift#L55-L99)
  - **影响**：主视图首帧必须串行等待 `finite.sort()` 算完 1%–99% 分位数才能出图；每张缩略图在只用 `min/max` 的情况下仍然经过统计排序路径，造成大量无效 CPU 消耗。
  - **修复方案**：单遍遍历求 `min/max/mean/std` 即触发首帧或按需直方图；`p1/p99` 采用单遍分桶直方图定位所在区间后局部细化或 $O(n)$ Quickselect，并与直方图分布计算合并为同一遍扫描；`automaticScale` 仅算 `min/max`。
  - **验收标准**：512² 首帧统计耗时降低 60% 以上，缩略图管线不再执行全量数组排序。

- **C-05 · [P1] 着色循环逐像素进行 Double 浮点与边界查表，未利用 LUT 与 Accelerate**
  - **证据**：[`SXMBrowserCore/SXMRender.swift:371-401`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift#L371-L401)
  - **影响**：每帧图像、每次拖拽直方图都要逐像素调用 `PaletteLookup.color(at:)` 并做 3 次浮点 `round`，在大尺寸图和连续拖拽时浪费 CPU 周期。
  - **修复方案**：预生成 1024 或 4096 项预打包 `[UInt32]` RGBA8888 LUT；利用 `vDSP_vsmsa` / `vDSP_vclip` 向量化归一化并保留 NaN 掩码，内循环仅做一次索引查表并写入 `UInt32`。
  - **验收标准**：512² 着色耗时从当前基准中位数 `20.7 ms` 降至 `≤ 12 ms`（含处理与统计），拖动直方图帧率稳定 60/120 Hz。

- **C-06 · [P1] `MatrixLoadCache` 存在异步优先级反转**
  - **证据**：[`SXMBrowserAppCore/MatrixLoadCache.swift:107-125, 228-243`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/MatrixLoadCache.swift#L107-L125)、[`SXMBrowserNativeUI/Controllers/ThumbnailPipeline.swift:43-47`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ThumbnailPipeline.swift#L43-L47)
  - **影响**：缩略图以 `.utility` 优先级启动矩阵加载后，用户点击进入 Single 视图时以 `.userInitiated` 复用同一任务；但中间隔了一层 `CheckedContinuation` 与无优先级 `Task.detached`，Swift 并发运行时无法将 `.userInitiated` 优先级提升传播到底层 IO 任务。
  - **修复方案**：由高优先级 waiter 直接 `try await entry.task.value`（触发原生优先级继承）并配合 `withTaskCancellationHandler` 维护引用计数，或在检测到高优先级请求时取消低优先级任务并立即重发。
  - **验收标准**：`MatrixLoadCacheTests` 新增「`.utility` 未完成时由 `.userInitiated` 接入」的优先级/时延回归测试通过。

- **C-07 · [P1] 缩略图管线把全分辨率矩阵塞入 512 MB 共享 LRU，挤出主视图缓存**
  - **证据**：[`SXMBrowserAppCore/RenderCoordinator.swift:404-426`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/RenderCoordinator.swift#L404-L426)、[`SXMBrowserAppCore/MatrixCacheBudget.swift:4-14`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/MatrixCacheBudget.swift#L4-L14)
  - **影响**：浏览大图目录的缩略图网格时，后台预解出的全分辨率矩阵不断写入共享矩阵缓存，直接把用户刚刚看过的或当前主视图通道的矩阵逐出内存，返回 Single 或切换色阶时被迫重新读盘。
  - **修复方案**：为 `RenderCoordinator` 的矩阵读取增加 `cachePolicy`（例如 `.primary` 与 `.ephemeral` / 小容量缩略图独立上限），避免缩略图污染主视图 LRU 预算。
  - **验收标准**：在缓存预算临界下连续渲染 50 张缩略图后，当前主视图已加载的矩阵命中率仍为 100%。

- **C-08 · [P1] 解码与 `CGImage` 构建期间存在多份整幅数据冗余拷贝**
  - **证据**：[`SXMBrowserCore/SXMParser.swift:514-572, 835-867`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SXMParser.swift#L514-L572)、[`SXMBrowserCore/SXMRender.swift:659-661`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift#L659-L661)
  - **影响**：`readExactly` 读入 `Data` → `decodeValues` 复制 → `flipHorizontally` 复制 → `flipVertically` 复制 → `makeCGImage` 执行 `Data(rgba)` 再次复制；在 64 MP（16k × 4k 等极限尺寸）文件上峰值内存轻松突破 1 GB。
  - **修复方案**：使用 `pread` 读入单块复用缓冲区，在字节序转换（`UInt32(bigEndian:)`）阶段直接按目标方向（是否 `bwd`、`scan_dir == up`）写入目标 `[Float]` 索引位置，消除两次整数组翻转拷贝；RGBA 移交 `CGDataProvider(dataInfo:data:size:releaseData:)` 零拷贝构建 `CGImage`（**注意**：严禁使用 `mmap`，防止外置盘/网络盘文件截断触发 `SIGBUS`）。
  - **验收标准**：64 MP 文件单次加载与渲染峰值内存降至 `< 600 MB`。

- **C-09 · [P1] 打开文件夹时串行全量解析所有 `.dat`，内存峰值为文件 5–10 倍**
  - **证据**：[`SXMBrowserCore/SpectroscopyParser.swift:39-82, 121-148, 191-193, 358-366`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyParser.swift#L39-L82)、[`SXMBrowserNativeUI/Controllers/AppModel+DatasetOperations.swift:308-311`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+DatasetOperations.swift#L308-L311)
  - **影响**：打开目录时逐个将所有 `.dat` 整文件转为 Swift `String` 并按行/单元格分割解析，同时在循环内对每格执行字典字符串哈希 `valuesByColumn[column, default: []]`、重复创建工程单位倍乘表并调用多余的 `replacingOccurrences("E")`（Swift `Double` 原生支持 `"1E-9"`）。
  - **修复方案**：打开文件夹阶段仅解析 `.dat` 头部与列名（获取 `Experiment`、`X`/`Y` 位置用于网格圆点与关联），曲线数据在进入 Single 抽屉或展开卡片时按需延迟加载；内部使用 `[[Double]]` 列下标累加，快路径直接调用 `Double(Substring)`；目录扫描通过 `TaskGroup` 限制 4–8 并发并行读头。
  - **验收标准**：打开含 1,000 个 `.sxm` + 3,000 个 `.dat` 目录耗时大幅缩短，内存驻留不随 `.dat` 数据行数线性膨胀。

- **C-10 · [P1] `DatasetMetadataStore` 事务每次全量反复编解码与无保护磁盘轮询**
  - **证据**：[`SXMBrowserAppCore/DatasetMetadataStore.swift:149-214`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/DatasetMetadataStore.swift#L149-L214)
  - **影响**：每次微小修改（如给单张图打标签）都要对整份包含全历史数据集的 `metadata-v1.json` 重复执行 2–3 轮编解码并写盘回读；连只读查询 `dataset(forFolderURL:)` 也会重新读盘。
  - **修复方案**：内存持有基于 `(mtime, fileSize)` 校验失效的文档缓存；发布版本写入路径仅编码一次（写后回读校验保留于 `#if DEBUG` 或精简字节比对）；跨进程读写冲突通过 `NSFileCoordinator` 协调。
  - **验收标准**：打标与切换文件夹 metadata 查找耗时 `< 2 ms`，不触发无意义的冗余 JSON 往返编解码。

- **C-11 · [P1] `readHeader` 存在 $O(n^2)$ 扫描退化且与 `.dat` 编码回退策略不一致**
  - **证据**：[`SXMBrowserCore/SXMParser.swift:263-284`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SXMParser.swift#L263-L284) vs [`SXMBrowserCore/SpectroscopyParser.swift:134`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyParser.swift#L134)
  - **影响**：`readHeader` 每读入 64 KB 就从头重新搜索 `:SCANIT_END:`，遇到缺少结束标记的伪 `.sxm` 大文件最坏扫描量达 GB 级；且 `.sxm` 固定用 ISO-Latin1 解码注释中的 UTF-8（如 `µ`、`Å` 会乱码），而 `.dat` 先试 UTF-8。
  - **修复方案**：增量搜索起点设为 `max(0, previousCount - markerLength)`；两侧统一「先 UTF-8，失败再 ISO-Latin1」的头部解码逻辑。
  - **验收标准**：新增「结束标记跨越 64 KB 块边界」及「UTF-8 注释字符」单元测试并全部通过。

- **U-01 · [P1] 单击文件强制 `scrollTo(anchor: .center)` 造成网格与侧栏剧烈跳动**
  - **证据**：[`SXMBrowserNativeUI/Views/Grid/GridBrowserView.swift:63-65, 99-107`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/GridBrowserView.swift#L99-L107)、[`SXMBrowserNativeUI/Views/Sidebar/SidebarFileLists.swift:17-24, 63-65`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarFileLists.swift#L17-L24)
  - **影响**：用户鼠标点击任意缩略图或侧栏行时，由于 `selectedID` 变化触发无条件 `scrollTo(..., anchor: .center)`，整个网格和侧栏会瞬间把被点项目强行拉到视口正中。进行 `⌘`/`⇧` 多选或对比相邻卡片时目标位置不断逃离鼠标指针，极度反直觉。
  - **修复方案**：区分「指针点击」与「键盘导航 / 外部跳转」来源：鼠标点击**绝对不触发自动滚动**；仅当键盘导航或搜索跳转且目标不在当前可见矩形内时，才以最小滚动量（不强行居中）将目标带入视口。
  - **验收标准**：鼠标单击任意完全可见的卡片或侧栏行后，容器滚动偏移变化量（scroll delta）严格为 `0`。

- **U-02 · [P1] `ThumbnailCard` 状态过度失效、选择变化全卡重算且当前卡与邻居渲染割裂**
  - **证据**：[`SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift:15-41, 88-201`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift#L15-L41)
  - **影响**：(1) 每张卡片 `body` 都在读取整个 `model.selectedIDs` 与 `model.selectedID` 以及动态计算 `model.spectra(for: file)`，点击任何 1 张图都会导致视口内所有卡片 SwiftUI 视图树重算；(2) 当前选中卡片的 `thumbnailTaskID` 混入了右侧 Inspector 调色板/反转/处理参数，使得网格中只有当前这一张图跟其他卡片外观不一致，用户极易误认为渲染错误；(3) 单卡叠加了 7 层 `browserMotion` 与动态投影。
  - **修复方案**：由父列表直接向子卡传入值类型 `isSelected: Bool`、`isCurrent: Bool` 与预聚合字典查得的 `spectrumCount: Int`；网格视图内所有缩略图统一使用全局通道默认规则（或显式「应用到所有同类通道」开关），不单独变异当前选卡；悬停动效收敛为仅动画边框色，移除卡片动态阴影。
  - **验收标准**：切换选中文件时仅旧选卡与新选卡两张视图重绘，网格内同通道类型卡片呈现一致的配色标准。

---

### 3.3 P1 · 应用架构、工作流与系统集成

- **S-04 · [P1] `AppModel` 仍是约 4,480 行、46 个转发器的 God object**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel.swift:160-348`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel.swift#L160-L348) 及 4 个 `AppModel+*.swift` 扩展；13 个 View 文件直接持有整个 `AppModel`（共引用 158 个成员）。
  - **影响**：4 个域控制器退化为纯数据容器，业务逻辑（渲染事件调度、谱图关联、标签/删除、选中步进）高度耦合在 `AppModel`；同时 `selectedFile` / `selectedFiles` 等派生属性每次求值都在线性扫描并重建字典。
  - **修复方案**：抽出独立的 `SelectionController` 接管选择集合、步进与 `fileIndexByID` $O(1)$ 索引；将 `handleRenderCoordinatorEvent` 迁回 `ImageViewerController`、`associateSpectra` 迁回 `SpectroscopyController`；视图仅注入所需的细粒度控制器；为菜单禁用态缓存轻量化 Bool 标志位，避免每次缩放平移重建主菜单 `Commands`。
  - **验收标准**：`AppModel` 退化为纯粹的组合根（`< 600` 行），不再充当业务方法转发中介。

- **S-05 · [P1] `WindowGroup` 多窗口共享单一 `@State model` 引发跨窗状态污染（ROADMAP D12）**
  - **证据**：[`SXMBrowserNative/SXMBrowserNativeApp.swift:9-13`](../../native/SXMBrowserNative/Sources/SXMBrowserNative/SXMBrowserNativeApp.swift#L9-L13)
  - **影响**：用户通过菜单或快捷键开出第二个窗口时，两个窗口共享同一份 `AppModel`，切换文件夹或通道会同时覆盖另一窗口状态。
  - **修复方案**：若产品定位为单工作区监看器，立即将场景改为 `Window("SXM Browser", id: "main")` 避免非法多开；若需同时对比两个实验目录，则改用每窗口独立实例化的 `AppModel`（配合协调的全局只读矩阵缓存）。
  - **验收标准**：无法出现两个共享同一状态的互斥窗口，或双窗口可独立浏览不同实验文件夹且互不干扰。

- **S-06 · [P1] 缺少系统文档类型（UTI）声明与 `application(_:open:)` 入口**
  - **证据**：App Bundle 无 `CFBundleDocumentTypes` / `UTImportedTypeDeclarations`，应用入口无 `.onOpenURL` 或 `NSApplicationDelegate.application(_:open:)`。
  - **影响**：用户在 Finder 中双击 `.sxm` 文件、右键「打开方式」或拖到 Dock 图标上均无法拉起 SXM Browser（仅窗口内拖放可用）。
  - **修复方案**：在构建/打包 `Info.plist` 中声明 `.sxm` 与 `.dat` 的 `UTImportedTypeDeclarations`（`conformsTo: public.data`）及 `CFBundleDocumentTypes`（Viewer 角色）；在 `AppTerminationDelegate` 实现 `application(_:open:)` 并转发至 `openDroppedURL`。
  - **验收标准**：在 Finder 双击任意 `.sxm` 或将文件夹/文件拖至 Dock 图标可直接打开对应数据集并定位该文件。

- **S-07 · [P1] 删除操作不可撤销、永久清零标签，且应用级模态弹窗将默认焦点放在危险动作**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel.swift:114-116`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel.swift#L114-L116)、[`SXMBrowserNativeUI/Controllers/AppModel+TagsAndDeletion.swift:572, 629`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+TagsAndDeletion.swift#L572)
  - **影响**：`trashItem(at:resultingItemURL: nil)` 丢弃了废纸篓新路径且立即销毁这些文件的标签元数据；全工程无 `UndoManager`；`NSAlert.runModal()` 阻塞式运行且按 `Return` 会直接触发删除而非取消。
  - **修复方案**：改为 `beginSheetModal(for: window)`，设置取消为默认按钮并对破坏性按钮标记 `hasDestructiveAction = true`；确认前捕获 `expectedSessionID`；保存 `resultingItemURL` 与标签快照并注册 `UndoManager`（及成功 Toast 附带「撤销」按钮），允许一键从废纸篓放回并无损还原标签。
  - **验收标准**：误删带标签的 `.sxm` 后点击 `⌘Z` 或 Toast「撤销」，文件回到原目录且原有标签完整恢复。

- **X-01 · [P1] 缺少实验文件夹实时安全监听（与机台旁看片定位的核心缺口）**
  - **证据**：[`ROADMAP.md`](../../ROADMAP.md#L146-L150) 已规划至 `v2.7` 但尚未落地；当前需反复重新打开文件夹。
  - **影响**：STM/AFM 实验扫描一张图通常需要几分钟，实验人员需要浏览器自动发现新落盘的 `.sxm`/`.dat` 并在扫描完毕后自动出现在网格顶部或底部。
  - **修复方案**：基于 `DispatchSource.makeFileSystemObjectSource`（或 FSEvents）监听当前活动目录变化；加入**半写保护（Write-in-progress Guard）**：检测到新文件或修改后，验证文件大小连续两次间隔稳定（如 250 ms）且实际字节数满足 `:SCANIT_END:` 头部宣告的期望长度后才增量插入列表（保持当前选中与滚动位置）；提供 `⌘R` 手动刷新作为兜底。
  - **验收标准**：向已打开目录写入新 `.sxm`（含分块慢写模拟），半写阶段不报错不崩溃，落盘完成后 1 秒内自动出现并可正常渲染。

---

### 3.4 P1 · 界面布局、配色审美与操控体系

- **U-03 · [P1] Inspector 顺序倒置、顶置标签浪费空间，竖向 240 pt 直方图无单位**
  - **证据**：[`SXMBrowserNativeUI/Views/Inspector/InspectorView.swift:55-266, 769`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift#L55-L266)、[`SXMBrowserNativeUI/Views/Inspector/HistogramView.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/HistogramView.swift)
  - **影响**：打开 Inspector 第一眼看到的是静态「Acquisition & File」大卡片，用户最频繁调节的通道、处理方式、调色板与直方图被挤到第 2、第 3 节下方需要滚动；`LabeledControl` 把标签放在控件上方使垂直高度翻倍；直方图竖向绘制并用 `0…peak` 模糊横轴，背离 Gwyddion / WSxM / Nanonis 的横向习惯；Min/Max/Stats 均缺失物理单位。
  - **修复方案**：将 Inspector 重构为顶部三标签 `[显示 | 信息 | 谱线]`，采用 `Form(.grouped)` + `LabeledContent`（左标签右控件）；将直方图改为横向（~120 pt 高，柱条按对应数值 LUT 着色，支持 `Log Y` 切换与带物理单位后缀的 Min/Max）。
  - **验收标准**：在 1280×800 屏幕打开任意图像，无需滚动 Inspector 即可直接操作 Channel、Palette、Preset 与 Histogram 全部手柄。

- **U-04 · [P1] 两套调色板概念割裂且工具栏仅标注 `"STM"`**
  - **证据**：[`SXMBrowserNativeUI/Views/Root/MainImageView.swift:235-258`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/MainImageView.swift#L235-L258)、[`SXMBrowserNativeUI/Views/Inspector/InspectorView.swift:125-139`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift#L125-L139)
  - **影响**：工具栏的 `"STM"` 预览色块只改变缩略图而不作用于 AFM 通道，Inspector 又有独立的 `Palette` 下拉，新手难以理解两者的覆盖优先级。
  - **修复方案**：合并为单一调色板菜单（展示色块 + 当前激活调色板名，去掉 `"STM"` 字样），并在菜单内明确提供作用域单选：`应用于：◉ 仅当前图像 / ○ 所有同类通道`。
  - **验收标准**：工具栏与 Inspector 调色板状态始终双向同步且作用范围明确。

- **U-05 · [P1] 侧栏大量使用自制控件与内嵌卡片，背离 macOS 原生侧栏 HIG**
  - **证据**：[`SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift:12-166`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift#L12-L166)、[`SXMBrowserNativeUI/Views/Sidebar/SidebarControls.swift:6-59, 117, 183-207`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarControls.swift#L6-L59)、[`SXMBrowserNativeUI/Views/Root/NativeBrowserSplitView.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/NativeBrowserSplitView.swift)
  - **影响**：侧栏 `allowsFullHeightLayout = false` 无法通顶融入标题栏材质，列表外再套了一层 `r8` 圆角卡片容器削弱 vibrancy；自制 `SearchField` 与 `FilledMenuButton` 失去系统外观与焦点环；用 `LazyVStack` + `Button` 模拟列表导致失去原生选中灰化（窗口失焦仍刺眼纯蓝）、失去键盘首字母输入定位（type-select）与 VoiceOver 列表语义。
  - **修复方案**：开启 `allowsFullHeightLayout = true`，移除内层卡片包装；列表改为原生 `List(selection:)` + `.listStyle(.sidebar)` 并为每行增加 28×28 pt 实时缩略图预览；搜索框改用系统 `.searchable(placement: .sidebar)`（或原生 `NSSearchField`）；合并排序字段与升降序为单一菜单（如 `记录时间 ↓`）。
  - **验收标准**：窗口失焦时选中行自动转为系统次级灰高亮；支持原生上下键、多选与系统焦点环。

- **U-06 · [P1] 多处关键文本、徽标与光谱曲线未达 WCAG AA 对比度标准**
  - **证据**：[`SXMBrowserNativeUI/Views/Inspector/InspectorView.swift:428-441`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift#L428-L441)、[`SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift:48-58`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift#L48-L58)、[`SXMBrowserAppCore/SpectrumVisualStyle.swift:64-72`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/SpectrumVisualStyle.swift#L64-L72)
  - **影响**：按 WCAG 2.1 相对亮度公式计算，浅色模式下：`Feedback ON` / `Const. Height` 胶囊对比度仅 **1.6:1–1.9:1**（远低于文本 4.5:1）；侧栏橙色警告计数仅 **2.2:1**；选中行第二行文字 `white.opacity(0.88)` 仅 **3.4:1**；浅色光谱画布上 `#E69F00`（**2.2:1**）与 `#56B4E9`（**2.3:1**）均低于图形 3:1 最低标准。
  - **修复方案**：状态色切换至无障碍语义色板（浅色：`#1E7B34` / `#9A5B00` 搭配高底亮浅底 `#F3FAF5` / `#FCF8F0` 可达 **5.0:1**）；浅色画布光谱曲线采用独立加深版 Okabe-Ito；侧栏选中行改用带透明度的浅高亮底配高对比主文本色（或实心底配 100% 纯白文字）。
  - **验收标准**：通过预览页底部 WCAG 实时计算面板验证：所有文本对比度 `≥ 4.5:1`，所有曲线/图形对比度 `≥ 3.0:1`。

- **U-07 · [P1] 深浅色依靠硬编码三元表达式，不支持动态色、增强对比度与现代 macOS 材质**
  - **证据**：[`SXMBrowserNativeUI/Views/Root/AppTheme.swift:19-133`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift#L19-L133)、[`SXMBrowserNativeUI/Views/Root/ContentView.swift:244, 425`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/ContentView.swift#L244)
  - **影响**：静态 `colorScheme == .dark ? ... : ...` 无法响应系统「增强对比度（Increase Contrast）」及实时外观切换的平滑过渡；Banner 背景使用不透明 `controlBackgroundColor`，在工具栏下方形成一条突兀白带；在 macOS 26+ Liquid Glass 环境下与玻璃态工具栏/侧栏产生视觉打架。
  - **修复方案**：将色彩令牌迁至 Asset Catalog 动态色（含 Light / Dark / High Contrast 变体）或 `NSColor(name:dynamicProvider:)`；通知横幅改用半透明语义 tint 材质。
  - **验收标准**：切换系统「深色/浅色」及「增强对比度」辅助开关时，全界面边框与文字无需重启即刻自适应达标。

- **U-08 · [P1] Single 大图视图缺失滚轮缩放与双击 Fit/100% 切换**
  - **证据**：[`SXMBrowserNativeUI/Views/SingleViewer/SingleImageView.swift:249-283`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/SingleViewer/SingleImageView.swift#L249-L283)
  - **影响**：当前仅支持触摸板捏合（`MagnificationGesture`）与菜单档位；外接鼠标用户看高分辨率图时无法直接滚轮放大原子晶格，也无法双击快速在适配与放大之间切换。
  - **修复方案**：通过 AppKit overlay 监听 `scrollWheel`（可选配合 `⌥`/`⌘` 或单图模式默认直接响应滚轮以光标为中心缩放，触摸板双指平移/捏合保持原手感）与双击切换 Fit/100%；在画布右下角补充轻量可点击的浮动缩放胶囊（`− 100% + ⤢`）。
  - **验收标准**：鼠标滚轮以光标位置为锚点平滑缩放图像，双击在 Fit 与 100% 之间切换，比例尺长度同步精确更新。

- **U-09 · [P1] 缺失常用 macOS 标准命令，且存在快捷键冲突与不可用按键**
  - **证据**：[`SXMBrowserNative/SXMBrowserNativeApp.swift:20-175`](../../native/SXMBrowserNative/Sources/SXMBrowserNative/SXMBrowserNativeApp.swift#L20-L175)、[`SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift:24`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift#L24)
  - **影响**：(1) `.keyboardShortcut("+")` 在美式键盘要求同时按 Shift，`⌘=` 缩放失效；(2) `.pasteboard` 后额外重复声明 `Select All`（`⌘A`），以及 `SidebarView` 按钮重复绑定 `⌘O`；(3) 在搜索框或数值框内按 `⌘⌫` 删除整行文本时会被菜单项抢先弹出删除文件确认框；(4) 缺少科研高频命令：`Copy Image (⌘C)`、Quick Look (`Space`)、Open Recent、Refresh (`⌘R`)、Show in Finder (`⇧⌘R`)。
  - **修复方案**：参见 [附录 9.1 快捷键对照表](#91-快捷键调整对照表)；在 `NSText` 为第一响应者时禁用文件级 `⌘⌫` 与 `Space`；通过 `NSPasteboard` 同时写入 PNG 与 TIFF 实现 `⌘C` 复制图像。
  - **验收标准**：搜索框内按 `⌘⌫` 删除文本不再弹出废纸篓确认；`⌘=` 可放大；`⌘C` 可直接向 Keynote/Pages 粘贴无损图像。

- **U-10 · [P1] `HistogramView` 无任何无障碍支持，侧栏缺乏列表语义**
  - **证据**：[`SXMBrowserNativeUI/Views/Inspector/HistogramView.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/HistogramView.swift)、[`SXMBrowserNativeUI/Views/Sidebar/SidebarFileLists.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarFileLists.swift)
  - **影响**：VoiceOver 与全键盘控制用户无法获知当前色阶上下限，也无法调节直方图手柄。
  - **修复方案**：为直方图手柄暴露 `accessibilityElement`、`accessibilityValue` 与 `accessibilityAdjustableAction`（支持方向键微调）；侧栏迁至原生 `List` 恢复完整列表无障碍特征。
  - **验收标准**：开启 VoiceOver 可准确播报当前 Min/Max 数值并通过键盘增减步长调节色阶。

---

### 3.5 P2 · 体验打磨、技术债与工作流增强

- **U-11 · [P2] 设计令牌体系散乱，存在未使用令牌与布局魔法数**
  - **证据**：[`SXMBrowserNativeUI/Views/Root/AppTheme.swift:9-17, 61`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift#L9-L17)、[`SXMBrowserNativeUI/Views/Inspector/InspectorView.swift:755-764`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift#L755-L764)、[`SXMBrowserNativeUI/Views/Spectroscopy/SpectroscopyPlotView.swift:351`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Spectroscopy/SpectroscopyPlotView.swift#L351)
  - **影响**：全工程散落 13 种字号、11 种圆角、20 种内边距、46 处孤立 `.opacity()` 与 7 个死令牌（`surface`、`control`、`toolbar`、`histogramFill`、`histogramStroke`、`histogramHandle`、`focusRing`）；存在 `.offset(y: 9)` 对齐分割线、用 `label.count * 7 + 12` 估算字体宽度等脆性魔法数。
  - **修复方案**：收敛至第 4 节定义的有限尺度表，清理死令牌并将零散透明度收归 `AppTheme`；绘图文字宽度改用 `GraphicsContext.resolve(Text).measure(in:)` 精确测量。
  - **验收标准**：全工程消除 7 个未使用令牌，任意文字徽标框不再依赖字符数乘常数估算。

- **U-12 · [P2] 遮挡数据与图表交互细节瑕疵**
  - **证据**：[`SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift:169-194`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift#L169-L194)、[`SXMBrowserNativeUI/Views/Inspector/InspectorView.swift:158-167, 230`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Inspector/InspectorView.swift#L158-L167)、[`SXMBrowserNativeUI/Views/Spectroscopy/SpectroscopyPlotView.swift:349-368`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Spectroscopy/SpectroscopyPlotView.swift#L349-L368)
  - **影响**：网格选中勾徽标压在缩略图右上角；谱图类型徽标压在绘图框左上角遮挡曲线；Export PNG 共有 4 个入口且图标不一致（Inspector 用向下的 `square.and.arrow.down`，其余用向上的 `.up`）；`Manual` 作为非主动切换状态却占用了分段控件第 4 段。
  - **修复方案**：卡片图像铺满上部并用 2 pt 外环表示选中（移除角落盖章勾）；谱图类型徽标移至抽屉标题栏；Export 统一用 `square.and.arrow.up`；Range 分段保留 3 段（`Full / 1–99% / 2.5σ`），手工拖拽后在旁显示 `"Custom"` 标签。
  - **验收标准**：缩略图与谱图数据矩形内部不再有任何固定 UI 徽标遮挡。

- **U-13 · [P2] `compact()` 与 `formattedSI()` 单位格式不统一且存在科学计数法跳变**
  - **证据**：[`SXMBrowserNativeUI/Views/Root/AppTheme.swift:141, 282-312`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift#L282-L312)
  - **影响**：`compact()` 对微米级输出 ASCII `"u"` 而 `formattedSI` 输出 `"µ"`；`%.2g` 遇到 `99.5` 等边界值会突然跳出 `"1e+02"`。
  - **修复方案**：废弃全局 `compact()`，统一收口到 `AppTheme.formattedSI` 并补充单位边界测试。
  - **验收标准**：全界面微米/微安/微伏统一显示 `"µ"`，无 `1e+02` 异常回退。

- **U-14 · [P2] 网格卡片信息密度偏低，标签缺乏颜色编码**
  - **证据**：[`SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift:90-132`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/ThumbnailCard.swift#L90-L132)
  - **影响**：卡片仅显示文件名、范围、像素与谱图数，筛选对比实验条件时仍需点进每张图看右侧 Bias/Setpoint/时间戳；侧栏标签没有色点区分。
  - **修复方案**：卡片底部增加两行紧凑元信息（第 1 行：`通道 · 范围 · 分辨率`；第 2 行：`Bias · Setpoint · 时间`）；为标签增加轻量颜色圆点与快捷键提示。
  - **验收标准**：网格视图下无需打开 Inspector 即可肉眼区分不同偏压、电流或通道的扫描卡片。

- **U-15 · [P2] 舞台背景带冷蓝偏色且在不同视图状态间跳变**
  - **证据**：[`SXMBrowserNativeUI/Views/Root/AppTheme.swift:12, 19-23`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift#L19-L23)、[`SXMBrowserNativeUI/Views/Root/MainImageView.swift:62-159`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/MainImageView.swift#L62-L159)
  - **影响**：`gridStage` 的蓝灰底与 `underPageBackground`、`cardSurface` 在空态/网格/单图间跳变，且蓝调底色会影响人眼对紫/蓝色带（如 `Dusk Violet`、`Ink Violet`）亮暗细节的判断。
  - **修复方案**：参考 Lightroom / Photo Mechanic，统一使用**纯中性无彩度灰舞台**（浅色 `#E9E9EA`，深色 `#161617`）。
  - **验收标准**：所有内容区状态共享同一中性舞台色阶，视觉色彩感知中性无偏色。

- **U-16 · [P2] 缺失发散型色带（Δf / dI/dV 有符号通道）且与 Windows 版 Gwyddion 默认色带不一致**
  - **证据**：[`SXMBrowserCore/Resources/palettes.json`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/Resources/palettes.json) vs [`sxm-browser-windows/src/SXMBrowser.Core/Resources/palettes.json`](../../../sxm-browser-windows/src/SXMBrowser.Core/Resources/palettes.json)
  - **影响**：Windows 端已内置 `gwyddion` 经典 STM 色带，macOS 端缺失；另外恒高 nc-AFM 频移（`Δf` 正负排斥/吸引）和微分电导（`dI/dV`）缺少对称发散色带（如 Coolwarm）。
  - **修复方案**：同步引入 `gwyddion` 与对称 `coolwarm` 发散色带（同步更新 `PaletteName`、`palettes.json` 与 `PaletteStoreTests`），保持双平台数据与视觉体验一致。预览界面中「优化方案」模式默认对 AFM/Δf 通道使用 Coolwarm（以 0 为中心对称更易判读吸引/排斥），Basic gray 仍保留为可选项；若用户偏好灰度，可在调色板菜单中切换并选择「应用于所有同类通道」。
  - **验收标准**：macOS 调色板选择器与 Windows 端同步支持 `Gwyddion`，并新增 `Coolwarm` 供 `Δf` 与有符号谱图使用。

- **U-17 · [P2] 单图画布缺乏可开关的辅助色标与可选底部坐标读数**
  - **证据**：[`CHANGELOG.md:58-59`](../../CHANGELOG.md#L58-L59) 显示 Build 83/84 有意移除了悬停探针圆圈与上角读数卡片；[`SXMBrowserNativeUI/Views/SingleViewer/SingleImageView.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/SingleViewer/SingleImageView.swift)
  - **影响**：当用户收起 Inspector 全屏看片时，画面上没有任何颜色-数值映射参照；而物理读数此前被移走是因为浮窗遮挡画面。
  - **修复方案**：尊重 Build 83/84 设计意图——不恢复鼠标跟随悬停卡，改为提供**可开关的画布旁竖向辅助色标**（仅屏幕显示，绝不写入 PNG 导出）以及**默认关闭的可选底部状态栏 `(x, y, z)` 读数条**，兼顾极简看片与精密核数需求。
  - **验收标准**：默认状态画面保持极简零遮挡；开启色标与底部读数条后可实时显示当前色阶单位与鼠标落点物理值，PNG 导出依然纯净。

- **S-08 · [P2] 通知系统仅有一个 Banner 槽位，大量拒止提示只写入底部 `status`**
  - **证据**：[`SXMBrowserAppCore/UserNotice.swift:52-54`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/UserNotice.swift#L52-L54)、[`SXMBrowserNativeUI/Controllers/AppModel+DatasetOperations.swift:18-22`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+DatasetOperations.swift#L18-L22)
  - **影响**：新横幅（如渲染失败）会直接覆盖旧横幅（如部分扫描警告）；操作被忙碌锁拦截时仅静默写进左下角两行小字，用户往往以为点击无反应。
  - **修复方案**：将 `noticePresentation.banner` 升级为按严重程度排序的待处理队列；任何因并发锁或校验拒绝的用户动作至少给出一条轻量化 Toast。
  - **验收标准**：连续触发两个不同级别警告时不会互相覆盖丢弃；按钮被拦截时 100% 有明确反馈。

- **S-09 · [P2] 单次切图重复改写 3 次 `status` 触发多余视图刷新**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift:861-875`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift#L861-L875)
  - **影响**：一次切图依次写入 filename → `"Rendering..."` → filename，迫使读取 `status` 的底栏高频重建。
  - **修复方案**：将渲染态进度剥离为独立的轻量化状态标记，且 `status` 写入前检查新旧值判等。
  - **验收标准**：单次切图仅当文件夹级摘要文本实际变更时才刷新 `SidebarStatusFooter`。

- **S-10 · [P2] `lastFolder` 在扫描成功前写入，且 Release 构建保留工程示例目录探测逻辑**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel+DatasetOperations.swift:245, 737-762`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+DatasetOperations.swift#L245)
  - **影响**：打开损坏或无权限目录后，该失败路径仍会覆盖启动默认目录；`firstAvailableExampleFolder` 在正式版启动时遍历 cwd 上级目录（从 Finder 启动时 cwd 为 `/`）。
  - **修复方案**：仅在文件夹扫描成功并返回后持久化 `lastFolder`；将 `firstAvailableExampleFolder` 包裹于 `#if DEBUG`。
  - **验收标准**：打开失败文件夹不污染下次启动目录；Release 二进制不扫描 `/` 下级查找样例目录。

- **S-11 · [P2] 导出 PNG 在主线程写盘、跨 Actor 传递 `@unchecked Sendable` 及拖拽字典泄漏**
  - **证据**：[`SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift:418-426, 771`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/AppModel+SpectroscopyAndViewer.swift#L771)、[`SXMBrowserAppCore/RenderCoordinator.swift:5-11`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/RenderCoordinator.swift#L5-L11)
  - **影响**：大图 PNG 写入在 MainActor 上阻塞界面；`UncheckedSendableImage` 强行绕过 Swift 6 Sendable 检查；拖拽未完成取消时 `spectrumDragPayloads` 永不回收。
  - **修复方案**：`exportPNG` 写文件移入 `runDetachedCancellable` 并保留任务句柄；`RenderCoordinator` 内部改为传递原生 `Sendable` 的 `CGImage`，仅在 MainActor 包装 `NSImage`；拖拽结束或超出上限时清理 `spectrumDragPayloads`。
  - **验收标准**：大图导出无主线程卡顿，Swift 6 并发边界移除 `@unchecked Sendable` 图片包装。

- **S-12 · [P2] 键盘路由缺少 `Home`/`End`/`PageUp`/`PageDown`/`Space` 且侧栏视图判焦有误伤**
  - **证据**：[`SXMBrowserAppCore/BrowserKeyboardRouting.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/BrowserKeyboardRouting.swift)、[`SXMBrowserNativeUI/Views/Root/MainImageView.swift:782-850`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/MainImageView.swift#L782-L850)
  - **影响**：`interactiveControlHasFocus` 将所有 `NSControl` 均视为编辑态阻断，而 `NSTableView`/`NSOutlineView` 继承自 `NSControl`，侧栏获焦时 `Return`/`Esc` 失效；Single 模式下 `↑`/`↓` 无步进作用。
  - **修复方案**：白名单放行 `NSTableView` / `NSOutlineView` 的列表导航与打开动作，补齐 `Home`/`End`/`PageUp`/`PageDown` 与 `Space` Quick Look。
  - **验收标准**：侧栏焦点状态下按 `Return` 可进入 Single，按 `Space` 可预览，按 `Home`/`End` 跳至首尾。

- **C-12 · [P2] 代码重复、死代码、宽松启发式与潜在架构耦合**
  - **证据**：`RequestGate` 与 `HistogramRequestGate` 重复（[`RenderRequestGate.swift:152-267`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/RenderRequestGate.swift#L152-L267)）；FNV 哈希实现两份（[`SpectroscopyModels.swift:50-60, 381-391`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyModels.swift#L50-L60)）；`columnSchema` 为每次重绘重复计算的动态属性（`:128-130`）；URL 排序重复（`SXMParser.swift:575-584` / `SpectroscopyParser.swift:243-252`）；回归累加重复（`SXMRender.swift:441-525`）；Transfer 与 Models 去重逻辑重复（`DatasetMetadataTransfer.swift` vs `DatasetMetadataModels.swift`）；死代码（`loadFullFile`/`readMatrices`/`publishedDocument`/冗余 `UserDefaultsLegacyTagDefaultsAccess` 锁）；Core 层直接 `import AppKit`；模型 `Equatable` 仅比对 `id`；`parseZControllerOn` 兜底 `contains("on")` 过宽（`SXMParser.swift:807-813`）与 `findChannel` 子串 `"z"` 匹配和 `classifyChannel` 不一致（`:825-833`）；`POSIXDateParser` 未显式设置 `timeZone`；`ScaleBar.resolve` 隐式假定像素尺寸等比。
  - **修复方案**：合并泛型 `RequestGate<Configuration>`、共用 FNV 与线性回归 helper、将 `columnSchema` 固化为 `let`、移除 `SXMBrowserCore` 对 `AppKit` 的硬依赖（返回 `CGImage`）、收紧 `parseZControllerOn` 词元匹配并与 `classifyChannel` 统一规则、明确 `POSIXDateParser` 时区文档与 `ScaleBar` 显式宽度断言。
  - **验收标准**：`SXMBrowserCore` 实现零 `AppKit` 导入，重复 helper 消除，所有既有 322 项测试保持全绿。

- **C-13 · [P2] 自动化测试覆盖缺口**
  - **证据**：[`native/SXMBrowserNative/Tests/`](../../native/SXMBrowserNative/Tests)
  - **影响**：缺少以下高风险路径的自动化回归锁：真实 Nanonis `.sxm`/`.dat` 样本 Golden Fixture、`:SCANIT_END:` 跨越 64 KB 块边界、`.dat` 辅助列含 `NaN`、迁移后删除标签再迁移、`metadata-v1.json` 损坏恢复、`MatrixLoadCache` 优先级提升、缩略图防污染、像素级 `invert` / `transparentMissingValues` / `outputSize` 降采样断言、以及接入测试门禁的大矩阵性能基准。
  - **修复方案**：在 `v2.6.2` 与 `v2.7` 迭代中按功能点逐项补全对应 Swift Testing 用例。
  - **验收标准**：核心风险点 1:1 对应测试，测试总数提升至 345+ 项并稳定通过。

- **X-02 · [P2] 跨文件锁定通道与色阶（Lock Channel / Lock Scale）**
  - **证据**：[`ROADMAP.md`](../../ROADMAP.md#L148) 已列出需求但尚未实施。
  - **影响**：连续比对一系列不同偏压或掺杂浓度扫描图的相对高度/态密度变化时，每次切图自动重算 `1–99%` 会导致视觉标尺漂移，无法直观比较强度差异。
  - **修复方案**：在工具栏/Inspector 提供「锁定色阶（`⌘L`）」开关，锁定时保留固定 `[vmin, vmax]` 跨文件渲染。
  - **验收标准**：开启 `⌘L` 连续浏览同系列文件时色阶范围保持锁定不变，直至手动解锁或切换不同物理量纲的通道。

- **X-03 · [P2] 数字键快速打标签（Photo Mechanic 极速分拣工作流）**
  - **证据**：现有打标仅支持右键菜单与侧栏拖放。
  - **影响**：在数百张实验数据中挑片归类时鼠标右键菜单效率较低。
  - **修复方案**：支持 `⌥1`–`⌥9` 为当前选中文件一键切换前 9 个标签（并在 Toast 轻提示标签名）。
  - **验收标准**：选中文件后按 `⌥1` 即可毫秒级完成打标/取消打标并即时更新侧栏与标签计数。

- **X-04 · [P2] 会话状态恢复（浏览模式、选中文件与通道偏好）**
  - **证据**：当前重启仅恢复文件夹、`sidebarWidth` / `inspectorWidth` 与侧栏显隐。
  - **影响**：重启后强制回到 Grid 首项，中断之前正在精看的单图与通道状态。
  - **修复方案**：通过 `@SceneStorage` 保存 `mode`，并在元数据存储或轻量偏好中按 `datasetID` 记录上次选中文件的相对路径与各通道的 `processing`/`invert` 偏好。
  - **验收标准**：退出并重新打开应用后精确回到上次文件夹、视图模式与正在检视的文件。

---

## 4. 设计系统提案（Design System Tokens）

为彻底消除 13 个零散字号、11 种圆角、20 种内边距、46 处孤立透明度与 WCAG 对比度不达标问题，建议将全部视觉变量收敛至以下规范。**下方色值已在交互预览 [`preview.html`](./preview.html) 中完成 WCAG 2.1 实时校验，所有文本 ≥ 4.5:1、所有非文本 ≥ 3.0:1。**

### 4.1 动态语义色彩令牌（支持 Light / Dark / Increase Contrast）

应使用 Asset Catalog Color Sets 或 `NSColor(name:dynamicProvider:)` 注册动态色（以下 Hex 供直接落地与对照）：

| 令牌角色 | Light 值 | Dark 值 | 用途说明 |
| --- | --- | --- | --- |
| `bg.stage` | `#E9E9EA` | `#161617` | 纯中性无彩度看图舞台底（空态/网格/单图统一） |
| `bg.card` | `#FFFFFF` | `#222224` | 网格卡片、grouped Form 分组容器、抽屉背景 |
| `bg.raised` | `#F6F6F7` | `#1C1C1E` | 嵌套控件、图例底栏、Inspector 二级面板 |
| `bg.selected` | Accent 14% 叠于 Card | Accent 22% 叠于 Card | 列表行选中态（窗口失焦时回退为中性灰） |
| `border.subtle` | `#D9D9DC` | `#3A3A3D` | 卡片描边、控件轮廓、区域分割线 |
| `border.strong` | `#8E8E93` | `#6C6C70` | 科学绘图坐标系外框、高对比度边框 |
| `text.primary` | `#1D1D1F` | `#ECECEE` | 文件名、物理数值、主控件文字（`> 14:1`） |
| `text.secondary` | `#55585E` | `#A8ABB1` | 副标题、标签、次级元数据（`≥ 6.9:1`） |
| `text.tertiary` | `#6E7178` | `#8A8D93` | 三级辅助说明、时间戳（`≥ 4.8:1`） |
| `status.ok` | `#1E7B34`（配 `#F3FAF5` 底） | `#4CD07D`（配 16% 底） | `Feedback ON`、监听正常、`PASS` 状态（`≥ 5.0:1`） |
| `status.warn` | `#9A5B00`（配 `#FCF8F0` 底） | `#FFB340`（配 16% 底） | `Const. Height`、扫描/元数据警告（`≥ 5.1:1`） |
| `status.error` | `#B3261E` | `#FF6B60` | 损坏错误、失败提示、破坏性操作 |
| `status.info` | `#0B63C5` | `#5AA9FF` | 提示徽标、信息通知 |
| `accent` | 系统 Accent（`#007AFF`） | 系统 Accent（`#0A84FF`） | 选中框、活动手柄、焦点环 |

### 4.2 光谱曲线与测点双编码色板

继续保留 4 种线型冗余（`实线`、`[8,4]`、`[1,3]`、`[8,3,1,3]`），并将浅/深色画布拆分为独立调优的高对比色序列，同时将单图测点由纯色圆点升级为 **「颜色 + 数字序号（1…N）」** 双编码，与图例序号严格一一对应：

| 序号 | 浅色画布（加深高对比版） | 深色画布（提亮高对比版） |
| --- | --- | --- |
| `C1` | `#0072B2` | `#56B4E9` |
| `C2` | `#C24F00` | `#E69F00` |
| `C3` | `#007A5A` | `#2BC59A` |
| `C4` | `#B04A8C` | `#E08CC0` |
| `C5` | `#A86E00`（`4.3:1`） | `#F0E442`（`13.4:1`） |
| `C6` | `#2B8CC4`（`3.7:1`） | `#4E9BDB`（`5.9:1`） |
| `C7` | `#1D1F23` | `#E6E9EE` |

### 4.3 字号、间距、圆角与动效尺度

- **字号尺度（仅用 6 档）**：`10 pt`（等宽数字绘图刻度） / `11 pt`（辅助元数据、单位下标） / `12 pt`（次要正文、Form 控件） / `13 pt`（正文、侧栏主标题） / `13 pt semibold`（分节标题） / `15 pt semibold`（空状态标题）。
- **间距尺度（4 pt 栅格）**：`4 / 8 / 12 / 16 / 24 / 32 pt`（卡片正文内边距 `8 pt`、网格间距 `12 pt`、舞台外边距 `16 pt`）。
- **圆角尺度（统一 `.continuous`）**：`4 pt`（徽标/小缩略图/色条） / `6 pt`（按钮/输入框/列表行） / `10 pt`（网格卡片/Grouped 面板/绘图区） / `14 pt`（空状态卡片/弹窗）。
- **动效收敛**：反馈 `120 ms easeOut`，导航 `180 ms easeInOut`；卡片悬停**仅动画边框色**，移除所有网格卡片动态投影。
- **横向直方图规范**：高度约 `120 pt`，X 轴为带物理单位的信号值、Y 轴为像素计数（提供 `Log Y` 切换），柱条实时按当前选中调色板 LUT 着色；X 轴正下方对齐色条，Accent 圆点手柄支持拖拽与 `accessibilityAdjustableAction` 键盘步进。

---

## 5. 布局重构方案（与预览界面完全一致）

```text
+---------------------------------------------------------------------------------------------------+
| ● ● ●   | [◧] examples                        [ 网格 | 单图 ]  ‹ ›     [▓ Dusk Violet ▾] [Fit] [↑] [◨] |
|  [打开…] |     9 SXM · 18 DAT · 正在监听                                                               |
+---------+--------------------------------------------------------------+--------------------------+
| [🔍 搜索 (⌘F)] [记录时间 ↓]                                            |   [ 显示 | 信息 | 谱线 ]  |
| [ 全部 (9) | 标签 ]                                                    +--------------------------+
| ---------------------------------------------------------------------- | 通道        [ Z          ▾] |
| [图] Au1110365.sxm       [∿ 2]   <-- 28px 缩略图 + 原生 List(selection:) | 扫描方向     [ Fwd | Bwd ] |
|      Z · 4 × 4 nm · 512²             无内嵌卡片、失焦变灰、不强行居中   | 平面处理     [ Plane lin. ▾] |
| [图] Au1110363.sxm       [∿ 2]                                         |--------------------------|
|      Δf · 4 × 4 nm · 112²                                              | 调色板       [ Dusk Viol. ▾] |
| ...                                                                    | 反转色阶              [ ] |
|                                                                        | 范围预设 [Full|1-99%|2.5σ] |
|                                    [ 中性灰舞台 #E9E9EA / #161617 ]     |--------------------------|
|                                    • 网格：边到边图顶 r10 + 2pt 选中环   | 直方图 (m)       [ ] Log Y |
|                                      + 2行参数（Bias/Setpoint/时间）    |  [ 彩色横向直方图 ~120pt ] |
|                                    • 单图：右侧可开关竖向色标 + 比例尺   |  Min [-46.9 pm] Max [38.8] |
|                                      + 浮动缩放胶囊 [− Fit + ⤢]        |--------------------------|
|                                      + 可选底部坐标读数条（默认关闭）     | 显示屏幕色标          [✓] |
|                                      + 底部谱线抽屉（标题带类型徽标）     | 悬停读数条            [ ] |
+------------------------------------------------------------------------+--------------------------+
| ● 正在监听 · 9 个文件     ⌘R                                            |                          |
+------------------------------------------------------------------------+--------------------------+
```

### 各区域重点改动说明

1. **工具栏与调色板统一**：左侧栏开关右侧展示文件夹名与副标题（`9 SXM · 18 DAT · 正在监听`）；删除 `"STM"` 歧义标签，统一为带色块的调色板菜单并在下拉内选择作用范围（`仅当前图像 / 所有同类通道`）；仅在 Single 视图显示缩放预设；所有导出图标统一为 `square.and.arrow.up`。
2. **原生通顶侧栏**：开启 `allowsFullHeightLayout = true` 使侧栏自然融入交通灯区域并保持系统 vibrancy 材质；去除外框 `r8` 卡片，改为系统 `.sidebar` 列表，每行自带 `28×28 pt` 实时缩略图与高对比两行参数；顶部集成搜索框与单一排序钮（`记录时间 ↓`）；标签页展示色点过滤胶囊；底栏展示实时监听绿点状态。
3. **网格卡片**：图像边到边贴合卡片顶部（`r10` 顶圆角裁切），移除压住右上角数据的勾选徽标；选中态使用 `2 pt` Accent 外环与高亮标题；信息区增补两行参数（`通道 · 范围 · 分辨率` 与 `偏压 · 设定点 · 时间`），所有卡片按统一通道规则渲染，消除孤岛感。
4. **单图画布与谱线抽屉**：支持鼠标滚轮以光标为中心缩放、双击切换 Fit / 100%、浮动缩放胶囊（`− Fit + ⤢`）；画布旁增加可一键开关的屏幕色标（不进入 PNG 导出）以及默认关闭的底部 `(x, y, val)` 悬停读数条；抽屉标题栏接管 `bias spectroscopy` 类型胶囊使绘图框内无遮挡，并在曲线画布增加鼠标悬停十字线实时读值与数字编号双编码图例。
5. **三标签分组 Inspector**：顶部切换 `[显示 | 信息 | 谱线]`，全部采用原生 `Form(.grouped)` + `LabeledContent`（左标签右控件）；高频调节项位于首屏无需滚动；`Manual` 改由手柄拖动后动态出现 `"Custom"` 徽标替代冗余分段按钮；`信息` 页使用达标的 `status.ok` / `status.warn` 状态徽标呈现 `Feedback ON` / `Const. Height`。

---

## 6. 实施路线图

### Phase A · `v2.6.2「稳」`（预估 1 周）— 止血数据可靠性与低成本体验痛点

- **核心任务与涉及文件**：
  1. **C-01 / C-02 / C-03**：改造 [`LegacyTagMigration.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/LegacyTagMigration.swift) 完成标记逻辑；改造 [`DatasetMetadataModels.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/DatasetMetadataModels.swift) 与 [`DatasetMetadataStore.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserAppCore/DatasetMetadataStore.swift) 支持 `decodeIfPresent`、坏记录跳过与 `metadata-v1.corrupt-<ts>.json` 备份恢复；改造 [`SpectroscopyParser.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SpectroscopyParser.swift) 允许非选中列含 `NaN`。
  2. **S-03 / U-01 / S-07（最小版）**：[`ThumbnailPipeline.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers/ThumbnailPipeline.swift) 改为按路径精准失效 + `ThumbnailCard` 非取消 `nil` 重试一次；移除 [`GridBrowserView.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Grid/GridBrowserView.swift) 与 [`SidebarFileLists.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarFileLists.swift) 点击居中滚动；`NSAlert` 切换 Cancel 默认聚焦 + `hasDestructiveAction` + 保留删除文件标签快照。
  3. **U-06（快速色值修复）/ U-09（冲突修复）/ U-13 / S-10**：修正 Feedback 徽标与计数对比度、`⌘=` 快捷键、移除重复 `Select All`/`⌘O`、`NSText` 聚焦放行 `⌘⌫`、废弃 `compact()` 并用 `#if DEBUG` 包裹示例目录回退。
- **验收与新增测试**：在 `LegacyTagMigrationTests` 补充「删标后二次迁移不复活」测试；在 `DatasetMetadataStoreTests` 补充坏 JSON 备份重建测试；在 `SpectroscopyParserSafetyTests` 补充「辅助列含 `NaN` 曲线仍可绘制」测试；验证单击卡片 scroll delta = 0。

### Phase B · `v2.7「快」`（预估 2–3 周）— 消除主线程卡顿、闪白与系统级集成

- **核心任务与涉及文件**：
  1. **S-01 / U-02 / C-04 / C-05**：实现缩略图/上一帧占位切图、连发 40 ms 节流与 `±1` 后台预取；`ThumbnailCard` 改为纯值传递并去重阴影；[`SXMRender.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/SXMRender.swift) 实现单遍基础统计 + `p1/p99` 直方图/Quickselect 分离 + 4096 项 `UInt32` LUT 与 `vDSP` 向量化着色。
  2. **C-06 / C-07 / C-08 / C-09 / C-10 / C-11 / S-02**：修复 `MatrixLoadCache` 直接 `await task.value` 优先级继承；区分缩略图缓存策略避免挤占主图；`SXMParser` 使用 `pread` 与定向直写消除翻转拷贝、`CGDataProvider` 零拷贝、增量 `readHeader` + UTF-8 回退；`.dat` 改为打开时仅读头（`TaskGroup` 并行），谱图关联与搜索索引迁出主线程；元数据内存缓存减负。
  3. **X-01 / S-05 / S-06 / U-08 / 快捷命令**：落地实验文件夹监听 + 半写保护 + `⌘R`；单场景 `Window`（或每窗独立 Model）与 `.sxm`/`.dat` UTI 注册；实现鼠标滚轮光标锚定缩放、双击 Fit/100%、`Copy Image (⌘C)`、Quick Look (`Space`)、Open Recent。
- **验收与新增测试**：`SXMBrowserBenchmark` 512² 首帧中位数稳定 `≤ 12 ms`；64 MP 文件峰值内存 `< 600 MB`；1,000 SXM + 3,000 DAT 目录无 `> 100 ms` 卡顿；补齐 `MatrixLoadCacheTests` 优先级与 `SXMParserSafetyTests` 64 KB 跨块标记测试。

### Phase C · `v2.8「美」`（预估 3 周）— 设计系统全面重构与双端色带同步

- **核心任务与涉及文件**：
  1. **第 4 节令牌系统与动效收敛**：替换 [`AppTheme.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift) 硬编码三元色为 Asset Catalog 动态色（含 High Contrast），清理 7 个死令牌与 46 处孤立透明度。
  2. **第 5 节布局重构**：落地通顶原生 `List(selection:)` 侧栏（含 28 px 缩略图与 `.searchable`）、边到边网格卡片、三标签 Grouped Form Inspector、横向彩色直方图（含 `accessibilityAdjustableAction`）、统一调色板作用域菜单、可开关屏幕色标与默认关闭的底部读数条、谱图十字线读数与双编码测点。
  3. **U-16 色带同步**：将 `gwyddion` 与 `coolwarm` 发散色带写入 [`palettes.json`](../../native/SXMBrowserNative/Sources/SXMBrowserCore/Resources/palettes.json) 及 `PaletteName`，同步更新 `PaletteStoreTests`。
- **验收与新增测试**：针对 Light / Dark / Increase Contrast 三种外观建立 UI 快照与 WCAG 对比度自动化校验测试，确认全部组件无视觉裁切与对比度不达标。

### Phase D · 持续演进 — 架构彻底拆解与分拣效率增强

- **核心任务**：完成 **S-04**（将业务彻底从 `AppModel` 下沉到 `SelectionController`、`ImageViewerController`、`SpectroscopyController`）、**C-12 / C-13**（消除 `RequestGate` / FNV / 回归逻辑重复、`SXMBrowserCore` 剥离 `AppKit` 改为返回 `CGImage`、补全 Golden Fixture 与像素级断言）、以及 **X-02 / X-03 / X-04**（`⌘L` 锁定色阶、`⌥1`–`⌥9` 极速打标、`@SceneStorage` 会话状态恢复）。

---

## 7. 验收指标总表

| 验收维度 | 当前基线 | 目标门槛 | 测量方法 |
| --- | --- | --- | --- |
| **键盘连续切图（`→` 长按）** | 每次清空画布闪白、逐帧重渲 | 0 空白帧，高亮响应 `< 16 ms` | 30 张 512² SXM 连续切图录屏校验 |
| **512² 首帧渲染中位数** | `20.741 ms` | `≤ 12.0 ms` | `SXMBrowserBenchmark --files 500 --width 512` |
| **千级目录打开与搜索** | 主线程串行解析与 $O(N \cdot S)$ 过滤 | 主线程无 `> 100 ms` 卡顿 | 1,000 SXM + 3,000 DAT · Instruments Hangs |
| **64 MP 极限文件峰值内存** | `> 1.0 GB`（多份数组复制） | `< 600 MB` | Xcode Memory Gauge / `footprint` |
| **WCAG 2.1 对比度** | 状态徽标 `1.6–1.9:1`，亮曲线 `2.2:1` | 文本 `≥ 4.5:1`，图形/曲线 `≥ 3.0:1` | 自动化对照表 + [`preview.html`](./preview.html) 校验 |
| **鼠标单击防跳动** | 强行 `scrollTo(.center)` | 滚动位移严格为 `0 pt` | UI 测试断言单击前后 `scrollOffset` 不变 |

---

## 8. 架构风险与明确不建议做的事

1. **严守产品边界（Non-Goals）**：切勿在本软件内堆砌 Line Profile 剖面测量、FFT 滤波器、去划痕修图或论文排版合成导出面板，上述需求交由 Gwyddion / SpectraFox / Python 下游完成。
2. **严禁对 `.sxm` 使用 `mmap`**：实验目录常位于移动硬盘、SMB/NAS 实验室共享盘或仪器同步盘中；若文件在映射期间被远端截断或断开，访问映射页会直接触发不可捕获的 `SIGBUS` 闪退。必须保持基于文件描述符的 `pread` 安全读取。
3. **保留 `NSSplitViewController`，不要替换为 SwiftUI `NavigationSplitView`**：现有 `NSSplitViewController` 封装已经解决了最小宽度协调（`NativePaneLayout`）、窗口缩放时自动收起侧栏和拖动分栏时的实时响应等问题；改用 `NavigationSplitView` 会失去这些细粒度控制，风险高、收益低。要实现全高侧栏，只需开启 `allowsFullHeightLayout = true`。
4. **谨慎隔离 macOS 26+ Liquid Glass API**：工程最低部署版本为 macOS 14，任何面向现代液态玻璃工具栏或侧栏外观的 API 必须使用 `if #available(macOS 26, *)` 严格隔离，保障旧系统不崩溃、界面不退化。

---

## 9. 附录

### 9.1 快捷键调整对照表

| 功能 | 现状快捷键 | 建议快捷键 | 调整说明 |
| --- | --- | --- | --- |
| 切换左侧栏 | `⌥⌘1` | `⌃⌘S` | 对齐 Finder / Xcode / Notes 标准习惯 |
| 切换检查器 | `⌥⌘2` | `⌥⌘I` | 对齐 Preview / Finder / Xcode Inspector |
| 网格 / 单图切换 | 无 | `⌘1` / `⌘2` | 极高频模式切换直达 |
| 上一文件 / 下一文件 | 无 | `⌘[` / `⌘]` | 保留方向键导航，补充全场景翻页 |
| 放大图像 | `⌘+` | `⌘=`（兼容 `⌘+`） | 修复美式键盘需同时按 Shift 导致失灵的问题 |
| 复制当前图像 | 无 | `⌘C` | 写入 PNG + TIFF，便于粘贴至 Keynote / 报告 |
| 在 Finder 中显示 | 无 | `⇧⌘R` | 常用文件定位直达 |
| 快速预览 | 无 | `Space` | 呼出系统 `QLPreviewPanel` |
| 刷新目录 | 无 | `⌘R` | 配合实时监听做兜底手动刷新 |
| 锁定色阶 | 无 | `⌘L` | 跨文件定量对比必备 |
| 快速打标签 | 无 | `⌥1` – `⌥9` | 对应前 9 个标签极速分拣 |
| 恢复默认布局 | `⌥⌘0` | 保留 `⌥⌘0` | 延续既有记忆 |
| 移入废纸篓 | `⌘⌫` | 保留 `⌘⌫` | **第一响应者为 `NSText` 时自动禁用**，防止删除搜索框文本误删文件 |

### 9.2 旧设计令牌 → 新设计令牌映射表

| 旧实现（[`AppTheme.swift`](../../native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Root/AppTheme.swift)） | 处置策略 | 新令牌 / 实现方式 |
| --- | --- | --- |
| `gridStage` / `stage` | 合并并去蓝调偏色 | `bg.stage`（Light `#E9E9EA` / Dark `#161617`） |
| `cardSurface` / `elevatedCard` | 统一层级边界 | `bg.card`（`#FFFFFF` / `#222224`）与 `bg.raised`（`#F6F6F7` / `#1C1C1E`） |
| `selectedTile` | 语义混合态 | `bg.selected`（Accent 14% / 22% 叠加） |
| `tileBorder` / `hairlineBorder` | 合并动态边线 | `border.subtle`（`#D9D9DC` / `#3A3A3D`） |
| `plotBorder` | 统一高对比坐标框 | `border.strong`（`#8E8E93` / `#6C6C70`） |
| `plotAxisText` | 收归标准文本梯度 | `text.secondary`（`#55585E` / `#A8ABB1`） |
| `.green` / `.orange`（Feedback 徽标） | 替换为达标状态色 | `status.ok`（`#1E7B34` / `#4CD07D`）与 `status.warn`（`#9A5B00` / `#FFB340`） |
| `surface` / `control` / `toolbar` / `histogramFill` / `histogramStroke` / `histogramHandle` / `focusRing` | **删除** | 7 个从未引用的死令牌直接清理 |
| 视图内 46 处散落 `.opacity()` | 收敛入主题表 | 全部迁入 `AppTheme` 动态语义色 |

### 9.3 视觉与交互对比预览截图

> 以下截图由本地无头 Chrome 渲染 [`preview.html`](./preview.html) 自动生成；左侧「现状」基于源码像素尺寸与硬编码色板复原，右侧「优化方案」落地了第 4、5 节完整方案，底部面板实时计算 WCAG 2.1 对比度。

**1. 网格视图（浅色外观）对比：现状标注 vs 优化方案**

| 现状复原（浅色 · Grid · 含 9 处问题标注） | 优化方案（浅色 · Grid · 全部对比度 PASS） |
| --- | --- |
| ![现状浅色网格](./preview/shots/current-light-grid.png) | ![优化方案浅色网格](./preview/shots/proposed-light-grid.png) |

**2. 单图 + 谱图抽屉视图（深色外观）对比：现状 vs 优化方案**

| 现状复原（深色 · Single · 含问题标注） | 优化方案（深色 · Single · 含色标/缩放胶囊/横向彩色直方图） |
| --- | --- |
| ![现状深色单图](./preview/shots/current-dark-single.png) | ![优化方案深色单图](./preview/shots/proposed-dark-single.png) |

### 9.4 如何打开与操作交互式预览 `preview.html`

- **打开方式**：在 Finder 双击打开 [`preview.html`](./preview.html)（或终端执行 `open sxm-browser-macos/design/review-2026-11/preview.html`）。该文件为**完全自包含的单文件 HTML（约 863 KB）**，内置了真实解码的 9 张 Au(111) STM/nc-AFM `.sxm` 数据、18 条 `.dat` 点谱及全部调色板 LUT，不依赖本地服务器或外部网络。
- **顶部控制栏**：可实时切换 `方案（现状 / 优化方案）`、`外观（浅色 / 深色）`、`视图（Grid / Single）`，在「现状」模式下可开关 `标注问题` 并点击或悬停红色编号圆点查看缺陷说明。
- **可实操交互**：
  - 在「优化方案 · Grid」下单击选卡不再触发居中跳动，双击任意卡片或按 `Enter` 进入 Single，方向键可在网格中二维移动；
  - 在「优化方案 · Single」下支持鼠标滚轮缩放、双击切换 Fit / 100%、拖动横向直方图手柄实时重绘图像（且自动出现 `Custom` 标记）、开关右侧竖向色标与底部 `(x, y, val)` 悬停读数条、以及在点谱图上悬停查看十字线实时坐标读数；
  - 窗口下方可实时对照两种方案在浅/深色下的设计令牌色块及 WCAG 2.1 实时计算通过情况。
