# SXM Browser

本地 macOS 原生工具，用来快速浏览与检查 Nanonis `.sxm` 扫描图像及 `.dat` 点谱文件，基于 **Swift 6 + AppKit / SwiftUI** 构建，适用于 Apple Silicon 与 macOS 14+。

当前发行版本：**v3.1.0**（Build 100，Apple Silicon · macOS 14+）。

> [!NOTE]
> **实验数据只读保护原则**：SXM Browser **绝不会向**实验数据文件夹写入任何隐藏文件、缓存或旁车元数据文件；全部标签与数据集元数据均隔离存储在应用本地目录。

## 目录结构

| 目录 / 文件 | 定位 | 说明 | 是否纳入 Git |
| --- | --- | --- | --- |
| [`native/SXMBrowserNative/`](./native/SXMBrowserNative) | **macOS 原生源码（Swift 6 · `v3.1.0` Build 100）** | `SXMBrowserCore` / `SXMBrowserAppCore` / `SXMBrowserNativeUI` / `SXMBrowserNative`、应用 Bundle 资源（`Info.plist` / `AppIcon`）与单元测试 | 已纳入仓库 |
| [`scripts/`](./scripts) | **构建、验证与发版脚本** | Release `.app` 构建签名、全量测试、阶段二验收、缓存清理与检查点备份脚本 | 已纳入仓库 |
| [`design/`](./design) | **设计与审计文档** | `v3.0.0` 实施审计台账、架构审查方案与配色调研数据 | 已纳入仓库 |
| [`ROADMAP.md`](./ROADMAP.md) / [`CHANGELOG.md`](./CHANGELOG.md) | **路线图与变更日志** | 演进路线、架构基线与版本变更记录 | 已纳入仓库 |
| `examples/` | **实验与验证数据集** | 包含 `Au111*.sxm` 扩展样本及 `examples/example-graph/` 标准验证集（6 个 `.sxm` 与 18 个 `.dat`），供本地冒烟校验与测试读取（只读） | 本地保留（已在 `.gitignore` 中排除） |

## macOS 原生版

本地构建产物与系统安装位置：

```bash
open "./SXM Browser.app"
# 或从系统应用程序菜单启动（打包同步后）：
open "/Applications/SXM Browser.app"
```

它是 SwiftUI/AppKit 写的本地 macOS 应用，不启动本地网页服务，也不依赖浏览器。常用脚本：

```bash
./scripts/build_native_app.command   # 构建并签名 Release App (./SXM Browser.app)
ditto "./SXM Browser.app" "/Applications/SXM Browser.app" # 同步至系统应用程序目录
./scripts/test_all.command           # 运行全量单元测试
./scripts/clean_builds.command       # 清理过期 .build-* / .build-cache-*（加 --all 清理全部）
```

阶段二完整验收使用单一入口：

```bash
./scripts/validate_stage2.command \
  --sample-dir "/path/to/example-graph"
```

不传参数时会优先检查仓库内的 `examples/example-graph`（并兼容父目录中的 `examples/example-graph` / `example-graph`），不会回退到其他样例目录。
该入口依次执行平台检查、全量测试、Debug 与 Release/App 构建、App 包检查、
标准样例 Smoke，以及固定 500 个 512×512 文件的性能门槛；任一步失败都会返回非零状态。

使用仓库外的标准样例执行可靠性 Smoke：

```bash
cd native/SXMBrowserNative
swift run -c release SXMBrowserSmoke \
  --canonical-sample "/path/to/example-graph"
```

该检查要求样例精确包含 6 个标准 SXM 和 18 个标准 DAT 文件，并会验证所有
SXM payload、默认矩阵、谱图数据、内置调色板以及首图渲染。检查不再猜测当前
目录中的样例位置；缺少文件、存在解析问题或关键结果为空时都会返回非零状态。

原生性能快速检查：

```bash
cd native/SXMBrowserNative
swift run -c release SXMBrowserBenchmark \
  --files 500 \
  --width 512 \
  --height 512 \
  --trials 5 \
  --max-scan-ms 1000 \
  --max-image-ms 100 \
  --max-thumbnail-ms 100
```

基准会在本机临时目录生成可复现的 500 个 512×512 SXM 文件；fixture 生成与
校验不计入时间。扫描、未缓存首图和未缓存首缩略图各预热一次后采样 5 次，
输出全部样本和中位数，并在任一中位数超过门槛时返回非零状态。性能门槛仅在
Apple Silicon、macOS 14+ 的 Release 构建中执行。

## 版本与备份检查点

每个可独立测试和回退的逻辑修改使用一次检查点流程：

```bash
./scripts/version_checkpoint.command "修改摘要"
# 运行对应测试，并精确暂存、提交本次逻辑修改
./scripts/backup_checkpoint.command "已通过的测试摘要"
```

版本脚本会同时预生成并校验 `Info.plist` 与 `CHANGELOG.md`，确认上一提交已有
可验证 Bundle 后才发布构建号；重复执行不会再次递增。备份脚本只接受已提交、
非 detached HEAD、测试摘要非空且清单为标准 TSV 的状态。Bundle 会先在事务
目录验证，再通过可恢复收据发布；异常中断后重新运行备份脚本会先完成已有事务，
不会重复创建记录。锁只会自动回收本机上能够确认原进程已退出的记录，其他锁应
先人工检查，不能直接删除。

旧清单的字面 `\t` 分隔符只通过显式迁移处理：

```bash
./scripts/migrate_backup_manifest.command --check
./scripts/migrate_backup_manifest.command --apply
```

`--check` 只校验并报告，不修改清单；`--apply` 会先在备份根目录永久保存一份
按原始 SHA-256 命名的逐字节副本，再原子发布标准 TSV。正常备份不会隐式迁移
旧清单。检查点脚本的临时仓库故障与恢复测试可单独运行：

```bash
./scripts/tests/checkpoint_workflow_test.command
```

语义版本 annotated tag、包含该精确 tag object 的 Bundle 和标准样例都准备好后，
使用恢复演练生成里程碑源码包：

```bash
./scripts/milestone_checkpoint.command \
  v3.0.0 \
  --sample-dir "/path/to/example-graph"
```

脚本会从标准清单自动选择最后一个包含相同 annotated tag object 的 Bundle，
克隆后执行完整文件系统检查、tag checkout 和阶段二验收，再从恢复仓库的 tag
生成不含构建物、App、缓存、样例或旧备份的源码 ZIP。ZIP 和清单使用同一套
可恢复事务发布；中断后重新执行会先完成原事务，不会生成重复记录。

原生源码在：

```text
native/SXMBrowserNative
```

包含 4 个核心代码目标：`SXMBrowserCore`（`pread` 零拷贝解析与 `O(n)` 增量扫头 / `fastMinMax` 与 Quickselect / 4,096 项 RGBA8888 LUT + `Accelerate` vDSP 渲染 / sRGB 与透明 `NaN` 着色 / 6 套 257-stop 调色板）、`SXMBrowserAppCore`（主图与缩略图缓存隔离及优先级转发 / `RenderCoordinator` 零拷贝悬停采样 / 原子持久化与损坏备份恢复 / `1-2-5` 科学刻度 / `SXMCardSummary` 与结构化采集参数 / 二维网格导航 / `ManualAssociationRemovalPlan`）、`SXMBrowserNativeUI`（`@Observable` 域控制器与 572 行轻量 `AppModel` 组合根 / 每窗口独立 `AppModel` + `SharedAppServices` / FSEvents 实时监听 / Sheet 删图与 `UndoManager` 无损还原 / 纯 Swift 动态 `NSColor` 深浅色与高对比度主题 / 模块化视图）与 `SXMBrowserNative`（轻量 `@main` 入口 / 多窗口 `WindowGroup` / `.sxm` & `.dat` 系统 UTI 关联打开与标准菜单命令），以及 `SXMBrowserSmoke`、`SXMBrowserBenchmark` 验收工具。架构基线与演进路线见 [ROADMAP.md](ROADMAP.md)，`v3.0.0` M1–M4 详细审计台账见 [design/v3.0-plan.md](design/v3.0-plan.md)。

### `v3.1.0`（Build 100）更新摘要

- **谱学解析与渲染提速**：引入 POSIX `pread` + 原始 `UInt8` 字节流快速浮点解析、`SpectroscopyCurvePipeline` 按键/路径局部信号与分批后台并发水化、`SpectroscopyPlotCrosshairOverlay` 悬停层隔离及稳态 min/max 曲线抽稀。
- **Gwyddion 均值平面与平整化修正**：新增 `Mean plane (Gwyddion)`（保持原始均值高度的有限样本最小二乘去倾斜），保留 `Raw`、`Plane linear fit`、`Subtract linear fit` 并修正行扣除/求导中的大偏置精度抵消问题。
- **原生 AppKit 顶栏与 Inspector 修复**：迁移窗口工具栏至原生 `NSToolbar`（侧栏切换按钮贴合红绿灯边缘，`Open…` 置入侧栏顶栏、`Export` 默认可见）；修复直方图 `Min`/`Max` 错位、标题换行与失焦误切换 `Custom` 问题。
- **跨窗口与一致性修复（5 P1 + 5 P2）**：按 `datasetRevision` 隔离多窗口共享 `MatrixLoadCache`、`ProcessedRenderKey` 纳入 `modifiedTime` 防止覆写陈旧缓存、统一 Grid/Single 谱点序号、修复 `exportPNG`/QuickLook 锁尺与 `.grid` 状态同步及目录监听延迟守卫等。

### `v3.0.0` 里程碑摘要（M1–M5 已完成）

- **M1 · 数据可靠性底座**：旧标签迁移容错不复活（`.completedWithIssues`）、`metadata-v1.json` 损坏备份与可恢复重建、`.dat` 非目标辅助列 `Double.nan` 保留、`O(n)` `[0x1a, 0x04]` 扫头与 UTF-8/ISO-Latin1 解码、Core/AppCore 零 `AppKit`、统一 `AppTheme.formattedSI` 与外部单位后缀、`gwyddion` 与 `coolwarm` 257-stop 调色板（AFM/`Δf` 默认保留 `Basic gray`）。
- **M2 · 渲染与 IO 性能引擎**：512² 首帧渲染中位数 **`4.404 ms`** / 缩略图 **`2.196 ms`**，64 MP 极限文件峰值内存 **`514.94 MiB`**，1,000 `.sxm` + 3,000 `.dat` 目录主线程阻塞 **`< 43 ms`**（380/380 测试全绿）。
- **M3 · 架构拆解与系统集成**：`AppModel.swift` 精简至 **`572` LOC**，每窗口独立 `AppModel` + `SharedAppServices`、`.sxm`/`.dat` UTI 与 Finder/Dock 打开、FSEvents `DatasetFolderWatcher` 半写保护、Sheet 删图确认与 `⌘Z`/Toast 还原、跨文件色阶/通道锁（`⌘L`）、`⌥1–9` 快捷打标与侧栏手动关联重置（416/416 测试全绿）。
- **M4 · 设计系统与原生 UI 重构**：纯 Swift 动态 `NSColor`（Light / Dark / High Contrast）、统一中性 `bgStage`、零点击跳动、值类型 `ThumbnailCard` 与两行 `SXMCardSummary`、全高原生 `List(selection:)` 侧栏（`28×28` 缩略图与实时监听底栏）、3 标签 `.grouped` Inspector（完整保留 `Δf Min/Max`）、横向 LUT 彩色直方图（`Log Y` + VoiceOver 手柄）、统一调色板/作用域菜单、光标锚定滚轮缩放与缩放胶囊、可选屏幕色条与默认关闭的 `(x, y, z)` 悬停读数、1:1 编号高对比谱点/图例及悬停十字准星（M4 基线 **450/450** 自动化测试通过；M5 持续补齐回归测试并执行封版门禁）。

当前原生版已包含：多窗口独立浏览与共享只读缓存、Finder/Dock 关联打开 `.sxm`/`.dat`/文件夹与 `Open Recent`、FSEvents 实时目录监听与半写保护、`⌘R` 增量刷新、按文件名/记录时间/修改时间排序、侧栏右键应用内 `Open` 与 D10 重置手动关联、无跳动缩略图网格与混排网格二维方向键导航、Single 光标锚定滚轮缩放与浮动缩放胶囊、`:SCAN_DIR: up` 纵向方向归一化、按通道类型区分的默认配色与处理规则、工具栏/Inspector 双向同步调色板与作用域（单图 / 同类通道）切换、6 套 257-stop 调色板、全链路 sRGB 色彩管理、`NaN` 停扫区域透明棋盘底板、深浅色与高对比度自适应科学绘图、谱图 `.dat` 并发扫头与按需曲线加载、编号 1:1 测量标记/图例与曲线悬停十字准星、标签与数据集元数据持久化及导出导入、`⌥1–9` 快捷打标、Sheet 确认与 `⌘Z` 无损撤销移入废纸篓、跨文件色阶锁定（`⌘L`）、Inspector 3 标签分组（`Display` / `Info` / `Spectra`，含 `Δf Min/Max` 与可检索 `Raw Header`）、支持 SI 单位与外部单位标签的 Color Scale、无极实时拖拽横向 LUT 直方图（`Log Y` + VoiceOver）、可选屏幕竖向色条、默认关闭的底部 `(x, y, z)` 悬停读数条、剪贴板图像复制（`⌘C`）、Quick Look 预览（`Space`）及纯 PNG 导出（`⇧⌘E`）。

也可以直接把包含 `.sxm`、`.dat` 的文件或文件夹拖到窗口/Dock 图标中打开（拖入或从 Finder 打开 `.dat` 时会自动打开所在目录、定位所属 `.sxm` 并聚焦对应谱线）。在侧栏右键条目选择 `Open`，可直接在应用内切换至 Single 大图视图。

常用快捷键：

- `Cmd+O`：打开文件夹（`File -> Open Recent` 支持最近 10 个文件夹与一键清空）。
- `Cmd+R`：增量刷新当前文件夹（同步触发目录半写核对与重组）。
- `Shift+Cmd+R`：在 Finder 中显示当前选中文件。
- `Space`：Quick Look 预览当前选中文件（`.sxm` 使用渲染图，`.dat` 直接预览；文本输入聚焦时不拦截）。
- `Cmd+C`：复制当前渲染图像（无损 PNG + TIFF 至剪贴板；文本输入聚焦时保留标准文本复制）。
- `Cmd+F`：聚焦左侧原生文件名搜索框（同时匹配 `.sxm` 与关联 `.dat`，支持 100 ms 防抖与 `Escape` 清空）。
- `Cmd+A`：焦点位于搜索框或数值输入框时全选文本；否则全选当前可见 `.sxm` 文件。
- `Cmd+Delete`：在窗口 Sheet 确认后将选中的 `.sxm` 文件移入废纸篓，并可通过 `Cmd+Z` 或 Toast「撤销」无损还原文件与标签、手动谱图关联及轴偏好元数据。
- `Cmd+1` / `Cmd+2`：切换 Grid 网格与 Single 单图视图（Grid 下 `Return` / 小键盘 `Enter` 进入 Single，Single 下 `Esc` 返回 Grid）。
- `Cmd+[` / `Cmd+]`：上一张 / 下一张文件（同时支持方向键、`Home` / `End` / `PageUp` / `PageDown`）。
- `Cmd+=` / `Cmd+-` / `Cmd+0` / `Cmd+9`：放大 / 缩小 / 实际大小（100%）/ 适应窗口；Single 画布亦支持鼠标滚轮以光标为锚点缩放及双击画布切换 Fit / 100%。
- `Cmd+L`：跨文件锁定颜色标尺（切换至不同物理量纲通道时自动解锁并轻提示）。
- `Option+1`–`Option+9`：为当前选中文件快速切换前 9 个标签。
- `Ctrl+Cmd+S`：显示/隐藏左侧文件栏。
- `Cmd+Option+I`：显示/隐藏右侧 Inspector。
- `Cmd+Option+0`：恢复默认布局。
- `Shift+Cmd+E`：导出当前纯 PNG（不含缩放胶囊、屏幕色条、比例尺或悬停读数）。

## 已有功能

- **多窗口与实时目录监听**：每个窗口维护独立浏览状态并共享只读矩阵缓存与原子元数据存储；通过 FSEvents（`DatasetFolderWatcher`）监听工作目录 `.sxm`/`.dat` 增删改，经 250 ms×2 稳定性核对与完整性校验后安全增量入库，保留当前选中项与滚动位置，侧栏底部实时展示监听绿点与文件计数；支持通过 `.sxm`/`.dat` 系统 UTI 从 Finder/Dock 直接打开。
- **原生全高侧栏与卡片网格**：采用 `NSSplitViewController` 通顶侧栏与原生 `List(selection:)` 列表，每条 `.sxm` 附带 `28×28` 实时缩略图与聚焦/失焦对比度适配，支持标签色点、`⌥1–9` 提示、关联 `.dat` 拖拽重绑定、`"Reset to Automatic Association"` 右键恢复及缺失目标提示；主网格卡片支持 120 / 160 / 220 pt 自适应密度、真实二维方向键导航、两行精简物理摘要（`SXMCardSummary`）与 2 pt 选区外环，指针点击零意外滚动跳动。
- **标准菜单、工具栏与自适应内容区**：顶部集成文件目录标题与文件/监听摘要、单一调色板选择器（含显式 sRGB 色块与 `Current Image` / `All Similar Channels` 作用域单选，与 Inspector 双向同步）以及仅在 Single 模式显示的聚合缩放预设菜单；全内容区采用无偏色中性舞台 `bgStage`，曲线图与直方图画布基于纯 Swift 动态 `NSColor` 自适应 Light / Dark / High Contrast 三种系统外观。
- **单图浏览与无遮挡科学辅助**：Single 模式切换文件保留缩略图/上一帧防闪白占位，超过 80 ms 才显示轻量进度并带 40 ms 按键连发防抖与 `±1` 预取；支持光标锚定滚轮缩放、双击 Fit/100%、左下角浮动缩放胶囊与右下角 `1-2-5` 比例尺（自动避让）；支持在 Inspector 开关屏幕竖向 `Screen Colorbar` 与默认关闭的底部 `(x, y, z)` 悬停读数条（由 `RenderCoordinator.processedSample` 零额外内存直读）。
- **科学成像、6 套调色板与物理分类默认规则**：解码阶段对 `:SCAN_DIR: up` 纵向翻转归一化使 `+Y` 朝上；支持通道、Forward/Backward、常用处理模式（`Raw`、`Mean plane (Gwyddion)`、`Plane linear fit`、`Subtract linear fit`，并保留旧版配置兼容解码）与跨文件标尺/通道锁定：
  - **Topography（`Z` / `Height` / `Topography`）**：默认 **Dusk Violet** + `Plane linear fit`（`Double` 精度最小二乘平面扣除）。
  - **Conductance / Current（`Current`、`dI/dV`、`LI Demod` 等）**：默认 **Dusk Violet** + `Raw`。
  - **AFM / PLL（`Frequency Shift`、`Amplitude`、`Excitation`、`Phase`）**：默认 **Basic gray** + `Raw`。
  - **内置 6 套 257-stop 调色板**：**Dusk Violet**、**Ink Violet**、**Ember**、**Basic gray**、**Gwyddion**、**Coolwarm**。
- **`.dat` 谱学联动与高对比曲线图**：并发仅读头扫描目录，打开单图按需加载曲线；保留非目标辅助列中的 `NaN` 并在选定 `(X, Y)` 列存在非有限点时准确断线；图上编号圆点（`1…N`）与抽屉图例 1:1 双重编码对应，浅/深画布采用高对比 7 色谱板，并支持鼠标悬停十字准星与最近采样点 `(X, Y)` 实时读数。
- **3 标签分组 Inspector 与横向 LUT 直方图**：顶部 `[Display | Info | Spectra]` 分组表单在 1280×800 首屏即可直达常用显示控件与横向 ~112 pt LUT 彩色直方图（支持 `Log Y`、`Full | 1–99% | 2.5σ` + 动态 `Custom` 徽标、无极实时拖拽色阶、VoiceOver 无障碍调节手柄、外部只读单位后缀 `ScaleField` 与科学计数法/`p`/`n`/`u`/`µ`/`m`/`k`/`M`/`G` 解析）；`Info` 标签完整保留 `Δf Min` / `Δf Max` 极值卡片、反馈徽标、采集参数卡片与可检索 `Raw Header`。
- **无损文件与元数据管理**：基于安全域书签的标签管理、原子写入与损坏自动备份恢复、`com.sxmbrowser.dataset-metadata` (v1) 便携元数据导出/预览/导入；删除确认使用窗口 Sheet，通过 `UndoManager` 与 Toast 支持连同标签、手动关联和轴偏好一起撤销恢复；导出纯 PNG（`⇧⌘E`）保持纯净不透明 sRGB 像素，不含任何叠加 UI。

## 性能策略

- **模块分层与瘦身组合根**：`AppModel.swift` 精简为 **572** 行组合根，状态拆入 `@Observable` 域控制器与版本号缓存的派生列表；`SXMBrowserCore` 与 `SXMBrowserAppCore` 保持 0 处 `import AppKit`；`ThumbnailCard` 采用纯值类型 `Equatable` 传参，切选仅重绘前后两张卡片；每窗口独立 `AppModel` 通过 `SharedAppServices` 共享只读缓存与存储。
- **极速渲染与零拷贝 IO**：`SXMParser` 全程使用 `pread` 文件描述符读取并定向直写，消除两次整图翻转拷贝，通过 `CGDataProvider` 零拷贝生成 `CGImage`；`fastMinMax` 单遍统计加速自动色阶与缩略图，直方图使用 Welford + 分块可取消 Quickselect 计算精确 `p1`/`p99`；着色阶段采用 4,096 项预打包 `[UInt32]` RGBA8888 LUT（正反双表）配合 `Accelerate`（`vDSP`）向量化运算，在 500×512×512 基准中实现首帧中位数 **`4.404 ms`**、缩略图中位数 **`2.196 ms`**。
- **内存隔离与大文件控制**：`MatrixLoadCache` 将交互主视图缓存（`.primary`，512 MiB 预算）与缩略图读取（`.ephemeral`）隔离，支持异步优先级转发与独立取消；`RenderCoordinator.ProcessedPayload` 仅保留处理后显示矩阵与统计量，使 64 MP 极限文件实测峰值内存稳定在 **`514.94 MiB`**；底部 `(x, y, z)` 悬停读数直接采样已缓存的显示矩阵，零额外内存驻留。
- **千级目录与并发调度**：目录扫描阶段 `.sxm` 仅读头不加载矩阵，`.dat` 通过 `TaskGroup` 并发仅读头（64 MiB 单文件上限 + 256 KiB 头部预检 + `POSIXDateParser` 复用）并在单图按需通过 `SpectroscopyCurvePipeline` 加载曲线；`associateSpectra` 迁入后台线程并用 `O(1)` 索引替代线性遍历，使 1,000 `.sxm` + 3,000 `.dat` 目录打开与搜索主线程阻塞控制在 **`< 43 ms`**。
- **视口优先与无极交互**：`ThumbnailPipeline` 采用 LIFO 并发门控（`AsyncLimiter(limit: 4, order: .lifo)`）及按标准化路径精准失效；`InstantClickOverlay` 消除单击延迟；直方图拖拽保持同矩阵原地保帧与零延迟单飞合并调度；关闭最后一个窗口即直接退出应用。

## 当前限制

- 当前支持 Nanonis 大端序单精度浮点（`FLOAT MSBFIRST`）`.sxm` 扫描文件与 ASCII `.dat` 点谱文件（`.dat` 单文件上限 64 MiB，`.sxm` 最大像素上限 64 MP）；暂不支持 `.3ds` 网格谱及整型/小端序 `.sxm` 编码。
- 原生应用需要 Apple Silicon 与 macOS 14 或更高版本（任何 macOS 26+ 外观微调均隔离于版本判断内，确保 macOS 14+ 完整兼容）；旧 WebUI/Python 服务已移除。
