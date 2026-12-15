# Changelog

All notable local builds of SXM Browser are recorded here.

## Unreleased

## 3.1.0 - 2026-11-30

- Build 100 (2026-11-30): Speed up spectroscopy curve loading, add Gwyddion mean plane subtraction, fix Inspector Histogram alignment, complete AppKit toolbar/sidebar preview parity, and resolve v3.0.0 audit bugs:
  - Spectroscopy Performance (`SpectroscopyCurvePipeline`, `SpectroscopyParser`, `SpectroscopyModels`, `SpectroscopyPlotView`, `SingleSpectroscopyDrawer`): replace global `resolutionRevision` O(N²) broadcast with per-key/path signals (`CurveResolutionSignal` / `pathSignals`) and batched off-MainActor loading; add raw-byte POSIX `pread` + fast ASCII float `.dat` parsing (`f/p/n/u/µ/m/k/M/G` and `N/A`/`NaN`/`Inf` support); cache `standardizedFileURL` & order-preserving group resolution (`replacingSpectraPreservingOrder(_:)`) with `ResolvedSpectrumStamp` validation and constant multi-batch `scopedToken`; isolate hover crosshair overlay (`SpectroscopyPlotCrosshairOverlay`); and enable settled min/max curve decimation.
  - Flattening Audit & Gwyddion Mean Plane Subtraction (`SXMModels`, `SXMRender`): add `ProcessingMode.gwyddionMeanPlane` (`"Mean plane (Gwyddion)"` — finite-sample OLS tilt subtraction preserving original mean height) and curated `ProcessingMode.displayCases` (`Raw`, `Mean plane (Gwyddion)`, `Plane linear fit`, `Subtract linear fit`) while keeping legacy enum `rawValue`s decodable; fix precision/cancellation/non-finite handling across `lineMeanSubtract`, `rowLinearRegression`/`lineLinearFit`/`lineSlopeSubtract`, and `lineDifferentiate`.
  - Inspector & Histogram Fixes (`InspectorView`, `HistogramView`): align `ScaleField` `Min`/`Max` baselines cleanly inside `.formStyle(.grouped)` with `.labelsHidden()` and equal-width framing; add `ScaleFieldDraftState` & `ScaleFieldResetContext` to prevent blur-without-edit `.manual` flips and cross-selection draft leaks; prevent `Histogram (<unit>)` header wrapping via adaptive `ViewThatFits`; wire `ProcessingMode.displayCases` with legacy selection fallback; and tighten `HistogramView` axis clearance (`inset.leading = 40`) & plot-bounds clipping.
  - AppKit Toolbar & Preview UI Parity (`SXMBrowserNativeApp`, `ContentView`, `NativeBrowserSplitView`, `MainImageView`, `SidebarView`, `SidebarControls`): migrate window toolbar to native AppKit `NSToolbar` (`BrowserToolbarController`, identifier `"SXM Browser.MainToolbar.v3_1"`) with `.toggleSidebar` anchored beside the traffic lights at the leading window edge (both expanded and collapsed) + `.sidebarTrackingSeparator`; place sidebar-titlebar `Open…` before `.sidebarTrackingSeparator` (hidden when collapsed); keep single center folder summary, labeled `Grid | Single` + `<`/`>`, bordered palette capsule (`PaletteToolbarPillButton`), dynamic Single `Fit · %` zoom menu, default-visible `Export`, and compact `Search + Sort` + full-width `All (N) | Tags` sidebar header.
  - v3.0.0 Deep Audit Fixes (5 P1 + 5 P2): isolate multi-window `MatrixLoadCache.invalidate(datasetRevision:)`; include `modifiedTime` in `ProcessedRenderKey` + awaited `RenderCoordinator.invalidate(forStandardizedPaths:)`; unify Grid/Single/Legend marker numbering via `SpectroscopyMarkerIndexing.indexMap`; respect `scaleLocked` in `exportPNG`/QuickLook and clear stale `.grid` scale/`renderedFrame` state; move `reconcileFolderChanges` deferral guard ahead of watcher/size state commits and include `isReconciling` in `isMetadataBusy`; fix sub-atto `SXMCardSummary.formattedSI`, `.backwards` `.sxm` filename stripping, `DeletionHistoryBatch` Undo/Redo cleanup on 0-snapshot failure, theme-aware `GridThumbnailMarkerOverlay`, and stale `MetadataImportPreviewSheet` re-prepare flow.

## 3.0.0 - 2026-11-30

- Build 99 (2026-11-30): Deliver SXM Browser v3.0.0 across data reliability, high-speed rendering & IO, multi-window architecture & system integration, and pure-Swift native UI:
  - Reliability (`C-01~C-03`, `C-10~C-12`, `H-01~H-03`, `S-10`, `U-13`, `U-16`): record `.completedWithIssues` on bad legacy tag migrations to prevent deleted-tag resurrection; add resilient `metadata-v1.json` record salvage (`loadResilient()`) and corrupt backup/reset (`metadata-v1.corrupt-<ts>.json` + `.revealCorruptBackup`); retain `Double.nan` in non-target `.dat` auxiliary columns; add `(mtime, fileSize)` metadata caching, `NSFileCoordinator` cross-process safety, and single-encode writes; upgrade `SXMParser.readHeader` `[0x1a, 0x04]` scanning to `O(n)` incremental search with UTF-8/ISO-Latin1 fallback; eliminate `AppKit` from `SXMBrowserCore` and `SXMBrowserAppCore` via `CGImage` + `ImageIO`; defer `lastFolder`/`lastOpenedDatasetID` persistence until `scanFolder` succeeds; unify formatting on `AppTheme.formattedSI` with external `ScaleField` unit labels; bundle 257-stop `gwyddion` and `coolwarm` palettes (6 total) while keeping `Basic gray` default for AFM/`Δf`; and fix `SpectroscopyGroup.columnSeries` index lookup (`H-01`), `SpectroscopyPlotView` `NaN` segment breaks (`H-02`), and `.dat` open parent `.sxm` targeting (`H-03`).
  - Performance (`C-04~C-09`, `S-02~S-03`): introduce single-pass `fastMinMax` and Welford + chunked Quickselect `p1`/`p99`; prepack 4,096-entry RGBA8888 LUTs (`PaletteLookup`) with `Accelerate` (`vDSP`) vectorized colorization; forward caller task priority in `MatrixLoadCache` with per-waiter cancellation; isolate thumbnail loads (`.ephemeral`) from the 512 MiB primary LRU (`.primary`); read `.sxm` via `pread` with directional decode and zero-copy `CGDataProvider` `CGImage` creation; switch directory `.dat` scanning to `TaskGroup` header-only reads with on-demand `SpectroscopyCurvePipeline`; move `associateSpectra` off the main actor with decorate-sort-undecorate and `O(1)` lookup; and invalidate `ThumbnailPipeline` per standardized path.
  - Architecture & System (`S-01`, `S-04~S-09`, `S-11~S-12`, `U-09`, `X-01~X-04`, `D10`): extract `SelectionController` and domain controllers to keep `AppModel.swift` at 572 LOC (`< 600`); eliminate image-switch flash via thumbnail/prior-frame placeholders, `>80 ms` delayed spinner, 40 ms repeat debounce, and `±1` prefetch; isolate independent per-window `AppModel` instances via `SharedAppServices`, `@FocusedValue`, and weak `hostWindow` tracking; register `.sxm`/`.dat` UTIs and `CFBundleDocumentTypes` with `application(_:open:)` cold-start buffering; migrate deletion to window-scoped Sheet confirmation + `resultingItemURL` + `UndoManager`/Toast Trash & metadata restore; add severity-sorted banner queue and busy/validation Toasts; separate `viewer.isRendering`, off-MainActor PNG export, and bounded drag payloads; expand keyboard navigation (`Home`/`End`/`PageUp`/`PageDown`/`Space`/NumpadEnter, `NSTableView`/`NSOutlineView` focus whitelist); add `Copy Image (⌘C)`, `Quick Look (Space)`, `Open Recent`, `Show in Finder (⇧⌘R)`, `Refresh (⌘R)`, `⌘1`/`⌘2`, `⌘[`/`⌘]`, `⌘=`, `⌃⌘S`, and `⌥⌘I`; add `DatasetFolderWatcher` FSEvents monitoring with 250 ms×2 stability and `validateCompleteness` half-write guard; support cross-file scale (`⌘L`, unit-mismatch auto-unlock) and channel locks, `⌥1–9` quick tag toggling, `@SceneStorage("browser.mode")` & per-dataset path/channel persistence; and add `ManualAssociationRemovalPlan` + `"Reset to Automatic Association"` sidebar action (`D10`).
  - Native UI (`U-01~U-08`, `U-10~U-12`, `U-14~U-15`, `U-17`): build pure-Swift dynamic `NSColor` semantic tokens across Light/Dark/High Contrast with unified neutral `bgStage` (`#E9E9EA` / `#161617`) and checkerboard backdrop; eliminate pointer-click scroll jumping (`scrollRevealRequestID` minimal reveal only); refactor `ThumbnailCard` as value-typed `Equatable` with uniform channel preview, `SXMCardSummary` 2-line metadata, and 2 pt selection framing; adopt full-height `NSSplitViewController` sidebar (`allowsFullHeightLayout = true`, `#available(macOS 26, *)`-guarded) with native `List(selection:)`, `28×28` row thumbnails, unified sort menu, and live watch footer; redesign `InspectorView` into 3 `.grouped` tabs (`Display | Info | Spectra`) preserving `Δf Min`/`Δf Max`; rebuild `HistogramView` as a horizontal LUT-colored canvas with `Log Y`, `GraphicsContext` text sizing, and VoiceOver adjustable handles; unify the toolbar palette/scope menu (`Current Image` / `All Similar Channels`); add cursor-anchored wheel zoom, double-click Fit/100%, zoom capsule, optional screen colorbar, and default-OFF hover `(x, y, z)` readout (`RenderCoordinator.processedSample`); and add numbered (`1…N`) dual-encoded light/dark high-contrast spectroscopy markers/legend plus plot hover crosshair.

## 2.6.1 - 2026-11-26

- Build 98 (2026-11-26): Add Inspector raw `Δf Min` / `Δf Max` bounds for AFM frequency shift channels, fix DAT duplicate column name collisions, and align Windows `v2.6.1`:
  - Add `isFrequencyShiftChannel(_:)` (`SXMModels.swift` / `SXMParser.swift`), `FrequencyShiftBounds` & `FrequencyShiftBoundsKey` (`InspectorMetadata.swift`), per-direction caching in `AppModel` / `ImageViewerController`, and `Δf Min` / `Δf Max` summary cards (`InspectorView.swift` / `AppTheme.formattedFrequencyShift`) with regression tests across Core, AppCore, and NativeUI.
  - Merge PR #1 (`@zzdkzz`): reserve literal and numbered DAT header labels before generating unique suffixes so headers like `Current / Current / Current (2)` no longer crash macOS or overwrite columns on Windows.
  - Port the Frequency Shift Inspector upgrade and `examples/example-graph` lookup parity to `sxm-browser-windows` (`v2.6.1`).

## 2.6.0 - 2026-11-14

- Build 97 (2026-11-14): Finalize v2.6.0 release docs, promote main branch, and sync installed app.
- Build 96 (2026-11-14): Deliver the v2.6.0 native UI overhaul: adaptive Dark/Light plots, NaN missing-data backdrop, structured Inspector acquisition cards with searchable Raw Header, and 2D mixed-grid navigation:
  - Add cohesive Dark/Light semantic tokens (`AppTheme` plot/card/checkerboard surfaces, `MissingDataBackdrop`, and SI/scan-footprint/duration formatters) plus `RenderOptions.transparentMissingValues` so incomplete/aborted scans with `NaN` values reveal a subtle neutral checkerboard in thumbnails and the single canvas while keeping `exportPNG()` opaque sRGB.
  - Upgrade `SpectroscopyPlotView`, `HistogramView`, `PaletteStrip`, and `ScreenScaleBar` with adaptive Dark/Light surfaces, `ScientificPlotTicks` (`1-2-5` nice steps and compact scientific labels), dark-mode contrast substitution for spectrum palette index `6`, contrast-ring `MeasurementMarker`, `LinearGradient` `PaletteStrip`, and crisp calibrated `ScreenScaleBar` end-ticks; fix `SpectroscopyLegend.==` to compare visible/all spectrum IDs and `focusedSpectrumID`.
  - Overhaul `InspectorView` with `InspectorMetadataPresentation` physical acquisition summary cards (sample bias, Z-controller feedback badge & setpoint, scan size, temperature, scan speed, acquisition time, comment), collapsible searchable `Raw Header` inspector (`filteredHeaderEntries(matching:)`), compact disabled-grid Color Scale & Histogram callout, and compact secondary `Export PNG…`; show physical scan range and `.dat` counts in sidebar & grid cards and align grid gutters with `metrics.spacing`.
  - Add `AdaptiveGridNavigation.targetFileID` and wire `AppModel.moveSelectionForArrow` in grid mode to navigate accurately by 2D visual grid slots across mixed SXM and spectroscopy cards.

## 2.5.1 - 2026-11-14

- Build 95 (2026-11-14): Quit on last window close and make Histogram scale dragging stepless:
  - Add `@MainActor` `AppTerminationDelegate` (`NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:)`) in `SXMBrowserNativeUI` and attach it via `@NSApplicationDelegateAdaptor` in `SXMBrowserNativeApp` so closing the window terminates the app directly instead of lingering in the Dock.
  - Eliminate Histogram drag lag and UI blinking: replace `updateScale(min:max:)`'s 70 ms cancellation-sleep debounce with zero-sleep single-flight scale coalescing (`ImageViewerController.inFlightCoalescedRequestID` / `hasPendingScaleRender`), retain `renderedFrame` and `selectedStats` in place during same-matrix (`processedKey`) re-renders so the drag gesture and image never flash `"Rendering..."`, and add `PaletteLookup` O(1) uniform-grid interpolation in `PaletteStore`/`SXMRenderer.colorize` plus a `Gradient`-filled `HistogramView.drawPaletteRail`.

## 2.5.0 - 2026-11-14

- Build 94 (2026-11-14): Complete the v2.5 architecture streamlining, fine-grained `@Observable` state split, and UI/file-operation responsiveness upgrade:
  - Remove dead probe and responsive-layout code (`ProbePixelValues`, `ProbeReading`, `ResponsivePaneLayout`, and residual `probeReading`/`manuallyAssignedSXMIDBySpectrumID`/`manualTargetPathByDATPath` state) and drop `RenderCoordinator.ProcessedPayload.source`, cutting active full-image matrix retention by 50% while extracting `ScanCoordinateTransform` for `.dat` overlay coordinates (`D9`).
  - Extract `SXMBrowserNativeUI` as a testable library target with `@MainActor` `SXMBrowserNativeUITests`, leaving `SXMBrowserNative` as a thin `@main` executable; migrate `AppModel` from `ObservableObject` to macOS 14 `@Observable` domain controllers (`DatasetSessionController`, `ImageViewerController`, `SpectroscopyController`, `ThumbnailPipeline`), cache versioned derived file lists (`sortedFiles`, `visibleFiles`, `visibleDisplayItems`, `files(forTagID:)`), and split `Views.swift` into domain subfolders with `SidebarStatusFooter` (`D6`, `D12`).
  - Add LIFO viewport-priority scheduling (`AsyncLimiter(limit: 4, order: .lifo)`) to `ThumbnailPipeline`, replace dual `TapGesture` in `ThumbnailCard` with AppKit `InstantClickOverlay` (`GridCardClickAction`) for zero-delay single/double click dispatch, and run `FileManager.default.trashItem` off the main actor under `isDeletingFiles` busy locking and session guards (`D7`, `D10`).

## 2.4.2 - 2026-11-13

- Build 93 (2026-11-13): Add Ember as an STM preview palette option and remove the Flame and Deep Blue palettes.

## 2.4.1 - 2026-11-13

- Build 92 (2026-11-13): Calibrate scan-up orientation, channel defaults, sRGB rendering, scale input, and concurrency safety for 2.4.1 (flip `:SCAN_DIR: up` rows & unify `ScanCoordinateTransform` Y frame; restrict default `Plane linear fit` to topography channels; explicit `sRGB` across image/thumbnail/PNG export without `NSImage.lockFocus()`; buffered `ScaleField` engineering/SI editing; `Cmd+A` text-field forwarding & in-app context `Open`; empty-search short-circuit, `modifiedTime`-keyed thumbnail invalidation & cancellation-safe `AsyncLimiter`; lock-protected `POSIXDateParser` & 64 MiB `.dat` preflight; batch delete metadata cleanup; linear minification, contrast-shadowed `ScreenScaleBar`, balanced cursor push/pop, and `clean_builds.command`).
- Build 91 (2026-11-04): Remove the zoom in and zoom out buttons from the toolbar and keep zoom presets in the zoom menu.
- Build 90 (2026-11-04): Draw the toolbar STM palette chip in sRGB so it keeps the palette colors.
- Build 89 (2026-11-04): Add a global STM preview palette picker to the toolbar and keep the inspector toggle at the trailing edge.
- Build 88 (2026-11-04): Adopt the Ink Violet ramp for the Blue Violet palette, add Dusk Violet, and make Dusk Violet the default STM preview palette; keep AFM on Basic gray.
- Simplify image measurement markers to solid dots matching their spectrum colors, with a slightly larger dot for the focused spectrum.
- Rename Subtract average + slope to Subtract linear fit and retain small fit residuals when subtracting a large baseline.

## 2.4.0 - 2026-11-04

- Build 87 (2026-11-04): Draw a decimated, single-stroke spectrum plot while the spectroscopy drawer is dragged, cutting per-frame curve stroke work by roughly 70% without changing the settled rendering.
- Build 86 (2026-11-04): Keep spectroscopy-drawer, divider, and window resizing smooth by deferring viewport geometry updates during continuous layout interactions, and redraw spectrum curves from stored column arrays instead of allocating point arrays on every frame.
- Build 85 (2026-11-04): Smooth pane show/hide and image zoom: defer viewport-derived SwiftUI updates while panes animate, build grid items once per data change instead of per layout pass, and composite the single-image canvas and thumbnails with layer-backed views.

## 2.3.0 - 2026-10-26

- Build 84 (2026-10-26): Move the Single viewer scale bar to the lower-right image corner and remove the mouse-following probe reticle and continuous hover sampling.
- Build 83 (2026-10-26): Remove the Single viewer's upper-right data probe card and restyle its lower-left scale bar as centered white text above a solid white line, without a panel or end caps; retain zoom-aware physical scale lengths.
- Build 82 (2026-10-26): Adopt the approved Blue Violet preview with 5% stronger shadow lightness differences and a further 5% reduction in perceptual chroma relative to Build 81; preserve Plane linear fit as the STM default.
- Build 81 (2026-10-26): Use Plane linear fit by default for STM; stabilize the full-image least-squares fit and preserve small residuals with Double subtraction. Refine Blue Violet with slightly brighter low/mid tones and 3% lower perceptual chroma, preserving monotonic luminance and other palettes.
- Build 80 (2026-10-25): Combine window title and controls into a single compact native toolbar
- Build 79 (2026-10-25): Adopt native customizable toolbars and split panes, organize standard menus, and adapt the window and spectroscopy drawer to smaller sizes
- Build 78 (2026-10-25): Restore the compact system title bar and move pane toggles into the content toolbar
- Build 77 (2026-10-25): Set Blue Violet as the STM default, add optional Deep Blue, and preserve AFM Basic gray
- Build 76 (2026-08-26): Use raw full-range preview defaults and add Nanonis-compatible display processing

## 2.2.0 - 2026-07-25

- Build 75 (2026-07-25): Finalize the v2.2.0 palette replacement release
- Build 74 (2026-07-25): Remove legacy palettes and make Flame the STM default
- Build 73 (2026-07-25): Prepare SXM Browser 2.2.0 release after full automated and manual acceptance
- Build 72 (2026-07-25): Improve keyboard navigation, focus handoff, VoiceOver semantics, and high-contrast selection states
- Build 71 (2026-07-25): add structured Inspector file and scan metadata
- Build 70 (2026-07-25): add adaptive 1-2-5 screen scale bar with pure PNG isolation
- Build 69 (2026-07-25): add request-safe data probe with physical coordinates
- Build 68 (2026-07-25): Add Fit, 100 percent zoom, bounded pan, and responsive viewer controls
- Build 67 (2026-07-25): Add accessible color and line-style spectrum encoding
- Build 66 (2026-07-25): Link spectrum legend, markers, and sidebar focus
- Build 65 (2026-07-25): add persistent collapsible Single spectroscopy drawer
- Build 64 (2026-07-25): add independent Single spectroscopy drawer state
- Build 63 (2026-07-25): retain hidden spectra in canonical groups
- Build 62 (2026-07-25): structure primary and multi-selection actions
- Build 61 (2026-07-25): add window banners and success toasts
- Build 60 (2026-07-25): 建立文件夹与单图 idle、loading、ready、failed 状态和恢复操作
- Build 59 (2026-07-25): 以 120、160 和 220pt 密度自适应网格并同步键盘列步长
- Build 58 (2026-07-25): 为 SXM 与关联 DAT 搜索增加 100ms 防抖、结果计数和 Escape 清空
- Build 57 (2026-07-25): 按 760、900 和 1200 像素切换侧栏与检查器布局
## 2.1.0 - 2026-07-25

- Build 56 (2026-07-25): 准备数据管线、缓存与持久化版本 2.1.0
- Build 55 (2026-07-25): 从精确标签 Bundle 恢复验收并事务发布里程碑源码包
- Build 54 (2026-07-25): 自动复现 Au1110419 到 Au1110420 的迟到渲染回归
- Build 53 (2026-07-25): 按实验类型和标准化列结构隔离谱图与轴偏好
- Build 52 (2026-07-25): 收紧缺失清单、分离头与恢复副本校验边界
- Build 51 (2026-07-25): 使版本与备份检查点支持原子恢复和标准 TSV 清单
- Build 50 (2026-07-25): 新增阶段二严格一键验收入口
- Build 49 (2026-07-25): 建立可复现的 500×512 Apple Silicon 性能门禁
- Build 48 (2026-07-25): enforce the canonical six SXM and eighteen DAT smoke contract
- Build 47 (2026-07-25): route app rendering through the shared coordinator
- Build 46 (2026-07-25): add injectable single-flight render coordinator
- Build 45 (2026-07-25): surface persistent metadata warnings with retry and details
- Build 44 (2026-07-25): add metadata export import preview and atomic apply workflow
- Build 43 (2026-07-25): plan safe metadata imports with stale-state protection
- Build 42 (2026-07-25): define portable strict metadata transfer format
- Build 41 (2026-07-25): persist stable per-group spectrum axes
- Build 40 (2026-07-25): persist per-spectrum visibility without data loss
- Build 39 (2026-07-25): persist manual spectrum associations safely
- Build 38 (2026-07-25): add deterministic tag sorting and typed drag reorder
- Build 37 (2026-07-25): add durable tag rename and delete workflows
- Build 36 (2026-07-25): migrate and persist tags with stable identities
- Build 35 (2026-07-25): connect stable bookmark-backed folder sessions
- Build 34 (2026-07-25): add stable dataset path and session coordination core
- Build 33 (2026-07-25): add safe idempotent legacy tag migration core
- Build 32 (2026-07-25): preserve bookmark and dataset identity across folder moves
- Build 31 (2026-07-25): add atomic application support metadata store
- Build 30 (2026-07-25): add validated versioned dataset metadata models
- Build 29 (2026-07-25): coalesce byte-accounted matrix loads
- Build 28 (2026-07-25): add byte-accounted matrix cache primitives
- Build 27 (2026-07-25): propagate cancellation through parsing and rendering
- Build 26 (2026-07-25): rebin histograms without rerendering images
- Build 25 (2026-07-25): reuse matrix statistics across histogram bins
- Build 24 (2026-07-25): bundle immutable machine-independent palettes
- Build 23 (2026-07-25): keep independent spectroscopy axes per group
- Build 22 (2026-07-25): partition spectra by compatible column schema
- Build 21 (2026-07-25): require complete finite DAT rows
- Build 20 (2026-07-25): surface SXM and DAT scan diagnostics

## 2.0.1 - 2026-07-25

- Build 19 (2026-07-25): prepare reliability and file-safety release 2.0.1
- Build 18 (2026-07-25): verify tagged milestone source archives
- Build 17 (2026-07-25): preserve constant-matrix statistics and midpoint colors
- Build 16 (2026-07-25): add strict Recorded Time sorting with missing values last
- Build 15 (2026-07-25): validate SXM dimensions, byte layout, and MSB storage
- Build 14 (2026-07-25): show exact Trash targets and reconcile partial deletion results
- Build 13 (2026-07-25): gate rendered frames by dataset, file, request, and configuration
- Build 12 (2026-07-25): preserve browser mode during bounded navigation
- Build 11 (2026-07-25): unify sidebar and grid selection within visible files
- Build 10 (2026-07-25): add unified, testable selection state
- Build 9 (2026-07-25): Added Swift Testing infrastructure and a portable all-tests runner.
- Build 8 (2026-07-25): Added automated build-number checkpoints and verified Git Bundle backups.
- Build 7 (2026-07-25): Made project paths, sample discovery, build caches, smoke checks, and benchmarks portable across local workspaces.
