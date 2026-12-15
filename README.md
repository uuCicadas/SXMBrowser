# SXM Browser

本仓库用于开发与维护 **SXM Browser（macOS 原生版 `v3.1.0` Build 100）**——一款面向扫描探针显微镜（SPM / STM / AFM）实验的高速、只读 Nanonis `.sxm` 扫描图像与 `.dat` 谱学浏览工具，基于 **Swift 6 + AppKit / SwiftUI** 构建，适用于 Apple Silicon 与 macOS 14+。

---

## 目录分类说明

| 目录 / 文件 | 定位 | 说明 | 是否纳入 Git |
| --- | --- | --- | --- |
| [`sxm-browser-macos/`](./sxm-browser-macos) | **macOS 原生版（Swift 6 · `v3.1.0` Build 100）** | macOS 原生客户端、AppKit/SwiftUI 界面、`Accelerate` vDSP + `pread` 高速引擎、`SXMBrowserCore` / `SXMBrowserAppCore` / `SXMBrowserNativeUI`、性能基准与发版脚本 | 已纳入仓库 |
| `examples/` | **实验与验证数据集** | 包含 `Au111*.sxm` 扩展样本及 `examples/example-graph/` 标准验证集（6 个 `.sxm` 与 18 个 `.dat`），供本地冒烟校验与测试读取（只读） | 本地保留（已在 `.gitignore` 中排除） |
| [`README.md`](./README.md) | **仓库总览文档** | 当前文件：说明项目目录结构、核心特性与快速导航 | 根仓库说明文档 |

> [!NOTE]
> **实验数据只读保护原则**：SXM Browser **绝不会向**实验数据文件夹写入任何隐藏文件、缓存或旁车元数据文件；全部标签与数据集元数据均隔离存储在应用本地目录。

---

## 核心特性

1. **科学解析与平整化引擎**：
   - `.sxm`（32 位大端浮点、`:SCAN_DIR: up/down` 垂直标准化、`Fwd/Bwd` 水平翻转、通道智能分类）与 `.dat` 原始字节流并发扫头及按需曲线解析；
   - 双精度面线性拟合（`Plane linear fit`）、Gwyddion 均值平面扣除（`Mean plane (Gwyddion)`）、行线性拟合（`Subtract linear fit`）、`NaN` 透传棋盘格底图与显式 `sRGB` 纯 PNG 导出。
2. **macOS `v3.1.0`（Build 100）原生性能与体验**：
   - 在 `v3.0.0`（`pread` 零拷贝 IO、4,096 项 RGBA8888 LUT + `Accelerate` vDSP 向量化着色、每窗口独立状态与 `SharedAppServices`、FSEvents 实时监听、可撤销废纸篓删图及纯 Swift 动态深浅色/高对比度 UI）基础上，新增原生 `NSToolbar` 窗口顶栏与边缘侧栏开关、原始字节流 `.dat` 极速解析与按需曲线管线、Gwyddion `Mean plane` 平整化，以及多窗口缓存隔离/直方图基线/标记编号等稳定性修复。
3. **内置 6 套 257-stop 科学配色**：
   - STM 通道默认采用 `Dusk Violet`，同时内置 `Ink Violet`、`Ember`、`Basic gray`、`Gwyddion`、`Coolwarm` 共 **6 套** 257-stop 调色板，支持工具栏与 Inspector 双向实时切换；AFM / PLL 通道默认保留 `Basic gray`。
4. **便携数据集元数据（`com.sxmbrowser.dataset-metadata` v1）**：
   - 支持通过 `File -> Export Metadata…` / `Import Metadata…` 无损导出、预览与合并数据集标签、手动 `.dat/.sxm` 关联、隐藏谱线状态和坐标轴偏好 JSON 文件。

---

## 快速导航

- 查阅 macOS 原生版架构、特性、快捷键与构建说明：[**`sxm-browser-macos/README.md`**](./sxm-browser-macos/README.md)
- 查阅演进路线与架构基线：[**`sxm-browser-macos/ROADMAP.md`**](./sxm-browser-macos/ROADMAP.md)
- 查阅版本变更记录：[**`sxm-browser-macos/CHANGELOG.md`**](./sxm-browser-macos/CHANGELOG.md)
