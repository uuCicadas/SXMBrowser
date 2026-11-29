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

struct BrowserToolbar: CustomizableToolbarContent {
    @Bindable var model: AppModel

    internal static func showsZoomControls(for mode: BrowserMode) -> Bool {
        mode == .single
    }

    private var activePalette: PaletteName {
        ToolbarPalettePresentation.activePalette(for: model)
    }

    var body: some CustomizableToolbarContent {
        ToolbarItem(id: "sidebar", placement: .navigation) {
            Button {
                model.toggleSidebar()
            } label: {
                Label("File List", systemImage: "sidebar.left")
            }
            .help(model.actualSidebarVisible ? "Hide file list" : "Show file list")
        }
        .customizationBehavior(.disabled)

        ToolbarItem(id: "folder-summary", placement: .navigation) {
            ToolbarFolderSummaryView(model: model)
        }
        .customizationBehavior(.disabled)

        ToolbarItem(id: "view-mode") {
            Picker("View mode", selection: Binding(
                get: { model.mode }, set: { model.setMode($0) }
            )) {
                Label("Grid", systemImage: "square.grid.2x2").tag(BrowserMode.grid)
                Label("Single", systemImage: "rectangle").tag(BrowserMode.single)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
            .frame(width: 84)
            .help("Switch between grid and single-image views")
        }

        ToolbarItem(id: "previous-file") {
            Button {
                model.stepSelection(-1)
            } label: {
                Label("Previous File", systemImage: "chevron.left")
            }
            .disabled(!model.canStepSelection(by: -1))
            .help("Previous visible file")
        }

        ToolbarItem(id: "next-file") {
            Button {
                model.stepSelection(1)
            } label: {
                Label("Next File", systemImage: "chevron.right")
            }
            .disabled(!model.canStepSelection(by: 1))
            .help("Next visible file")
        }

        if Self.showsZoomControls(for: model.mode) {
            ToolbarItem(id: "image-zoom") {
                ViewerZoomControls(model: model)
            }
        }

        ToolbarItem(id: "file-position", placement: .status) {
            Text(model.selectedPositionText)
                .font(AppTheme.Typography.secondary.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
                .help("File position")
        }

        ToolbarItem(id: "export-png") {
            Button {
                model.exportPNG()
            } label: {
                Label("Export PNG…", systemImage: "square.and.arrow.up")
            }
            .disabled(model.selectedImage == nil)
        }
        .defaultCustomization(.hidden)

        ToolbarItem(id: "browser-actions", placement: .primaryAction) {
            browserActionsMenu
        }

        ToolbarItem(id: "palette", placement: .primaryAction) {
            Menu {
                Section("Color Palette") {
                    Picker("Color Palette", selection: Binding(
                        get: { activePalette },
                        set: { model.viewer.applyPalette($0) }
                    )) {
                        ForEach(PaletteName.allCases, id: \.self) { palette in
                            Label {
                                Text(palette.label)
                            } icon: {
                                Image(nsImage: PaletteSwatchRenderer.image(for: palette))
                            }
                            .tag(palette)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }

                Divider()

                Section("Apply to:") {
                    ForEach(PaletteApplicationScope.allCases) { scope in
                        Button {
                            model.viewer.setPaletteScope(scope)
                        } label: {
                            Text(
                                ToolbarPalettePresentation.scopeOptionLabel(
                                    scope,
                                    activeScope: model.paletteScope
                                )
                            )
                        }
                    }
                }
            } label: {
                HStack(spacing: AppTheme.Spacing.xs) {
                    PaletteSwatch(palette: activePalette)
                    Text(activePalette.label)
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help(
                "Color palette: \(activePalette.label) (\(ToolbarPalettePresentation.scopeTitle(for: model.paletteScope)))"
            )
            .accessibilityLabel("Color palette")
            .accessibilityValue(
                "\(activePalette.label), \(ToolbarPalettePresentation.scopeTitle(for: model.paletteScope))"
            )
        }

        ToolbarItem(id: "inspector", placement: .primaryAction) {
            Button {
                model.toggleInspector()
            } label: {
                Label("Inspector", systemImage: "sidebar.right")
            }
            .help(model.actualInspectorVisible ? "Hide inspector" : "Show inspector")
        }
        .customizationBehavior(.disabled)
    }

    private var browserActionsMenu: some View {
        Menu {
            if model.mode == .single {
                Menu("Image Zoom") {
                    Button("Fit to Window") {
                        model.fitViewer()
                    }
                    .disabled(!model.canAdjustViewerTransform)

                    Button("Actual Size (100%)") {
                        model.showViewerActualSize()
                    }
                    .disabled(!model.canAdjustViewerTransform)

                    Divider()

                    Button("Zoom In") {
                        model.zoomViewerIn()
                    }
                    .disabled(!model.canZoomViewerIn)

                    Button("Zoom Out") {
                        model.zoomViewerOut()
                    }
                    .disabled(!model.canZoomViewerOut)

                    Divider()

                    ForEach(
                        viewerZoomPresetScales,
                        id: \.self
                    ) { scale in
                        Button(
                            viewerZoomPercentageLabel(
                                for: scale
                            )
                        ) {
                            model.setViewerScale(scale)
                        }
                        .disabled(
                            !model.canAdjustViewerTransform
                        )
                    }
                }

                Divider()
            }

            if model.mode == .grid {
                Picker(
                    "Grid density",
                    selection: $model.gridDensity
                ) {
                    ForEach(GridDensity.allCases) { density in
                        Text(density.label).tag(density)
                    }
                }

                Button {
                    model.toggleGridSpectroscopyCards()
                } label: {
                    Label(
                        model.showsGridSpectroscopyCards
                            ? "Hide Spectrum Cards in Grid"
                            : "Show Spectrum Cards in Grid",
                        systemImage:
                            "waveform.path.ecg.rectangle"
                    )
                }
                .disabled(model.spectra.isEmpty)

                Divider()
            }

            Button {
                _ = model.copySelectedImageToPasteboard()
            } label: {
                Label(
                    "Copy Image",
                    systemImage: "doc.on.doc"
                )
            }
            .disabled(model.selectedImage == nil)

            Button {
                model.exportPNG()
            } label: {
                Label(
                    "Export PNG…",
                    systemImage: "square.and.arrow.up"
                )
            }
            .disabled(model.selectedImage == nil)

            Button {
                model.revealSelectedFilesInFinder()
            } label: {
                Label(
                    "Show in Finder",
                    systemImage: "folder"
                )
            }
            .disabled(model.selectedCount == 0)

            Divider()

            Button {
                model.resetLayout()
            } label: {
                Label("Reset Layout", systemImage: "rectangle.3.group")
            }

            if model.selectionActionPresentation.placement
                == .overflow {
                Divider()
                Button(role: .destructive) {
                    model.deleteSelectedFiles()
                } label: {
                    Label(
                        "Move to Trash…",
                        systemImage: "trash"
                    )
                }
                .disabled(!model.canDeleteSelection)
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(AppTheme.Typography.body)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("More browser actions")
        .accessibilityLabel("More browser actions")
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

/// Compact gradient chip that shows the current color palette at a glance;
/// the surrounding menu lists every palette and scope. Drawn as an NSImage so
/// toolbar menu labels keep the bitmap instead of collapsing it to text.
private struct PaletteSwatch: View {
    let palette: PaletteName

    var body: some View {
        Image(nsImage: PaletteSwatchRenderer.image(for: palette))
            .renderingMode(.original)
            .resizable()
            .frame(width: 42, height: 13)
            .clipShape(AppTheme.Radius.shape(AppTheme.Radius.badge))
            .overlay(
                AppTheme.Radius.shape(AppTheme.Radius.badge)
                    .strokeBorder(
                        AppTheme.borderSubtle,
                        lineWidth: 0.5
                    )
            )
            .accessibilityHidden(true)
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

private struct ViewerZoomControls: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button("Zoom In") {
                model.zoomViewerIn()
            }
            .disabled(!model.canZoomViewerIn)

            Button("Zoom Out") {
                model.zoomViewerOut()
            }
            .disabled(!model.canZoomViewerOut)

            Divider()

            Button("Fit to Window") {
                model.fitViewer()
            }
            .disabled(!model.canAdjustViewerTransform)

            Button("Actual Size (100%)") {
                model.showViewerActualSize()
            }
            .disabled(!model.canAdjustViewerTransform)

            Divider()

            ForEach(
                viewerZoomPresetScales,
                id: \.self
            ) { scale in
                Button(
                    viewerZoomPercentageLabel(
                        for: scale
                    )
                ) {
                    model.setViewerScale(scale)
                }
                .disabled(!model.canAdjustViewerTransform)
            }
        } label: {
            Text(model.viewerZoomLabel)
                .font(AppTheme.Typography.secondary.monospacedDigit())
                .frame(minWidth: 62)
        }
        .menuStyle(.borderlessButton)
        .disabled(!model.canAdjustViewerTransform)
        .fixedSize()
        .help("Choose image zoom")
        .accessibilityLabel("Image zoom")
        .accessibilityValue(model.viewerZoomLabel)
    }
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

