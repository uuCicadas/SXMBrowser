import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import UniformTypeIdentifiers

struct MainImageView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if let banner = model.noticePresentation.banner {
                UserNoticeBanner(
                    notice: banner,
                    onAction: model.performNoticeAction,
                    onDismiss: { model.dismissNoticeBanner(id: banner.id) }
                )
                .transition(BrowserMotion.reveal(from: .top, reduceMotion: reduceMotion))
            }

            if model.shouldPresentMetadataWarning {
                MetadataWarningStrip(model: model)
                    .transition(BrowserMotion.reveal(from: .top, reduceMotion: reduceMotion))
            }

            if model.selectionActionPresentation.placement
                == .actionBar {
                SelectionActionBar(model: model)
                    .transition(BrowserMotion.reveal(from: .top, reduceMotion: reduceMotion))
                Divider()
            }

            ZStack {
                browserContent
            }
            .browserMotion(.navigation, value: model.mode)
        }
        .browserMotion(.disclosure, value: model.noticePresentation.banner)
        .browserMotion(.disclosure, value: model.shouldPresentMetadataWarning)
        .browserMotion(.disclosure, value: model.selectionActionPresentation.placement)
        .background(AppTheme.bgStage)
        .overlay {
            KeyboardCommandOverlay(
                onCommand: { command in
                    switch command {
                    case .move(
                        let direction,
                        let extendingSelection,
                        let isRepeat
                    ):
                        model.moveSelectionForArrow(
                            direction,
                            extendingSelection: extendingSelection,
                            isRepeat: isRepeat
                        )
                        return true
                    case .openSelection:
                        guard model.mode == .grid,
                              model.selectedFile != nil else {
                            return false
                        }
                        model.setMode(.single)
                        return true
                    case .showGrid:
                        guard model.mode == .single else {
                            return false
                        }
                        model.setMode(.grid)
                        return true
                    case .jumpToStart:
                        guard !model.visibleFiles.isEmpty else {
                            return false
                        }
                        model.jumpToBoundary(start: true)
                        return true
                    case .jumpToEnd:
                        guard !model.visibleFiles.isEmpty else {
                            return false
                        }
                        model.jumpToBoundary(start: false)
                        return true
                    case .pageUp:
                        guard !model.visibleFiles.isEmpty else {
                            return false
                        }
                        model.stepPage(forward: false)
                        return true
                    case .pageDown:
                        guard !model.visibleFiles.isEmpty else {
                            return false
                        }
                        model.stepPage(forward: true)
                        return true
                    case .quickLook:
                        return model.toggleQuickLookPreview()
                    }
                },
                onZoomIn: {
                    guard model.canZoomViewerIn else { return false }
                    model.zoomViewerIn()
                    return true
                }
            )
        }
    }

    @ViewBuilder
    private var browserContent: some View {
        switch model.browserContentState {
        case .openFolder:
            BrowserStateView(
                icon: "folder.badge.plus",
                title: "Open an SXM Folder",
                message:
                    "Choose a folder containing SXM files to begin."
            ) {
                Button("Open Folder") {
                    model.chooseFolder()
                }
                .buttonStyle(.borderedProminent)
            }

        case .loadingFolder:
            BrowserStateView(
                icon: "folder",
                title: "Scanning Folder",
                message:
                    "Reading SXM files, spectra, and saved metadata.",
                showsProgress: true
            )

        case .folderFailed(let message):
            BrowserStateView(
                icon: "exclamationmark.triangle",
                title: "Folder Could Not Be Read",
                message: message
            ) {
                Button("Retry") {
                    model.retryCurrentFolder()
                }
                .buttonStyle(.borderedProminent)
                Button("Open Another Folder") {
                    model.chooseFolder()
                }
                .buttonStyle(.bordered)
            }

        case .emptyFolder:
            BrowserStateView(
                icon: "tray",
                title: "No SXM Files",
                message:
                    "This folder contains no readable SXM files."
            ) {
                Button("Open Another Folder") {
                    model.chooseFolder()
                }
                .buttonStyle(.borderedProminent)
                Button("Retry") {
                    model.retryCurrentFolder()
                }
                .buttonStyle(.bordered)
            }

        case .noSearchResults:
            BrowserStateView(
                icon: "magnifyingglass",
                title: "No Matching Files",
                message:
                    "No SXM or associated DAT filename matches this search."
            ) {
                Button("Clear Search") {
                    model.clearFilenameSearch()
                }
                .buttonStyle(.borderedProminent)
            }

        case .noVisibleFiles:
            BrowserStateView(
                icon: "line.3.horizontal.decrease.circle",
                title: "No Files in This View",
                message:
                    "Choose another tag or return to All files."
            )

        case .gridReady:
            GridBrowserView(model: model)
                .transition(.asymmetric(insertion: .opacity, removal: .identity))

        case .noSelection:
            BrowserStateView(
                icon: "cursorarrow.click",
                title: "No File Selected",
                message:
                    "Select an SXM file, or return to Grid to browse."
            ) {
                Button("Show Grid") {
                    model.setMode(.grid)
                }
                .buttonStyle(.borderedProminent)
            }

        case .renderLoading,
             .renderReady,
             .renderFailed(_, _):
            SingleImageView(model: model)
                .transition(.asymmetric(insertion: .opacity, removal: .identity))
        }
    }
}

internal enum ToolbarPresentation {
    static func folderTitle(folder: URL?) -> String {
        guard let folder else { return "SXM Browser" }
        let name = folder.lastPathComponent
        return name.isEmpty ? folder.path : name
    }

    static func folderSubtitle(
        folder: URL?,
        loadState: DatasetLoadState,
        watchState: DatasetWatchState,
        sxmCount: Int,
        datCount: Int
    ) -> String {
        switch loadState {
        case .idle:
            guard folder != nil || sxmCount > 0 else {
                return "No folder open"
            }
        case .loading:
            return "Scanning folder…"
        case .failed:
            return "Folder unavailable"
        case .ready:
            break
        }

        let watchLabel: String
        switch watchState {
        case .watching:
            watchLabel = "Watching"
        case .degraded:
            watchLabel = "Watch paused"
        case .idle:
            watchLabel = "Ready"
        }
        return "\(sxmCount) SXM · \(datCount) DAT · \(watchLabel)"
    }
}

internal enum ToolbarPalettePresentation {
    @MainActor
    static func activePalette(for model: AppModel) -> PaletteName {
        if model.selectedFile != nil, !model.selectedChannel.isEmpty {
            return model.selectedPalette
        }
        return model.stmPreviewPalette
    }

    static func scopeTitle(for scope: PaletteApplicationScope) -> String {
        switch scope {
        case .currentImage:
            "Current Image Only"
        case .allSimilarChannels:
            "All Similar Channels"
        }
    }

    static func scopeOptionLabel(
        _ scope: PaletteApplicationScope,
        activeScope: PaletteApplicationScope
    ) -> String {
        let marker = activeScope == scope ? "◉" : "○"
        return "\(marker) \(scopeTitle(for: scope))"
    }
}

internal enum BrowserToolbar {
    static let identifier = NSToolbar.Identifier("SXM Browser.MainToolbar.v3_1")

    enum ItemID {
        static let sidebarOpen = NSToolbarItem.Identifier("sidebar-open")
        static let folderSummary = NSToolbarItem.Identifier("folder-summary")
        static let viewMode = NSToolbarItem.Identifier("view-mode")
        static let previousFile = NSToolbarItem.Identifier("previous-file")
        static let nextFile = NSToolbarItem.Identifier("next-file")
        static let imageZoom = NSToolbarItem.Identifier("image-zoom")
        static let filePosition = NSToolbarItem.Identifier("file-position")
        static let palette = NSToolbarItem.Identifier("palette")
        static let exportPNG = NSToolbarItem.Identifier("export-png")
        static let browserActions = NSToolbarItem.Identifier("browser-actions")
        static let inspector = NSToolbarItem.Identifier("inspector")
    }

    static func showsZoomControls(for mode: BrowserMode) -> Bool {
        mode == .single
    }
}

/// Manages the window's native AppKit `NSToolbar` so the system sidebar toggle
/// sits beside the window traffic lights before `.sidebarTrackingSeparator`,
/// while keeping full toolbar customization, dynamic Single-mode zoom controls,
/// and synchronous test introspection.
@MainActor
internal final class BrowserToolbarController: NSObject, NSToolbarDelegate, NSToolbarItemValidation {
    private weak var model: AppModel?
    private weak var window: NSWindow?
    private var toolbar: NSToolbar?
    private var isDetached = false
    private var observationGeneration: UInt64 = 0
    private var isSyncScheduled = false

    private weak var toggleSidebarItem: NSToolbarItem?
    private weak var sidebarOpenButton: NSButton?
    private weak var folderSummaryHost: NSHostingView<ToolbarFolderSummaryView>?
    private weak var viewModeControl: NSSegmentedControl?
    private weak var previousFileButton: NSButton?
    private weak var nextFileButton: NSButton?
    private weak var imageZoomButton: ToolbarCapsuleMenuButton?
    private weak var filePositionField: NSTextField?
    private weak var paletteButton: PaletteToolbarPillButton?
    private weak var exportButton: NSButton?
    private weak var browserActionsButton: NSButton?
    private weak var inspectorButton: NSButton?

    init(model: AppModel) {
        self.model = model
        super.init()
    }

    func attach(to window: NSWindow) {
        if self.window === window, self.toolbar != nil {
            sync()
            return
        }
        detach(clearWindowToolbar: false)
        isDetached = false
        self.window = window
        window.toolbarStyle = .unifiedCompact
        window.titleVisibility = .hidden

        let toolbar = NSToolbar(identifier: BrowserToolbar.identifier)
        toolbar.delegate = self
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        toolbar.displayMode = .iconOnly
        self.toolbar = toolbar
        window.toolbar = toolbar

        sync()
        armObservationTracking()
    }

    func detach(clearWindowToolbar: Bool = true) {
        isDetached = true
        observationGeneration &+= 1
        if clearWindowToolbar, let window, window.toolbar === toolbar {
            window.toolbar = nil
        }
        toolbar?.delegate = nil
        toolbar = nil
        window = nil
    }

    func sync() {
        guard !isDetached, let model, let toolbar else { return }

        if let window {
            if window.toolbarStyle != .unifiedCompact {
                window.toolbarStyle = .unifiedCompact
            }
            if window.titleVisibility != .hidden {
                window.titleVisibility = .hidden
            }
        }

        syncDynamicItemMembership(model: model, in: toolbar)

        toggleSidebarItem?.toolTip = model.actualSidebarVisible
            ? "Hide file list (⌃⌘S)"
            : "Show file list (⌃⌘S)"

        if let sidebarOpenButton {
            sidebarOpenButton.isEnabled = model.canOpenFolder
        }

        if let folderSummaryHost {
            folderSummaryHost.rootView = ToolbarFolderSummaryView(model: model)
            folderSummaryHost.invalidateIntrinsicContentSize()
        }

        if let viewModeControl {
            let expectedSegment = model.mode == .grid ? 0 : 1
            if viewModeControl.selectedSegment != expectedSegment {
                viewModeControl.selectedSegment = expectedSegment
            }
        }

        previousFileButton?.isEnabled = model.canStepSelection(by: -1)
        nextFileButton?.isEnabled = model.canStepSelection(by: 1)

        if let imageZoomButton {
            imageZoomButton.titleText = model.viewerZoomLabel
            imageZoomButton.isEnabled = model.canAdjustViewerTransform
            imageZoomButton.accessibilityValueText = model.viewerZoomLabel
            imageZoomButton.invalidateIntrinsicContentSize()
        }

        if let filePositionField {
            filePositionField.stringValue = model.selectedPositionText
            filePositionField.sizeToFit()
        }

        if let paletteButton {
            let activePalette = ToolbarPalettePresentation.activePalette(for: model)
            let scopeTitle = ToolbarPalettePresentation.scopeTitle(for: model.paletteScope)
            paletteButton.update(palette: activePalette)
            paletteButton.toolTip = "Color palette: \(activePalette.label) (\(scopeTitle))"
            paletteButton.setAccessibilityValue("\(activePalette.label), \(scopeTitle)")
        }

        exportButton?.isEnabled = model.selectedImage != nil

        if let inspectorButton {
            inspectorButton.toolTip = model.actualInspectorVisible
                ? "Hide inspector (⌥⌘I)"
                : "Show inspector (⌥⌘I)"
            inspectorButton.setAccessibilityValue(model.actualInspectorVisible ? "Visible" : "Hidden")
        }

        toolbar.validateVisibleItems()
    }

    private func syncDynamicItemMembership(model: AppModel, in toolbar: NSToolbar) {
        // Keep `sidebar-open` only while sidebar is visible, positioned immediately before `.sidebarTrackingSeparator`.
        let shouldShowSidebarOpen = model.isSidebarVisible && model.actualSidebarVisible
        let currentSidebarOpenIndex = toolbar.items.firstIndex {
            $0.itemIdentifier == BrowserToolbar.ItemID.sidebarOpen
        }
        if shouldShowSidebarOpen && currentSidebarOpenIndex == nil {
            let insertIndex = toolbar.items.firstIndex {
                $0.itemIdentifier == .sidebarTrackingSeparator
            } ?? min(2, toolbar.items.count)
            toolbar.insertItem(withItemIdentifier: BrowserToolbar.ItemID.sidebarOpen, at: insertIndex)
        } else if !shouldShowSidebarOpen, let idx = currentSidebarOpenIndex {
            toolbar.removeItem(at: idx)
        }

        // Toggle `image-zoom` dynamically so Grid mode excludes it and Single mode exposes it.
        let shouldShowZoom = BrowserToolbar.showsZoomControls(for: model.mode)
        let currentZoomIndex = toolbar.items.firstIndex {
            $0.itemIdentifier == BrowserToolbar.ItemID.imageZoom
        }
        if shouldShowZoom && currentZoomIndex == nil {
            let insertIndex: Int
            if let paletteIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == BrowserToolbar.ItemID.palette }) {
                insertIndex = paletteIndex + 1
            } else if let exportIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == BrowserToolbar.ItemID.exportPNG }) {
                insertIndex = exportIndex
            } else {
                insertIndex = toolbar.items.count
            }
            toolbar.insertItem(withItemIdentifier: BrowserToolbar.ItemID.imageZoom, at: insertIndex)
        } else if !shouldShowZoom, let idx = currentZoomIndex {
            toolbar.removeItem(at: idx)
        }
    }

    private func toolbarItem(for identifier: NSToolbarItem.Identifier) -> NSToolbarItem? {
        toolbar?.items.first { $0.itemIdentifier == identifier }
    }

    private func armObservationTracking() {
        guard !isDetached, let model else { return }
        observationGeneration &+= 1
        let expectedGeneration = observationGeneration
        withObservationTracking {
            _ = model.mode
            _ = model.isSidebarVisible
            _ = model.actualSidebarVisible
            _ = model.actualInspectorVisible
            _ = model.canOpenFolder
            _ = model.selectedImage
            _ = model.selectedID
            _ = model.selectedCount
            _ = model.selectedChannel
            _ = model.selectedPalette
            _ = model.stmPreviewPalette
            _ = model.paletteScope
            _ = model.viewerZoomLabel
            _ = model.canAdjustViewerTransform
            _ = model.canZoomViewerIn
            _ = model.canZoomViewerOut
            _ = model.selectedPositionText
            _ = model.visibleFiles.count
            _ = model.folder
            _ = model.datasetLoadState
            _ = model.watchState
            _ = model.files.count
            _ = model.spectra.count
            _ = model.gridDensity
            _ = model.showsGridSpectroscopyCards
            _ = model.selectionActionPresentation.placement
            _ = model.canDeleteSelection
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self,
                      !self.isDetached,
                      self.observationGeneration == expectedGeneration else { return }
                self.scheduleSyncAndRearm()
            }
        }
    }

    private func scheduleSyncAndRearm() {
        guard !isSyncScheduled else { return }
        isSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isDetached else { return }
            self.isSyncScheduled = false
            self.sync()
            self.armObservationTracking()
        }
    }

    // MARK: - NSToolbarDelegate

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        var ids: [NSToolbarItem.Identifier] = [
            .toggleSidebar,
            .flexibleSpace,
        ]
        if let model, model.isSidebarVisible && model.actualSidebarVisible {
            ids.append(BrowserToolbar.ItemID.sidebarOpen)
        } else if model == nil {
            ids.append(BrowserToolbar.ItemID.sidebarOpen)
        }
        ids.append(contentsOf: [
            .sidebarTrackingSeparator,
            BrowserToolbar.ItemID.folderSummary,
            .flexibleSpace,
            BrowserToolbar.ItemID.viewMode,
            BrowserToolbar.ItemID.previousFile,
            BrowserToolbar.ItemID.nextFile,
            .flexibleSpace,
            BrowserToolbar.ItemID.palette,
        ])
        if BrowserToolbar.showsZoomControls(for: model?.mode ?? .grid) {
            ids.append(BrowserToolbar.ItemID.imageZoom)
        }
        ids.append(contentsOf: [
            BrowserToolbar.ItemID.exportPNG,
            BrowserToolbar.ItemID.browserActions,
            .space,
            BrowserToolbar.ItemID.inspector,
        ])
        return ids
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .toggleSidebar,
            .sidebarTrackingSeparator,
            BrowserToolbar.ItemID.sidebarOpen,
            BrowserToolbar.ItemID.folderSummary,
            BrowserToolbar.ItemID.viewMode,
            BrowserToolbar.ItemID.previousFile,
            BrowserToolbar.ItemID.nextFile,
            BrowserToolbar.ItemID.imageZoom,
            BrowserToolbar.ItemID.filePosition,
            BrowserToolbar.ItemID.palette,
            BrowserToolbar.ItemID.exportPNG,
            BrowserToolbar.ItemID.browserActions,
            BrowserToolbar.ItemID.inspector,
            .space,
            .flexibleSpace,
        ]
    }

    func toolbarImmovableItemIdentifiers(_ toolbar: NSToolbar) -> Set<NSToolbarItem.Identifier> {
        [
            .toggleSidebar,
            .sidebarTrackingSeparator,
            BrowserToolbar.ItemID.sidebarOpen,
            BrowserToolbar.ItemID.folderSummary,
            BrowserToolbar.ItemID.inspector,
        ]
    }

    func toolbarWillAddItem(_ notification: Notification) {
        guard let item = notification.userInfo?["item"] as? NSToolbarItem else { return }
        if item.itemIdentifier == .toggleSidebar {
            item.target = self
            item.action = #selector(handleToggleSidebar(_:))
            item.label = "File List"
            item.paletteLabel = "Toggle File List"
            item.toolTip = (model?.actualSidebarVisible ?? true)
                ? "Hide file list (⌃⌘S)"
                : "Show file list (⌃⌘S)"
            toggleSidebarItem = item
        }
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard let model else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)

        switch itemIdentifier {
        case BrowserToolbar.ItemID.sidebarOpen:
            let button = makeToolbarButton(
                title: "Open…",
                symbolName: "folder",
                accessibilityLabel: "Open folder",
                action: #selector(handleOpenFolder(_:))
            )
            button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            button.isEnabled = model.canOpenFolder
            item.view = button
            item.label = "Open…"
            item.paletteLabel = "Open Folder"
            item.toolTip = "Open folder (⌘O)"
            sidebarOpenButton = button

        case BrowserToolbar.ItemID.folderSummary:
            let host = NSHostingView(rootView: ToolbarFolderSummaryView(model: model))
            host.sizingOptions = [.intrinsicContentSize]
            host.setContentHuggingPriority(.required, for: .horizontal)
            host.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
            item.view = host
            item.label = "Folder Summary"
            item.paletteLabel = "Folder Summary"
            folderSummaryHost = host

        case BrowserToolbar.ItemID.viewMode:
            let control = NSSegmentedControl(
                labels: [BrowserMode.grid.label, BrowserMode.single.label],
                trackingMode: .selectOne,
                target: self,
                action: #selector(handleViewModeChanged(_:))
            )
            control.segmentStyle = .automatic
            control.segmentDistribution = .fit
            control.selectedSegment = model.mode == .grid ? 0 : 1
            control.setToolTip("Grid view (⌘1)", forSegment: 0)
            control.setToolTip("Single image view (⌘2)", forSegment: 1)
            control.setAccessibilityLabel("View mode")
            control.sizeToFit()
            item.view = control
            item.label = "View Mode"
            item.paletteLabel = "View Mode"
            item.toolTip = "Switch between Grid (⌘1) and Single (⌘2) views"
            viewModeControl = control

        case BrowserToolbar.ItemID.previousFile:
            let button = makeToolbarButton(
                title: nil,
                symbolName: "chevron.left",
                accessibilityLabel: "Previous File",
                action: #selector(handlePreviousFile(_:))
            )
            button.isEnabled = model.canStepSelection(by: -1)
            item.view = button
            item.label = "Previous File"
            item.paletteLabel = "Previous File"
            item.toolTip = "Previous visible file (⌘[)"
            previousFileButton = button

        case BrowserToolbar.ItemID.nextFile:
            let button = makeToolbarButton(
                title: nil,
                symbolName: "chevron.right",
                accessibilityLabel: "Next File",
                action: #selector(handleNextFile(_:))
            )
            button.isEnabled = model.canStepSelection(by: 1)
            item.view = button
            item.label = "Next File"
            item.paletteLabel = "Next File"
            item.toolTip = "Next visible file (⌘])"
            nextFileButton = button

        case BrowserToolbar.ItemID.imageZoom:
            let button = ToolbarCapsuleMenuButton(
                title: model.viewerZoomLabel,
                accessibilityLabel: "Image zoom",
                monospacedDigits: true,
                menuProvider: { [weak self] in self?.buildZoomMenu() }
            )
            button.isEnabled = model.canAdjustViewerTransform
            button.accessibilityValueText = model.viewerZoomLabel
            item.view = button
            item.label = "Image Zoom"
            item.paletteLabel = "Image Zoom"
            item.toolTip = "Choose image zoom"
            imageZoomButton = button

        case BrowserToolbar.ItemID.filePosition:
            let field = NSTextField(labelWithString: model.selectedPositionText)
            field.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            field.textColor = AppTheme.NS.textSecondary
            field.sizeToFit()
            item.view = field
            item.label = "File Position"
            item.paletteLabel = "File Position"
            item.toolTip = "File position"
            filePositionField = field

        case BrowserToolbar.ItemID.palette:
            let activePalette = ToolbarPalettePresentation.activePalette(for: model)
            let scopeTitle = ToolbarPalettePresentation.scopeTitle(for: model.paletteScope)
            let button = PaletteToolbarPillButton(
                palette: activePalette,
                menuProvider: { [weak self] in self?.buildPaletteMenu() }
            )
            button.setAccessibilityLabel("Color palette")
            button.setAccessibilityValue("\(activePalette.label), \(scopeTitle)")
            item.view = button
            item.label = "Color Palette"
            item.paletteLabel = "Color Palette"
            item.toolTip = "Color palette: \(activePalette.label) (\(scopeTitle))"
            paletteButton = button

        case BrowserToolbar.ItemID.exportPNG:
            let button = makeToolbarButton(
                title: "Export",
                symbolName: "square.and.arrow.up",
                accessibilityLabel: "Export PNG",
                action: #selector(handleExportPNG(_:))
            )
            button.font = NSFont.systemFont(ofSize: 12, weight: .medium)
            button.isEnabled = model.selectedImage != nil
            item.view = button
            item.label = "Export"
            item.paletteLabel = "Export PNG"
            item.toolTip = "Export PNG… (⇧⌘E)"
            exportButton = button

        case BrowserToolbar.ItemID.browserActions:
            let button = ToolbarMenuButton(
                symbolName: "ellipsis.circle",
                accessibilityLabel: "More browser actions",
                menuProvider: { [weak self] in self?.buildBrowserActionsMenu() }
            )
            item.view = button
            item.label = "More Actions"
            item.paletteLabel = "More Actions"
            item.toolTip = "More browser actions"
            browserActionsButton = button

        case BrowserToolbar.ItemID.inspector:
            let button = makeToolbarButton(
                title: nil,
                symbolName: "sidebar.right",
                accessibilityLabel: "Inspector",
                action: #selector(handleToggleInspector(_:))
            )
            button.setAccessibilityValue(model.actualInspectorVisible ? "Visible" : "Hidden")
            item.view = button
            item.label = "Inspector"
            item.paletteLabel = "Inspector"
            item.toolTip = model.actualInspectorVisible
                ? "Hide inspector (⌥⌘I)"
                : "Show inspector (⌥⌘I)"
            inspectorButton = button

        default:
            return nil
        }

        return item
    }

    // MARK: - NSToolbarItemValidation

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        guard let model else { return false }
        switch item.itemIdentifier {
        case .toggleSidebar, BrowserToolbar.ItemID.inspector, BrowserToolbar.ItemID.viewMode, BrowserToolbar.ItemID.palette, BrowserToolbar.ItemID.browserActions:
            return true
        case BrowserToolbar.ItemID.sidebarOpen:
            return model.canOpenFolder
        case BrowserToolbar.ItemID.previousFile:
            return model.canStepSelection(by: -1)
        case BrowserToolbar.ItemID.nextFile:
            return model.canStepSelection(by: 1)
        case BrowserToolbar.ItemID.imageZoom:
            return model.canAdjustViewerTransform
        case BrowserToolbar.ItemID.exportPNG:
            return model.selectedImage != nil
        default:
            return true
        }
    }

    // MARK: - Control Builders & Actions

    private func makeToolbarButton(
        title: String?,
        symbolName: String,
        accessibilityLabel: String,
        action: Selector
    ) -> NSButton {
        let image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityLabel
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        ) ?? NSImage()
        let button: NSButton
        if let title {
            button = NSButton(title: title, image: image, target: self, action: action)
            button.imagePosition = .imageLeading
        } else {
            button = NSButton(image: image, target: self, action: action)
        }
        button.bezelStyle = .toolbar
        button.setAccessibilityLabel(accessibilityLabel)
        button.sizeToFit()
        if title != nil {
            let paddedWidth = ceil(button.fittingSize.width) + 10
            button.frame.size.width = paddedWidth
            button.translatesAutoresizingMaskIntoConstraints = false
            button.widthAnchor.constraint(greaterThanOrEqualToConstant: paddedWidth).isActive = true
        }
        return button
    }

    @objc private func handleToggleSidebar(_ sender: Any?) {
        model?.toggleSidebar()
    }

    @objc private func handleOpenFolder(_ sender: Any?) {
        model?.chooseFolder()
    }

    @objc private func handleViewModeChanged(_ sender: NSSegmentedControl) {
        let targetMode: BrowserMode = sender.selectedSegment == 1 ? .single : .grid
        model?.setMode(targetMode)
    }

    @objc private func handlePreviousFile(_ sender: Any?) {
        model?.stepSelection(-1)
    }

    @objc private func handleNextFile(_ sender: Any?) {
        model?.stepSelection(1)
    }

    @objc private func handleExportPNG(_ sender: Any?) {
        model?.exportPNG()
    }

    @objc private func handleToggleInspector(_ sender: Any?) {
        model?.toggleInspector()
    }

    // MARK: - Menus

    private func buildPaletteMenu() -> NSMenu {
        let menu = NSMenu(title: "Color Palette")
        guard let model else { return menu }

        let activePalette = ToolbarPalettePresentation.activePalette(for: model)
        menu.addItem(.sectionHeader(title: "Color Palette"))

        for palette in PaletteName.allCases {
            let item = NSMenuItem(
                title: palette.label,
                action: #selector(handleSelectPalette(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = palette.rawValue
            item.image = PaletteSwatchRenderer.image(for: palette)
            item.state = palette == activePalette ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: "Apply to:"))

        for scope in PaletteApplicationScope.allCases {
            let item = NSMenuItem(
                title: ToolbarPalettePresentation.scopeOptionLabel(
                    scope,
                    activeScope: model.paletteScope
                ),
                action: #selector(handleSelectPaletteScope(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = scope.rawValue
            menu.addItem(item)
        }

        return menu
    }

    @objc private func handleSelectPalette(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let palette = PaletteName(rawValue: raw) else { return }
        model?.viewer.applyPalette(palette)
    }

    @objc private func handleSelectPaletteScope(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let scope = PaletteApplicationScope(rawValue: raw) else { return }
        model?.viewer.setPaletteScope(scope)
    }

    private func buildZoomMenu() -> NSMenu {
        let menu = NSMenu(title: "Image Zoom")
        guard let model else { return menu }
        menu.autoenablesItems = false

        let zoomIn = NSMenuItem(
            title: "Zoom In",
            action: #selector(handleZoomIn(_:)),
            keyEquivalent: ""
        )
        zoomIn.target = self
        zoomIn.isEnabled = model.canZoomViewerIn
        menu.addItem(zoomIn)

        let zoomOut = NSMenuItem(
            title: "Zoom Out",
            action: #selector(handleZoomOut(_:)),
            keyEquivalent: ""
        )
        zoomOut.target = self
        zoomOut.isEnabled = model.canZoomViewerOut
        menu.addItem(zoomOut)

        menu.addItem(.separator())

        let fitItem = NSMenuItem(
            title: "Fit to Window",
            action: #selector(handleFitViewer(_:)),
            keyEquivalent: ""
        )
        fitItem.target = self
        fitItem.isEnabled = model.canAdjustViewerTransform
        menu.addItem(fitItem)

        let actualItem = NSMenuItem(
            title: "Actual Size (100%)",
            action: #selector(handleActualSize(_:)),
            keyEquivalent: ""
        )
        actualItem.target = self
        actualItem.isEnabled = model.canAdjustViewerTransform
        menu.addItem(actualItem)

        menu.addItem(.separator())

        for scale in viewerZoomPresetScales {
            let presetItem = NSMenuItem(
                title: viewerZoomPercentageLabel(for: scale),
                action: #selector(handleSelectZoomPreset(_:)),
                keyEquivalent: ""
            )
            presetItem.target = self
            presetItem.representedObject = scale
            presetItem.isEnabled = model.canAdjustViewerTransform
            menu.addItem(presetItem)
        }

        return menu
    }

    @objc private func handleZoomIn(_ sender: Any?) { model?.zoomViewerIn() }
    @objc private func handleZoomOut(_ sender: Any?) { model?.zoomViewerOut() }
    @objc private func handleFitViewer(_ sender: Any?) { model?.fitViewer() }
    @objc private func handleActualSize(_ sender: Any?) { model?.showViewerActualSize() }
    @objc private func handleSelectZoomPreset(_ sender: NSMenuItem) {
        guard let scale = sender.representedObject as? Double else { return }
        model?.setViewerScale(scale)
    }

    private func buildBrowserActionsMenu() -> NSMenu {
        let menu = NSMenu(title: "More browser actions")
        guard let model else { return menu }
        menu.autoenablesItems = false

        if model.mode == .single {
            let zoomRoot = NSMenuItem(title: "Image Zoom", action: nil, keyEquivalent: "")
            zoomRoot.submenu = buildZoomMenu()
            menu.addItem(zoomRoot)
            menu.addItem(.separator())
        }

        if model.mode == .grid {
            let densityRoot = NSMenuItem(title: "Grid Density", action: nil, keyEquivalent: "")
            let densityMenu = NSMenu(title: "Grid Density")
            for density in GridDensity.allCases {
                let item = NSMenuItem(
                    title: density.label,
                    action: #selector(handleSelectGridDensity(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = density.rawValue
                item.state = model.gridDensity == density ? .on : .off
                densityMenu.addItem(item)
            }
            densityRoot.submenu = densityMenu
            menu.addItem(densityRoot)

            let cardsItem = NSMenuItem(
                title: model.showsGridSpectroscopyCards
                    ? "Hide Spectrum Cards in Grid"
                    : "Show Spectrum Cards in Grid",
                action: #selector(handleToggleGridSpectroscopyCards(_:)),
                keyEquivalent: ""
            )
            cardsItem.target = self
            cardsItem.image = NSImage(
                systemSymbolName: "waveform.path.ecg.rectangle",
                accessibilityDescription: nil
            )
            cardsItem.isEnabled = !model.spectra.isEmpty
            menu.addItem(cardsItem)
            menu.addItem(.separator())
        }

        let copyItem = NSMenuItem(
            title: "Copy Image",
            action: #selector(handleCopyImage(_:)),
            keyEquivalent: ""
        )
        copyItem.target = self
        copyItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
        copyItem.isEnabled = model.selectedImage != nil
        menu.addItem(copyItem)

        let exportItem = NSMenuItem(
            title: "Export PNG…",
            action: #selector(handleExportPNG(_:)),
            keyEquivalent: ""
        )
        exportItem.target = self
        exportItem.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)
        exportItem.isEnabled = model.selectedImage != nil
        menu.addItem(exportItem)

        let finderItem = NSMenuItem(
            title: "Show in Finder",
            action: #selector(handleShowInFinder(_:)),
            keyEquivalent: ""
        )
        finderItem.target = self
        finderItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        finderItem.isEnabled = model.selectedCount > 0
        menu.addItem(finderItem)

        menu.addItem(.separator())

        let resetItem = NSMenuItem(
            title: "Reset Layout",
            action: #selector(handleResetLayout(_:)),
            keyEquivalent: ""
        )
        resetItem.target = self
        resetItem.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
        menu.addItem(resetItem)

        if model.selectionActionPresentation.placement == .overflow {
            menu.addItem(.separator())
            let trashItem = NSMenuItem(
                title: "Move to Trash…",
                action: #selector(handleMoveToTrash(_:)),
                keyEquivalent: ""
            )
            trashItem.target = self
            trashItem.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
            trashItem.isEnabled = model.canDeleteSelection
            menu.addItem(trashItem)
        }

        return menu
    }

    @objc private func handleSelectGridDensity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let density = GridDensity(rawValue: raw) else { return }
        model?.gridDensity = density
    }

    @objc private func handleToggleGridSpectroscopyCards(_ sender: Any?) {
        model?.toggleGridSpectroscopyCards()
    }

    @objc private func handleCopyImage(_ sender: Any?) {
        _ = model?.copySelectedImageToPasteboard()
    }

    @objc private func handleShowInFinder(_ sender: Any?) {
        model?.revealSelectedFilesInFinder()
    }

    @objc private func handleResetLayout(_ sender: Any?) {
        model?.resetLayout()
    }

    @objc private func handleMoveToTrash(_ sender: Any?) {
        model?.deleteSelectedFiles()
    }
}

/// Shared bordered capsule button base that handles hover tracking, dynamic
/// appearance updates, and opening an anchored `NSMenu`.
@MainActor
private class ToolbarCapsuleMenuBaseButton: NSButton {
    private let menuProvider: () -> NSMenu?
    private var isHovered = false
    private var trackingAreaRef: NSTrackingArea?

    init(
        frame: NSRect,
        menuProvider: @escaping () -> NSMenu?
    ) {
        self.menuProvider = menuProvider
        super.init(frame: frame)
        isBordered = false
        title = ""
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .default
        target = self
        action = #selector(openMenu(_:))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isEnabled: Bool {
        didSet {
            alphaValue = isEnabled ? 1.0 : 0.45
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let pillRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = pillRect.height / 2
        let path = NSBezierPath(roundedRect: pillRect, xRadius: radius, yRadius: radius)

        let fillColor = (isHighlighted || isHovered) ? AppTheme.NS.bgRaised : AppTheme.NS.bgCard
        fillColor.withAlphaComponent(0.92).setFill()
        path.fill()

        let strokeColor = (isHighlighted || isHovered) ? AppTheme.NS.borderStrong : AppTheme.NS.borderSubtle
        strokeColor.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    @objc private func openMenu(_ sender: Any?) {
        guard isEnabled, let menu = menuProvider() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)
    }
}

/// Bordered capsule toolbar pill displaying the active palette swatch, name,
/// and disclosure chevron, popping an `NSMenu` on click.
@MainActor
private final class PaletteToolbarPillButton: ToolbarCapsuleMenuBaseButton {
    private let swatchView = NSImageView()
    private let titleField = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()
    private var currentPalette: PaletteName

    init(palette: PaletteName, menuProvider: @escaping () -> NSMenu?) {
        self.currentPalette = palette
        super.init(frame: NSRect(x: 0, y: 0, width: 144, height: 28), menuProvider: menuProvider)

        swatchView.wantsLayer = true
        swatchView.layer?.cornerRadius = AppTheme.Radius.badge
        swatchView.layer?.masksToBounds = true
        swatchView.imageScaling = .scaleAxesIndependently
        swatchView.translatesAutoresizingMaskIntoConstraints = false

        titleField.font = NSFont.systemFont(ofSize: 12, weight: .medium)
        titleField.textColor = AppTheme.NS.textPrimary
        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.translatesAutoresizingMaskIntoConstraints = false

        chevronView.image = NSImage(
            systemSymbolName: "chevron.down",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        )
        chevronView.contentTintColor = AppTheme.NS.textSecondary
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [swatchView, titleField, chevronView])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            swatchView.widthAnchor.constraint(equalToConstant: 42),
            swatchView.heightAnchor.constraint(equalToConstant: 13),
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            chevronView.heightAnchor.constraint(equalToConstant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        update(palette: palette)
    }

    func update(palette: PaletteName) {
        currentPalette = palette
        swatchView.image = PaletteSwatchRenderer.image(for: palette)
        if titleField.stringValue != palette.label {
            titleField.stringValue = palette.label
            invalidateIntrinsicContentSize()
            frame.size = intrinsicContentSize
        }
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = titleField.intrinsicContentSize
        let width = 10 + 42 + 6 + ceil(labelSize.width) + 6 + 10 + 10
        return NSSize(width: width, height: 28)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let swatchBorderRect = convert(swatchView.frame, from: swatchView.superview)
        let swatchPath = NSBezierPath(
            roundedRect: swatchBorderRect,
            xRadius: AppTheme.Radius.badge,
            yRadius: AppTheme.Radius.badge
        )
        AppTheme.NS.borderSubtle.setStroke()
        swatchPath.lineWidth = 0.5
        swatchPath.stroke()
    }
}

/// Bordered capsule menu pill for compact toolbar dropdowns such as zoom.
@MainActor
private final class ToolbarCapsuleMenuButton: ToolbarCapsuleMenuBaseButton {
    private let titleField = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()

    var titleText: String = "" {
        didSet {
            if titleField.stringValue != titleText {
                titleField.stringValue = titleText
                invalidateIntrinsicContentSize()
                frame.size = intrinsicContentSize
                needsDisplay = true
            }
        }
    }

    var accessibilityValueText: String? {
        didSet {
            setAccessibilityValue(accessibilityValueText)
        }
    }

    init(
        title: String,
        accessibilityLabel: String,
        monospacedDigits: Bool,
        menuProvider: @escaping () -> NSMenu?
    ) {
        self.titleText = title
        super.init(frame: NSRect(x: 0, y: 0, width: 74, height: 28), menuProvider: menuProvider)
        setAccessibilityLabel(accessibilityLabel)

        titleField.stringValue = title
        titleField.font = monospacedDigits
            ? NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            : NSFont.systemFont(ofSize: 12, weight: .medium)
        titleField.textColor = AppTheme.NS.textPrimary
        titleField.alignment = .center
        titleField.lineBreakMode = .byTruncatingTail
        titleField.translatesAutoresizingMaskIntoConstraints = false

        chevronView.image = NSImage(
            systemSymbolName: "chevron.down",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        )
        chevronView.contentTintColor = AppTheme.NS.textSecondary
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [titleField, chevronView])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            chevronView.heightAnchor.constraint(equalToConstant: 10),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        frame.size = intrinsicContentSize
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = titleField.intrinsicContentSize
        let width = max(66, 10 + ceil(labelSize.width) + 4 + 10 + 10)
        return NSSize(width: width, height: 28)
    }
}

/// Borderless toolbar icon button that pops a dynamic `NSMenu` on click.
@MainActor
private final class ToolbarMenuButton: NSButton {
    private let menuProvider: () -> NSMenu?

    init(
        symbolName: String,
        accessibilityLabel: String,
        menuProvider: @escaping () -> NSMenu?
    ) {
        self.menuProvider = menuProvider
        super.init(frame: .zero)
        image = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: accessibilityLabel
        )?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        )
        bezelStyle = .toolbar
        setAccessibilityLabel(accessibilityLabel)
        target = self
        action = #selector(openMenu(_:))
        sizeToFit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func openMenu(_ sender: Any?) {
        guard let menu = menuProvider() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -4), in: self)
    }
}

private struct ToolbarFolderSummaryView: View {
    let model: AppModel

    private var title: String {
        ToolbarPresentation.folderTitle(folder: model.folder)
    }

    private var subtitle: String {
        ToolbarPresentation.folderSubtitle(
            folder: model.folder,
            loadState: model.datasetLoadState,
            watchState: model.watchState,
            sxmCount: model.files.count,
            datCount: model.spectra.count
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(AppTheme.Typography.section)
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(subtitle)
                .font(AppTheme.Typography.meta.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .frame(minWidth: 110, maxWidth: 240, alignment: .leading)
        .padding(.horizontal, AppTheme.Spacing.xs)
        .accessibilityElement(children: .combine)
    }
}

internal enum PaletteSwatchRenderer {
    static func image(for palette: PaletteName) -> NSImage {
        let pointSize = NSSize(width: 42, height: 13)
        let pixelWidth = 84
        let pixelHeight = 26
        guard
            let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        else {
            return NSImage(size: pointSize)
        }
        let stops = PaletteStore.shared.stops(for: palette)
        let colors = stops.map {
            CGColor(
                srgbRed: CGFloat($0.r),
                green: CGFloat($0.g),
                blue: CGFloat($0.b),
                alpha: 1
            )
        }
        let locations = stops.map { CGFloat($0.position) }
        guard let gradient = CGGradient(
            colorsSpace: space,
            colors: colors as CFArray,
            locations: locations
        ) else {
            return NSImage(size: pointSize)
        }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: 0, y: CGFloat(pixelHeight) / 2),
            end: CGPoint(x: CGFloat(pixelWidth), y: CGFloat(pixelHeight) / 2),
            options: []
        )
        guard let cgImage = context.makeImage() else {
            return NSImage(size: pointSize)
        }
        let image = NSImage(cgImage: cgImage, size: pointSize)
        image.isTemplate = false
        return image
    }
}

private let viewerZoomPresetScales = [
    0.25,
    0.5,
    1,
    2,
    4,
    8,
    16,
]

private func viewerZoomPercentageLabel(
    for scale: Double
) -> String {
    "\(Int((scale * 100).rounded()))%"
}

private struct SemanticNoticeBannerContainer<Content: View>: View {
    let severity: NoticeSeverity
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.leading, AppTheme.Spacing.md)
            .padding(.trailing, AppTheme.Spacing.md)
            .padding(.vertical, AppTheme.Spacing.sm)
            .frame(maxWidth: .infinity)
            .background {
                Rectangle()
                    .fill(.regularMaterial)
                    .overlay(
                        severity.bannerTintColor
                            .opacity(AppTheme.Opacity.backdropScrim)
                    )
            }
            .overlay(alignment: .leading) {
                Rectangle()
                    .fill(accentColor)
                    .frame(width: contrast == .increased ? 5 : AppTheme.Spacing.xs)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(AppTheme.borderSubtle)
                    .frame(height: contrast == .increased ? 2 : 1)
                    .accessibilityHidden(true)
            }
    }

    private var accentColor: Color {
        contrast == .increased ? AppTheme.textPrimary : severity.statusColor
    }
}

private struct UserNoticeBanner: View {
    let notice: UserNotice
    let onAction: (NoticeAction) -> Void
    let onDismiss: () -> Void
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        SemanticNoticeBannerContainer(severity: notice.severity) {
            HStack(alignment: .center, spacing: AppTheme.Spacing.sm) {
                Image(systemName: notice.severity.symbolName)
                    .font(AppTheme.Typography.body.weight(.semibold))
                    .foregroundStyle(contrast == .increased ? AppTheme.textPrimary : notice.severity.statusColor)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(notice.title)
                        .font(AppTheme.Typography.body.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text(notice.message)
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(notice.title)
                .accessibilityValue(notice.message)

                ForEach(notice.actions, id: \.self) { action in
                    Button(action.label) {
                        onAction(action)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(action.helpText)
                }

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help("Dismiss notification")
                .accessibilityLabel("Dismiss notification")
            }
        }
    }
}

private struct MetadataWarningStrip: View {
    let model: AppModel
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        SemanticNoticeBannerContainer(severity: .warning) {
            HStack(alignment: .center, spacing: AppTheme.Spacing.sm) {
                Image(systemName: NoticeSeverity.warning.symbolName)
                    .font(AppTheme.Typography.body.weight(.semibold))
                    .foregroundStyle(contrast == .increased ? AppTheme.textPrimary : AppTheme.statusWarn)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Metadata Features Are Limited")
                        .font(AppTheme.Typography.body.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    Text(model.metadataWarningSummary)
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textSecondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .layoutPriority(1)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Metadata warning")
                .accessibilityValue(model.metadataWarningSummary)

                Button("Details") {
                    model.showMetadataWarningDetails()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Show every metadata warning")
                .accessibilityHint(
                    "Opens a list of all metadata issues for this dataset."
                )

                Button("Retry") {
                    model.retryMetadataWarning()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!model.canRetryMetadataWarning)
                .help(
                    model.canRetryMetadataWarning
                        ? "Retry metadata setup for the current folder"
                        : "Retry is available after the current operation finishes"
                )
                .accessibilityHint(
                    "Retries metadata setup without changing the selected file."
                )

                Button {
                    model.dismissMetadataWarning()
                } label: {
                    Image(systemName: "xmark")
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.borderless)
                .help("Dismiss metadata warning")
                .accessibilityLabel("Dismiss metadata warning")
                .accessibilityHint(
                    "Hides this warning until a new metadata issue is reported."
                )
            }
        }
    }
}

private struct SelectionActionBar: View {
    let model: AppModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: AppTheme.Spacing.md) {
                selectionSummary.fixedSize()
                Spacer(minLength: AppTheme.Spacing.sm)
                HStack(spacing: AppTheme.Spacing.md) {
                    selectionActions
                }
                .fixedSize()
            }

            HStack(spacing: AppTheme.Spacing.md) {
                selectionSummary
                Spacer(minLength: AppTheme.Spacing.sm)
                Menu {
                    selectionActions
                } label: {
                    Label("Selection Actions", systemImage: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .controlSize(.small)
        .padding(.horizontal, AppTheme.Spacing.md)
        .padding(.vertical, AppTheme.Spacing.sm)
        .background(AppTheme.bgSelected)
        .overlay(alignment: .top) {
            Rectangle().fill(AppTheme.borderSubtle).frame(height: 1)
        }
    }

    private var selectionSummary: some View {
        Label("\(model.selectedCount) selected", systemImage: "checkmark.circle.fill")
            .font(AppTheme.Typography.body.weight(.semibold))
            .foregroundStyle(AppTheme.textPrimary)
            .lineLimit(1)
            .accessibilityLabel("\(model.selectedCount) files selected")
    }

    @ViewBuilder
    private var selectionActions: some View {
        Menu {
            if model.tags.isEmpty {
                Button("New Tag…") {
                    model.promptForNewTagForSelection()
                }
            } else {
                ForEach(model.tags) { tag in
                    Button(tag.name) {
                        model.addTagToSelection(tag.id)
                    }
                }
                Divider()
                Button("New Tag…") {
                    model.promptForNewTagForSelection()
                }
            }
        } label: {
            Label("Add Tag", systemImage: "tag")
        }
        .disabled(!model.canModifyTags)

        Menu {
            let removableTags = model.removableTagsForSelection()
            if removableTags.isEmpty {
                Text("No Tags")
            } else {
                ForEach(removableTags) { tag in
                    Button(tag.name) {
                        model.removeTagFromSelection(tag.id)
                    }
                }
            }
        } label: {
            Label("Remove Tag", systemImage: "tag.slash")
        }
        .disabled(
            !model.canModifyTags
                || model.removableTagsForSelection().isEmpty
        )

        Button {
            model.revealSelectedFilesInFinder()
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        .help("Reveal selected files in Finder")

        Button(role: .destructive) {
            model.deleteSelectedFiles()
        } label: {
            Label("Move to Trash…", systemImage: "trash")
        }
        .disabled(!model.canDeleteSelection)
        .help("Move selected visible files to the system Trash")
    }
}

struct BrowserStateView<Actions: View>: View {
    let icon: String
    let title: String
    let message: String
    var showsProgress = false
    @ViewBuilder let actions: Actions

    init(
        icon: String,
        title: String,
        message: String,
        showsProgress: Bool = false,
        @ViewBuilder actions: () -> Actions
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.showsProgress = showsProgress
        self.actions = actions()
    }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: AppTheme.Spacing.md) {
            if showsProgress {
                ProgressView()
                    .controlSize(.large)
            } else {
                ZStack {
                    AppTheme.Radius.shape(AppTheme.Radius.modal)
                        .fill(
                            Color.accentColor.opacity(
                                colorScheme == .dark
                                    ? AppTheme.Opacity.statusTintDark
                                    : AppTheme.Opacity.subtleTint
                            )
                        )
                        .frame(width: 56, height: 56)
                    Image(systemName: icon)
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                .accessibilityHidden(true)
            }

            VStack(spacing: AppTheme.Spacing.xs) {
                Text(title)
                    .font(AppTheme.Typography.emptyTitle)
                    .foregroundStyle(AppTheme.textPrimary)
                Text(message)
                    .font(AppTheme.Typography.secondary)
                    .foregroundStyle(AppTheme.textSecondary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
            }

            HStack(spacing: AppTheme.Spacing.sm) {
                actions
            }
            .controlSize(.large)
        }
        .padding(.horizontal, AppTheme.Spacing.xxl)
        .padding(.vertical, AppTheme.Spacing.xl)
        .frame(maxWidth: 420)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.modal)
                .fill(AppTheme.bgCard)
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.modal)
                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                )
        )
        .padding(AppTheme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(AppTheme.bgStage)
    }
}

extension BrowserStateView where Actions == EmptyView {
    init(
        icon: String,
        title: String,
        message: String,
        showsProgress: Bool = false
    ) {
        self.init(
            icon: icon,
            title: title,
            message: message,
            showsProgress: showsProgress
        ) {
            EmptyView()
        }
    }
}

struct KeyboardCommandOverlay: NSViewRepresentable {
    let onCommand: (BrowserKeyboardCommand) -> Bool
    var onZoomIn: (() -> Bool)? = nil

    func makeNSView(context: Context) -> KeyboardCommandCatcherView {
        let view = KeyboardCommandCatcherView()
        view.onCommand = onCommand
        view.onZoomIn = onZoomIn
        return view
    }

    func updateNSView(
        _ nsView: KeyboardCommandCatcherView,
        context: Context
    ) {
        nsView.onCommand = onCommand
        nsView.onZoomIn = onZoomIn
    }

    static func dismantleNSView(
        _ nsView: KeyboardCommandCatcherView,
        coordinator: ()
    ) {
        nsView.stopMonitoring()
    }
}

@MainActor
final class KeyboardCommandCatcherView: NSView {
    var onCommand: ((BrowserKeyboardCommand) -> Bool)?
    var onZoomIn: (() -> Bool)?
    private var eventMonitor: Any?

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stopMonitoring()
        } else {
            installEventMonitor()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    func stopMonitoring() {
        guard let eventMonitor else { return }
        NSEvent.removeMonitor(eventMonitor)
        self.eventMonitor = nil
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard isEventForThisWindow(event) else {
            return false
        }
        if isZoomInPlusKeyEquivalent(event),
           !AppModel.isTextInputResponder(window?.firstResponder) {
            return onZoomIn?() ?? false
        }
        guard let command = BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: event.keyCode,
            hasCommandModifiers:
                hasCommandModifiers(event),
            isShiftPressed:
                event.modifierFlags.contains(.shift),
            interactiveControlHasFocus:
                interactiveControlHasFocus,
            isRepeat: event.isARepeat
        ) else {
            return false
        }
        return onCommand?(command) ?? false
    }

    private func isZoomInPlusKeyEquivalent(_ event: NSEvent) -> Bool {
        let cmdModifiers = event.modifierFlags.intersection([.command, .option, .control])
        guard cmdModifiers == .command else { return false }
        if event.charactersIgnoringModifiers == "+" {
            return true
        }
        return event.keyCode == 24 && event.modifierFlags.contains(.shift)
    }

    private func isEventForThisWindow(_ event: NSEvent) -> Bool {
        guard let window else { return false }
        if let eventWindow = event.window {
            return eventWindow === window
        }
        return NSApp.keyWindow === window
    }

    private func hasCommandModifiers(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        return !modifiers.isEmpty
    }

    private var interactiveControlHasFocus: Bool {
        Self.shouldTreatFirstResponderAsInteractiveControl(window?.firstResponder)
    }

    internal static func shouldTreatFirstResponderAsInteractiveControl(
        _ firstResponder: NSResponder?
    ) -> Bool {
        guard let view = firstResponder as? NSView else {
            return false
        }
        var current: NSView? = view
        while let candidate = current {
            if candidate is NSText {
                return true
            }
            if candidate is NSTableView {
                return false
            }
            if candidate is NSControl {
                return true
            }
            current = candidate.superview
        }
        return false
    }

}

