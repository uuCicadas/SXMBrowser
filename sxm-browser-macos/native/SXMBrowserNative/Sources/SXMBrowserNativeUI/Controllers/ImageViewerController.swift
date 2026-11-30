import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import SXMBrowserAppCore
import SXMBrowserCore
import UniformTypeIdentifiers

@Observable
@MainActor
public final class ImageViewerController {
    internal enum CachedFrequencyShiftBounds: Equatable, Sendable {
        case available(FrequencyShiftBounds)
        case unavailable
    }

    private enum TaskKey {
        static let selectionDebounce = "selectionDebounce"
        static let prefetch = "prefetch"
        static let delayedLoading = "delayedLoading"
        static let pngExport = "pngExport"
    }

    private static let viewerZoomPresets: [Double] = [
        0.25,
        0.5,
        1,
        2,
        4,
        8,
        16,
    ]

    private static let viewerZoomFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 1
        return formatter
    }()

    public var mode: BrowserMode = .grid {
        didSet {
            onMenuStateInvalidated?()
        }
    }
    public var selectedChannel = ""
    public var selectedDirection: ScanDirection = .fwd
    public var selectedProcessing: ProcessingMode = .planeLinear
    public var selectedPalette: PaletteName = .duskViolet
    public var stmPreviewPalette: PaletteName {
        didSet {
            userDefaults.set(
                stmPreviewPalette.rawValue,
                forKey: BrowserDefaults.stmPreviewPalette
            )
            if stmPreviewPalette != oldValue {
                notifyPreviewPaletteChanged()
            }
        }
    }
    public var afmPreviewPalette: PaletteName {
        didSet {
            userDefaults.set(
                afmPreviewPalette.rawValue,
                forKey: BrowserDefaults.afmPreviewPalette
            )
            if afmPreviewPalette != oldValue {
                notifyPreviewPaletteChanged()
            }
        }
    }
    public var paletteScope: PaletteApplicationScope {
        didSet {
            userDefaults.set(
                paletteScope.rawValue,
                forKey: BrowserDefaults.paletteScope
            )
        }
    }
    public var showsScreenColorbar: Bool {
        didSet {
            userDefaults.set(
                showsScreenColorbar,
                forKey: BrowserDefaults.showsScreenColorbar
            )
        }
    }
    public var showsHoverReadout: Bool {
        didSet {
            userDefaults.set(
                showsHoverReadout,
                forKey: BrowserDefaults.showsHoverReadout
            )
        }
    }
    public var invertPalette = false
    public var scalePreset: ScalePreset = .full
    public var histogramBins: Int {
        didSet {
            userDefaults.set(
                histogramBins,
                forKey: BrowserDefaults.histogramBins
            )
            if histogramBins != oldValue {
                onHistogramBinsChanged?()
            }
        }
    }
    public var scaleLocked = false
    public var scaleMin: Double?
    public var scaleMax: Double?

    // X-02 cross-file lock state (kept separate from per-render `scaleLocked`).
    public var isScaleLockedAcrossFiles = false {
        didSet {
            onMenuStateInvalidated?()
        }
    }
    public internal(set) var lockedScaleUnit: String?
    public internal(set) var lockedChannelKind: ChannelKind?
    public var isChannelLockedAcrossFiles = false {
        didSet {
            onMenuStateInvalidated?()
        }
    }

    // S-01 & S-09 render transition / progress state.
    public internal(set) var renderedFrame: CoordinatorRenderedFrame? {
        didSet {
            updateCachedRenderedImage(for: renderedFrame)
            onMenuStateInvalidated?()
        }
    }
    public internal(set) var selectedRenderState: SelectedRenderState<SXMMetadata.ID> = .idle
    public internal(set) var transitionPlaceholderImage: NSImage?
    public internal(set) var transitionPlaceholderIsPriorFrame = false
    public internal(set) var showsDelayedLoadingIndicator = false
    public internal(set) var isRendering = false
    public internal(set) var viewerTransform = ViewerTransform() {
        didSet {
            onMenuStateInvalidated?()
        }
    }

    public var hasTransitionPlaceholder: Bool {
        guard mode == .single else { return false }
        return transitionPlaceholderImage != nil || renderedFrame != nil
    }

    @ObservationIgnored public let renderCoordinator: RenderCoordinator
    @ObservationIgnored private var cachedRenderedImage: (
        cgImage: CGImage,
        nsImage: NSImage
    )?
    @ObservationIgnored internal var inFlightCoalescedRequestID: UUID?
    @ObservationIgnored internal var hasPendingScaleRender = false
    @ObservationIgnored internal var pendingViewerGeometry: (
        imageSize: CGSize,
        viewportSize: CGSize
    )?
    @ObservationIgnored internal var onSTMPreviewPaletteChanged: (() -> Void)?
    @ObservationIgnored internal var onHistogramBinsChanged: (() -> Void)?
    @ObservationIgnored internal var onMenuStateInvalidated: (() -> Void)?
    @ObservationIgnored internal var frequencyShiftBoundsCache: [FrequencyShiftBoundsKey: CachedFrequencyShiftBounds] = [:]

    @ObservationIgnored internal var selectionRenderDebounceTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(selectionRenderDebounceTask, forKey: TaskKey.selectionDebounce)
        }
    }
    @ObservationIgnored internal var prefetchTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(prefetchTask, forKey: TaskKey.prefetch)
        }
    }
    @ObservationIgnored private var delayedLoadingTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(delayedLoadingTask, forKey: TaskKey.delayedLoading)
        }
    }
    @ObservationIgnored internal var pngExportTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(pngExportTask, forKey: TaskKey.pngExport)
        }
    }
    @ObservationIgnored private let trackedTasks = TrackedTaskBag()
    @ObservationIgnored private let quickLookTempFiles = QuickLookTempFileBag()

    @ObservationIgnored internal weak var dataset: DatasetSessionController?
    @ObservationIgnored internal weak var selection: SelectionController?
    @ObservationIgnored internal weak var thumbnails: ThumbnailPipeline?
    @ObservationIgnored internal var userDefaults: UserDefaults

    public init(
        renderCoordinator: RenderCoordinator = RenderCoordinator(),
        userDefaults: UserDefaults = .standard
    ) {
        self.renderCoordinator = renderCoordinator
        self.userDefaults = userDefaults
        self.stmPreviewPalette = BrowserDefaults.loadPalette(
            BrowserDefaults.stmPreviewPalette,
            fallback: .duskViolet,
            from: userDefaults
        )
        self.afmPreviewPalette = BrowserDefaults.loadPalette(
            BrowserDefaults.afmPreviewPalette,
            fallback: .gray,
            from: userDefaults
        )
        if let rawScope = userDefaults.string(forKey: BrowserDefaults.paletteScope),
           let scope = PaletteApplicationScope(rawValue: rawScope) {
            self.paletteScope = scope
        } else {
            self.paletteScope = .currentImage
        }
        self.showsScreenColorbar = BrowserDefaults.loadBool(
            BrowserDefaults.showsScreenColorbar,
            fallback: false,
            from: userDefaults
        )
        self.showsHoverReadout = BrowserDefaults.loadBool(
            BrowserDefaults.showsHoverReadout,
            fallback: false,
            from: userDefaults
        )
        self.histogramBins = BrowserDefaults.loadInt(
            BrowserDefaults.histogramBins,
            fallback: 256,
            range: 64...1024,
            from: userDefaults
        )
    }

    deinit {
        trackedTasks.cancelAll()
        quickLookTempFiles.removeAll()
    }

    public var currentRenderConfiguration: SelectedRenderConfiguration {
        SelectedRenderConfiguration(
            channel: selectedChannel,
            direction: selectedDirection,
            processing: selectedProcessing,
            palette: selectedPalette,
            invert: invertPalette,
            histogramBins: histogramBins,
            scale: scaleLocked
                ? .locked(min: scaleMin, max: scaleMax)
                : .automatic
        )
    }

    public func previewPalette(for channelName: String) -> PaletteName {
        classifyChannel(channelName).usesSTMPalette ? stmPreviewPalette : afmPreviewPalette
    }

    public func selectedChannelInfo(for file: SXMMetadata? = nil) -> SXMChannel? {
        let target = file ?? selection?.selectedFile
        return target?.channels.first { $0.name == selectedChannel }
    }

    public func renderedImage(for selectedID: SXMMetadata.ID?) -> NSImage? {
        guard mode == .single,
              let selectedID,
              let frame = renderedFrame,
              frame.request.fileID == selectedID else {
            return nil
        }
        if let cached = cachedRenderedImage, cached.cgImage === frame.image {
            return cached.nsImage
        }
        updateCachedRenderedImage(for: frame)
        return cachedRenderedImage?.nsImage
    }

    private func cachedOrWrappedImage(for frame: CoordinatorRenderedFrame?) -> NSImage? {
        guard let frame else { return nil }
        if let cached = cachedRenderedImage, cached.cgImage === frame.image {
            return cached.nsImage
        }
        return NSImage(
            cgImage: frame.image,
            size: NSSize(width: frame.image.width, height: frame.image.height)
        )
    }

    private func updateCachedRenderedImage(for frame: CoordinatorRenderedFrame?) {
        guard let frame else {
            cachedRenderedImage = nil
            return
        }
        if let cached = cachedRenderedImage, cached.cgImage === frame.image {
            return
        }
        cachedRenderedImage = (
            cgImage: frame.image,
            nsImage: NSImage(
                cgImage: frame.image,
                size: NSSize(width: frame.image.width, height: frame.image.height)
            )
        )
    }

    public func renderedStats(for selectedID: SXMMetadata.ID?) -> HistogramStats? {
        guard let selectedID,
              renderedFrame?.request.fileID == selectedID,
              renderedFrame?.stats?.bins == histogramBins else {
            return nil
        }
        return renderedFrame?.stats
    }

    public func canAdjustViewerTransform(selectedID: SXMMetadata.ID?) -> Bool {
        mode == .single
            && renderedImage(for: selectedID) != nil
            && viewerTransform.imageSize.isUsable
            && viewerTransform.viewportSize.isUsable
    }

    public func canZoomViewerIn(selectedID: SXMMetadata.ID?) -> Bool {
        canAdjustViewerTransform(selectedID: selectedID)
            && nextViewerScale(increasing: true) != nil
    }

    public func canZoomViewerOut(selectedID: SXMMetadata.ID?) -> Bool {
        canAdjustViewerTransform(selectedID: selectedID)
            && nextViewerScale(increasing: false) != nil
    }

    public var viewerZoomLabel: String {
        let percentage = viewerTransform.zoomPercentage
        let formatted = Self.viewerZoomFormatter.string(
            from: NSNumber(value: percentage)
        ) ?? "\(Int(percentage.rounded()))"
        switch viewerTransform.mode {
        case .fit:
            return "Fit · \(formatted)%"
        case .custom:
            return "\(formatted)%"
        }
    }

    public func nextViewerScale(increasing: Bool) -> Double? {
        let current = viewerTransform.scale
        let tolerance = 0.000_001
        if increasing {
            return Self.viewerZoomPresets.first { $0 > current + tolerance }
        }
        return Self.viewerZoomPresets.last { $0 < current - tolerance }
    }

    // MARK: - Selection & Display Defaults (X-02, X-04, S-01)

    public func applyDefaultsFromSelection() {
        guard let file = selection?.selectedFile else { return }
        let resolved = resolvedChannelAndDirection(for: file)
        selectedChannel = resolved?.channel ?? ""
        selectedDirection = resolved?.direction ?? .fwd

        let activeDatasetID = dataset?.activeDatasetSession?.datasetID
        if let datasetID = activeDatasetID,
           !selectedChannel.isEmpty,
           let savedPref = loadChannelDisplayPreference(
               for: selectedChannel,
               datasetID: datasetID
           ) {
            selectedProcessing = savedPref.processing
            invertPalette = savedPref.invert
            selectedPalette = savedPref.palette
        } else {
            selectedPalette = previewPalette(for: selectedChannel)
            selectedProcessing = defaultProcessing(for: selectedChannel)
            invertPalette = false
        }

        let channelInfo = selectedChannelInfo(for: file)
        if isChannelLockedAcrossFiles, let channelInfo {
            lockedChannelKind = channelInfo.kind
        }

        if isScaleLockedAcrossFiles {
            autoUnlockScaleIfUnitChanged(for: channelInfo)
        } else {
            resetScaleState()
        }
        renderCoordinator.discardProcessedData()
    }

    public func setMode(_ newMode: BrowserMode) {
        if mode == newMode {
            if newMode == .single,
               renderedImage(for: selection?.selectedID) == nil {
                if let file = selection?.selectedFile {
                    resolveTransitionPlaceholder(for: file, priorFrameImage: nil)
                }
                refreshSelectedImage(resetScale: false)
            }
            return
        }
        mode = newMode
        switch newMode {
        case .single:
            if let file = selection?.selectedFile {
                resolveTransitionPlaceholder(for: file, priorFrameImage: nil)
                selectedRenderState = .loading(fileID: file.id)
                isRendering = true
                scheduleDelayedLoadingIndicator(for: file.id)
            }
            refreshSelectedImage(resetScale: false)
        case .grid:
            cancelSelectionRenderDebounce()
            cancelPrefetch()
            cancelDelayedLoadingIndicator()
            isRendering = false
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
            invalidateActiveRender(clearFrame: true)
        }
    }

    public func setSTMPreviewPalette(_ palette: PaletteName) {
        stmPreviewPalette = palette
        guard !selectedChannel.isEmpty,
              classifyChannel(selectedChannel).usesSTMPalette else {
            return
        }
        selectedPalette = palette
        persistCurrentChannelDisplayPreference()
        if mode == .single {
            refreshSelectedImage(resetScale: false)
        } else {
            invalidateActiveRender(clearFrame: true)
        }
    }

    public func applyPalette(
        _ palette: PaletteName,
        scope: PaletteApplicationScope? = nil
    ) {
        if let scope, paletteScope != scope {
            paletteScope = scope
        }
        let resolvedScope = scope ?? paletteScope
        let activeChannel = resolvedActiveChannelForPalette
        let usesSTMPalette = activeChannel.isEmpty
            ? true
            : classifyChannel(activeChannel).usesSTMPalette

        selectedPalette = palette
        if !selectedChannel.isEmpty {
            persistCurrentChannelDisplayPreference()
        }
        if resolvedScope == .allSimilarChannels {
            syncSimilarChannelPreviewPalette(palette, usesSTMPalette: usesSTMPalette)
        }
        if mode == .single {
            refreshSelectedImage(resetScale: false)
        } else {
            invalidateActiveRender(clearFrame: true)
        }
    }

    public func setPaletteScope(_ scope: PaletteApplicationScope) {
        paletteScope = scope
        guard scope == .allSimilarChannels else { return }
        let activeChannel = resolvedActiveChannelForPalette
        let usesSTMPalette = activeChannel.isEmpty
            ? true
            : classifyChannel(activeChannel).usesSTMPalette
        syncSimilarChannelPreviewPalette(selectedPalette, usesSTMPalette: usesSTMPalette)
    }

    private var resolvedActiveChannelForPalette: String {
        if !selectedChannel.isEmpty {
            return selectedChannel
        }
        return selection?.selectedFile?.defaultChannel
            ?? selection?.selectedFile?.channels.first?.name
            ?? ""
    }

    private func syncSimilarChannelPreviewPalette(
        _ palette: PaletteName,
        usesSTMPalette: Bool
    ) {
        if usesSTMPalette {
            if stmPreviewPalette != palette {
                stmPreviewPalette = palette
            } else {
                notifyPreviewPaletteChanged()
            }
        } else {
            if afmPreviewPalette != palette {
                afmPreviewPalette = palette
            } else {
                notifyPreviewPaletteChanged()
            }
        }
    }

    private func notifyPreviewPaletteChanged() {
        if let onSTMPreviewPaletteChanged {
            onSTMPreviewPaletteChanged()
        } else {
            thumbnails?.invalidateAll()
        }
    }

    public func controlsChanged(resetScale: Bool = false) {
        persistCurrentChannelDisplayPreference()
        guard mode == .single else {
            if resetScale && !isScaleLockedAcrossFiles {
                resetScaleState()
            }
            invalidateActiveRender(clearFrame: true)
            return
        }
        refreshSelectedImage(resetScale: resetScale)
    }

    public func channelChanged() {
        guard let channel = selectedChannelInfo() else { return }
        if !channel.directions.contains(selectedDirection) {
            selectedDirection = channel.directions.first ?? .fwd
        }
        if isChannelLockedAcrossFiles {
            lockedChannelKind = channel.kind
        }
        if let datasetID = dataset?.activeDatasetSession?.datasetID,
           let savedPref = loadChannelDisplayPreference(
               for: selectedChannel,
               datasetID: datasetID
           ) {
            selectedProcessing = savedPref.processing
            invertPalette = savedPref.invert
            selectedPalette = savedPref.palette
        } else {
            selectedPalette = previewPalette(for: selectedChannel)
            selectedProcessing = defaultProcessing(for: selectedChannel)
            invertPalette = false
        }
        if isScaleLockedAcrossFiles {
            autoUnlockScaleIfUnitChanged(for: channel)
        }
        if mode == .single {
            refreshSelectedImage(resetScale: true)
        } else {
            if !isScaleLockedAcrossFiles {
                resetScaleState()
            }
            invalidateActiveRender(clearFrame: true)
        }
    }

    // MARK: - X-02 Cross-File Scale & Channel Locks

    public func toggleScaleLockAcrossFiles() {
        setScaleLockedAcrossFiles(!isScaleLockedAcrossFiles)
    }

    public func setScaleLockedAcrossFiles(_ locked: Bool) {
        if locked {
            let stats = renderedStats(for: selection?.selectedID)
            let lo = scaleMin ?? stats?.min
            let hi = scaleMax ?? stats?.max
            guard let lo, let hi, lo.isFinite, hi.isFinite, hi > lo else {
                isScaleLockedAcrossFiles = false
                lockedScaleUnit = nil
                dataset?.reportValidationRejection(
                    title: "Color scale unavailable",
                    message: "Open an image in Single view before locking its color scale.",
                    severity: .information
                )
                return
            }
            let unit = selectedChannelInfo()?.unit
            isScaleLockedAcrossFiles = true
            lockedScaleUnit = unit
            scaleLocked = true
            scaleMin = lo
            scaleMax = hi
            let unitNote = Self.displayUnitDescription(unit).map { " (\($0))" } ?? ""
            dataset?.presentToast(
                title: "Scale locked",
                message: "Keeping color scale across files\(unitNote).",
                severity: .information
            )
            return
        }

        guard isScaleLockedAcrossFiles || lockedScaleUnit != nil else { return }
        isScaleLockedAcrossFiles = false
        lockedScaleUnit = nil
        resetScaleState()
        if mode == .single {
            refreshSelectedImage(resetScale: true)
        } else {
            invalidateActiveRender(clearFrame: true)
        }
        dataset?.presentToast(
            title: "Scale unlocked",
            message: "Using automatic per-file color scale.",
            severity: .information
        )
    }

    public func toggleChannelLockAcrossFiles() {
        setChannelLockedAcrossFiles(!isChannelLockedAcrossFiles)
    }

    public func setChannelLockedAcrossFiles(_ locked: Bool) {
        if locked {
            guard !selectedChannel.isEmpty else {
                isChannelLockedAcrossFiles = false
                lockedChannelKind = nil
                dataset?.reportValidationRejection(
                    title: "No channel selected",
                    message: "Select an SXM file before locking its channel.",
                    severity: .information
                )
                return
            }
            isChannelLockedAcrossFiles = true
            lockedChannelKind = selectedChannelInfo()?.kind ?? classifyChannel(selectedChannel)
            dataset?.presentToast(
                title: "Channel locked",
                message: "Keeping “\(selectedChannel)” across files.",
                severity: .information
            )
            return
        }

        guard isChannelLockedAcrossFiles || lockedChannelKind != nil else { return }
        isChannelLockedAcrossFiles = false
        lockedChannelKind = nil
        dataset?.presentToast(
            title: "Channel unlocked",
            message: "Using each file's default channel.",
            severity: .information
        )
    }

    // MARK: - Scale Presets & Coalesced Stepless Drag

    public func setFullScale() {
        guard let stats = renderedStats(for: selection?.selectedID) else {
            dataset?.reportValidationRejection(
                title: "Scale unavailable",
                message: "Wait for image statistics before setting Full scale.",
                severity: .information
            )
            return
        }
        scalePreset = .full
        scaleLocked = true
        scaleMin = stats.min
        scaleMax = stats.max
        refreshSelectedImage(resetScale: false)
    }

    public func setPercentileScale() {
        guard let stats = renderedStats(for: selection?.selectedID) else {
            dataset?.reportValidationRejection(
                title: "Scale unavailable",
                message: "Wait for image statistics before setting 1-99% scale.",
                severity: .information
            )
            return
        }
        scalePreset = .percentile
        scaleLocked = true
        scaleMin = stats.p1
        scaleMax = stats.p99
        refreshSelectedImage(resetScale: false)
    }

    public func setSigmaScale(_ sigma: Double = 2.5) {
        guard let stats = renderedStats(for: selection?.selectedID) else {
            dataset?.reportValidationRejection(
                title: "Scale unavailable",
                message: "Wait for image statistics before setting 2.5σ scale.",
                severity: .information
            )
            return
        }
        scalePreset = .sigma
        scaleLocked = true
        scaleMin = stats.mean - sigma * stats.std
        scaleMax = stats.mean + sigma * stats.std
        refreshSelectedImage(resetScale: false)
    }

    public func applyScalePreset(_ preset: ScalePreset) {
        switch preset {
        case .full:
            setFullScale()
        case .percentile:
            setPercentileScale()
        case .sigma:
            setSigmaScale()
        case .manual:
            scalePreset = .manual
        }
    }

    public func updateScale(min: Double, max: Double) {
        guard min.isFinite, max.isFinite, max > min else {
            dataset?.reportValidationRejection(
                title: "Invalid color scale",
                message: "Maximum scale value must be greater than minimum.",
                severity: .warning
            )
            return
        }
        scalePreset = .manual
        scaleLocked = true
        scaleMin = min
        scaleMax = max
        scheduleCoalescedScaleRender()
    }

    private func scheduleCoalescedScaleRender() {
        if inFlightCoalescedRequestID != nil {
            hasPendingScaleRender = true
            return
        }
        dispatchCoalescedScaleRender()
    }

    private func dispatchCoalescedScaleRender() {
        guard let file = selection?.selectedFile, !selectedChannel.isEmpty else {
            cancelCoalescedScaleRender()
            selectedRenderState = .idle
            isRendering = false
            cancelDelayedLoadingIndicator()
            invalidateActiveRender(clearFrame: true)
            return
        }
        hasPendingScaleRender = false
        let request = renderCoordinator.render(
            file: file,
            configuration: currentRenderConfiguration
        )
        inFlightCoalescedRequestID = request.requestID
    }

    // MARK: - Selection Transitions, Repeat Throttle, & Rendering

    internal func handleSelectionChange(
        previousPrimaryID: SXMMetadata.ID?,
        trigger: SelectionTrigger,
        resetScale: Bool
    ) {
        viewerTransform = ViewerTransform()
        cancelSelectionRenderDebounce()
        cancelPrefetch()

        guard let selection, let newFile = selection.selectedFile else {
            cancelDelayedLoadingIndicator()
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
            isRendering = false
            invalidateActiveRender(clearFrame: true)
            return
        }

        let priorFrameImage: NSImage?
        if let frame = renderedFrame,
           let previousPrimaryID,
           frame.request.fileID == previousPrimaryID {
            priorFrameImage = cachedOrWrappedImage(for: frame)
        } else {
            priorFrameImage = transitionPlaceholderImage
        }

        applyDefaultsFromSelection()

        guard mode == .single else {
            cancelDelayedLoadingIndicator()
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
            isRendering = false
            invalidateActiveRender(clearFrame: true)
            return
        }

        invalidateActiveRender(clearFrame: false)
        resolveTransitionPlaceholder(for: newFile, priorFrameImage: priorFrameImage)
        selectedRenderState = .loading(fileID: newFile.id)
        isRendering = true
        scheduleDelayedLoadingIndicator(for: newFile.id)

        if case .keyboard(isRepeat: true) = trigger {
            let targetID = newFile.id
            selectionRenderDebounceTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(40))
                } catch {
                    return
                }
                guard let self,
                      !Task.isCancelled,
                      self.mode == .single,
                      self.selection?.selectedID == targetID else {
                    return
                }
                self.selectionRenderDebounceTask = nil
                self.refreshSelectedImage(resetScale: resetScale)
            }
            return
        }

        refreshSelectedImage(resetScale: resetScale)
    }

    public func refreshSelectedImage(resetScale: Bool) {
        guard let file = selection?.selectedFile, !selectedChannel.isEmpty else {
            selectedRenderState = .idle
            isRendering = false
            cancelDelayedLoadingIndicator()
            invalidateActiveRender(clearFrame: true)
            return
        }
        if resetScale && !isScaleLockedAcrossFiles {
            resetScaleState()
        }

        cancelCoalescedScaleRender()
        renderCoordinator.render(
            file: file,
            configuration: currentRenderConfiguration
        )
    }

    public func retrySelectedRender() {
        guard mode == .single, selection?.selectedFile != nil else {
            dataset?.reportValidationRejection(
                title: "Nothing to retry",
                message: "Select a file in Single view to retry rendering.",
                severity: .information
            )
            return
        }
        refreshSelectedImage(resetScale: false)
    }

    // MARK: - Thumbnails, Frequency Shift Bounds, & Geometry

    public func thumbnail(
        for file: SXMMetadata,
        usingSelection: Bool = false
    ) async -> NSImage? {
        guard !Task.isCancelled, let thumbnails else { return nil }
        let defaultChannel = file.defaultChannel ?? file.channels.first?.name ?? ""
        let channel = usingSelection && !selectedChannel.isEmpty ? selectedChannel : defaultChannel
        let channelInfo = file.channels.first(where: { $0.name == channel })
            ?? file.channels.first(where: { $0.name == defaultChannel })
        let direction = usingSelection ? selectedDirection : (channelInfo?.directions.first ?? .fwd)
        let processing = usingSelection ? selectedProcessing : defaultProcessing(for: channel)
        let palette = usingSelection ? selectedPalette : previewPalette(for: channel)
        let invert = usingSelection ? invertPalette : false
        return await thumbnails.thumbnail(
            for: file,
            channel: channel,
            direction: direction,
            processing: processing,
            palette: palette,
            invert: invert
        )
    }

    public func frequencyShiftBoundsKey(
        for file: SXMMetadata,
        channel: String,
        direction: ScanDirection
    ) -> FrequencyShiftBoundsKey? {
        guard isFrequencyShiftChannel(channel),
              let channelInfo = file.channels.first(where: { $0.name == channel }),
              !channelInfo.directions.isEmpty else {
            return nil
        }
        let resolvedDirection = channelInfo.directions.contains(direction)
            ? direction
            : channelInfo.directions[0]
        return FrequencyShiftBoundsKey(
            datasetRevision: renderCoordinator.datasetRevision,
            fileID: file.id,
            path: file.path,
            modifiedTime: file.modifiedTime,
            channel: channelInfo.name,
            direction: resolvedDirection
        )
    }

    public func cachedFrequencyShiftBounds(
        for key: FrequencyShiftBoundsKey
    ) -> FrequencyShiftBounds? {
        guard case .available(let bounds) = frequencyShiftBoundsCache[key] else {
            return nil
        }
        return bounds
    }

    public func loadFrequencyShiftBounds(
        for file: SXMMetadata,
        key: FrequencyShiftBoundsKey
    ) async -> FrequencyShiftBounds? {
        guard !Task.isCancelled,
              key.datasetRevision == renderCoordinator.datasetRevision,
              key.fileID == file.id,
              isFrequencyShiftChannel(key.channel) else {
            return nil
        }
        if let cached = frequencyShiftBoundsCache[key] {
            switch cached {
            case .available(let bounds):
                return bounds
            case .unavailable:
                return nil
            }
        }
        do {
            let matrix = try await renderCoordinator.matrix(
                for: file,
                key: MatrixKey(channel: key.channel, direction: key.direction),
                priority: .userInitiated
            )
            try Task.checkCancellation()
            let bounds = try await runDetachedCancellable(priority: .userInitiated) {
                try FrequencyShiftBounds.from(
                    matrix: matrix,
                    cancellation: .task
                )
            }
            guard !Task.isCancelled,
                  key.datasetRevision == renderCoordinator.datasetRevision else {
                return nil
            }
            frequencyShiftBoundsCache[key] = bounds.map(CachedFrequencyShiftBounds.available)
                ?? .unavailable
            return bounds
        } catch {
            return nil
        }
    }

    public func reconcileViewerGeometry(
        imageSize: CGSize,
        viewportSize: CGSize,
        defersViewportGeometry: Bool = false
    ) {
        if defersViewportGeometry {
            pendingViewerGeometry = (imageSize, viewportSize)
            return
        }
        var updated = viewerTransform
        updated.reconcile(
            imageSize: ViewerSize(
                width: imageSize.width,
                height: imageSize.height
            ),
            viewportSize: ViewerSize(
                width: viewportSize.width,
                height: viewportSize.height
            )
        )
        guard updated != viewerTransform else { return }
        viewerTransform = updated
    }

    public func fitViewer() {
        guard canAdjustViewerTransform(selectedID: selection?.selectedID) else { return }
        var updated = viewerTransform
        updated.fit()
        guard updated != viewerTransform else { return }
        viewerTransform = updated
    }

    public func showViewerActualSize() {
        setViewerScale(1)
    }

    public func setViewerScale(_ scale: Double) {
        guard canAdjustViewerTransform(selectedID: selection?.selectedID) else { return }
        var updated = viewerTransform
        updated.setCustomScale(
            scale,
            around: updated.viewportSize.center
        )
        guard updated != viewerTransform else { return }
        viewerTransform = updated
    }

    public func zoomViewerIn() {
        guard let scale = nextViewerScale(increasing: true) else { return }
        setViewerScale(scale)
    }

    public func zoomViewerOut() {
        guard let scale = nextViewerScale(increasing: false) else { return }
        setViewerScale(scale)
    }

    public func zoomViewer(
        by factor: Double,
        around anchor: ViewerPoint? = nil
    ) {
        guard canAdjustViewerTransform(selectedID: selection?.selectedID),
              factor.isFinite,
              factor > 0 else {
            return
        }
        var updated = viewerTransform
        updated.zoom(
            by: factor,
            around: anchor ?? updated.viewportSize.center
        )
        guard updated != viewerTransform else { return }
        viewerTransform = updated
    }

    public func toggleViewerFitOrActualSize(
        around anchor: ViewerPoint? = nil
    ) {
        guard canAdjustViewerTransform(selectedID: selection?.selectedID) else { return }
        var updated = viewerTransform
        if updated.mode == .fit {
            updated.showActualSize(around: anchor ?? updated.viewportSize.center)
        } else {
            updated.fit()
        }
        guard updated != viewerTransform else { return }
        viewerTransform = updated
    }

    public func commitViewerTransform(_ proposed: ViewerTransform) {
        guard canAdjustViewerTransform(selectedID: selection?.selectedID) else { return }
        var updated = proposed
        updated.reconcile(
            imageSize: viewerTransform.imageSize,
            viewportSize: viewerTransform.viewportSize
        )
        guard updated != viewerTransform else { return }
        viewerTransform = updated
    }

    // MARK: - PNG Export (S-11 Off-MainActor Tracked Task)

    public func exportPNG() {
        guard let file = selection?.selectedFile, !selectedChannel.isEmpty else {
            dataset?.reportValidationRejection(
                title: "Cannot export PNG",
                message: "Select an SXM file with an active channel first.",
                severity: .information
            )
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = exportFilename(for: file)
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        exportPNG(file: file, to: destination)
    }

    internal func exportPNG(file: SXMMetadata, to destination: URL) {
        pngExportTask?.cancel()
        let coordinator = renderCoordinator
        let expectedRevision = coordinator.datasetRevision
        let channel = selectedChannel
        let direction = selectedDirection
        let processing = selectedProcessing
        let palette = selectedPalette
        let vmin = scaleLocked ? scaleMin : nil
        let vmax = scaleLocked ? scaleMax : nil
        let invert = invertPalette

        pngExportTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.pngExportTask != nil && Task.isCancelled {
                    self.pngExportTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                let matrix = try await coordinator.matrix(
                    for: file,
                    key: MatrixKey(
                        channel: channel,
                        direction: direction
                    ),
                    priority: .userInitiated
                )
                try Task.checkCancellation()
                guard coordinator.datasetRevision == expectedRevision else {
                    throw CancellationError()
                }
                let options = RenderOptions(
                    channel: channel,
                    direction: direction,
                    processing: processing,
                    palette: palette,
                    vmin: vmin,
                    vmax: vmax,
                    invert: invert
                )
                try await runDetachedCancellable(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let data = try SXMRenderer.pngData(
                        matrix: matrix,
                        options: options,
                        cancellation: .task
                    )
                    try Task.checkCancellation()
                    let didAccess = destination.startAccessingSecurityScopedResource()
                    defer {
                        if didAccess {
                            destination.stopAccessingSecurityScopedResource()
                        }
                    }
                    try data.write(to: destination, options: .atomic)
                }
                try Task.checkCancellation()
                guard coordinator.datasetRevision == expectedRevision else { return }
                self.pngExportTask = nil
                self.dataset?.status = "Exported \(destination.lastPathComponent)"
                self.dataset?.presentToast(
                    title: "PNG exported",
                    message: destination.lastPathComponent
                )
            } catch is CancellationError {
                self.pngExportTask = nil
                return
            } catch {
                guard coordinator.datasetRevision == expectedRevision else { return }
                self.pngExportTask = nil
                self.dataset?.status = error.localizedDescription
                _ = self.dataset?.presentBanner(
                    title: "PNG export failed",
                    message: error.localizedDescription,
                    severity: .error
                )
            }
        }
    }

    internal func exportFilename(for file: SXMMetadata) -> String {
        let base = Self.filenameWithoutSXMExtension(file.filename)
        let channel = selectedChannel.replacingOccurrences(of: "/", with: "-")
        return "\(base)__\(channel)__\(selectedDirection.rawValue)__\(selectedProcessing.rawValue).png"
    }

    private static func filenameWithoutSXMExtension(_ filename: String) -> String {
        filename.replacingOccurrences(
            of: ".sxm",
            with: "",
            options: [.caseInsensitive, .anchored, .backwards],
            range: nil
        )
    }

    // MARK: - Copy Image (U-09) & Quick Look PNG Export (S-12)

    @discardableResult
    public func copySelectedImageToPasteboard(
        pasteboard: NSPasteboard = .general
    ) -> Bool {
        guard mode == .single,
              let selectedFile = selection?.selectedFile,
              let frame = renderedFrame,
              frame.request.fileID == selectedFile.id else {
            dataset?.reportValidationRejection(
                title: "No rendered image",
                message: "Open an image in Single view before copying.",
                severity: .information
            )
            return false
        }
        guard let pngData = Self.encodeCGImage(frame.image, as: .png),
              let tiffData = Self.encodeCGImage(frame.image, as: .tiff) else {
            dataset?.reportValidationRejection(
                title: "Copy failed",
                message: "Could not encode the current image.",
                severity: .error
            )
            return false
        }

        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        item.setData(tiffData, forType: .tiff)
        guard pasteboard.writeObjects([item]) else {
            dataset?.reportValidationRejection(
                title: "Copy failed",
                message: "Could not write image data to the Clipboard.",
                severity: .error
            )
            return false
        }

        dataset?.status = "Copied \(selectedFile.filename) to Clipboard."
        dataset?.presentToast(
            title: "Image copied",
            message: selectedFile.filename
        )
        return true
    }

    public func writeQuickLookPNGFromRenderedFrame(
        for file: SXMMetadata
    ) throws -> URL? {
        guard mode == .single,
              let frame = renderedFrame,
              frame.request.fileID == file.id,
              let pngData = Self.encodeCGImage(frame.image, as: .png) else {
            return nil
        }
        return try writeQuickLookTemporaryPNG(pngData, for: file)
    }

    public func prepareQuickLookPNGURL(for file: SXMMetadata) async throws -> URL {
        if let immediateURL = try writeQuickLookPNGFromRenderedFrame(for: file) {
            return immediateURL
        }
        let coordinator = renderCoordinator
        let expectedRevision = coordinator.datasetRevision
        let options = quickLookRenderOptions(for: file)
        let matrix = try await coordinator.matrix(
            for: file,
            key: MatrixKey(
                channel: options.channel,
                direction: options.direction
            ),
            priority: .userInitiated
        )
        try Task.checkCancellation()
        guard coordinator.datasetRevision == expectedRevision else {
            throw CancellationError()
        }
        let pngData = try await runDetachedCancellable(priority: .userInitiated) {
            try SXMRenderer.pngData(
                matrix: matrix,
                options: options,
                cancellation: .task
            )
        }
        try Task.checkCancellation()
        return try writeQuickLookTemporaryPNG(pngData, for: file)
    }

    public func cleanupQuickLookTempFiles() {
        quickLookTempFiles.removeAll()
    }

    internal var trackedQuickLookTempFileCount: Int {
        quickLookTempFiles.count
    }

    private func writeQuickLookTemporaryPNG(
        _ data: Data,
        for file: SXMMetadata
    ) throws -> URL {
        let base = Self.filenameWithoutSXMExtension(file.filename)
        let sanitizedBase = base.replacingOccurrences(of: "/", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(
            "sxm-quicklook-\(sanitizedBase)-\(UUID().uuidString).png",
            isDirectory: false
        )
        try data.write(to: url, options: .atomic)
        quickLookTempFiles.append(url)
        return url
    }

    internal func quickLookRenderOptions(for file: SXMMetadata) -> RenderOptions {
        let usesCurrentSelection = selection?.selectedID == file.id
            && !selectedChannel.isEmpty
            && file.channels.contains(where: { $0.name == selectedChannel })
        if usesCurrentSelection {
            return RenderOptions(
                channel: selectedChannel,
                direction: selectedDirection,
                processing: selectedProcessing,
                palette: selectedPalette,
                vmin: scaleLocked ? scaleMin : nil,
                vmax: scaleLocked ? scaleMax : nil,
                invert: invertPalette
            )
        }
        let resolved = resolvedChannelAndDirection(for: file)
        let channelName = resolved?.channel ?? file.defaultChannel ?? file.channels.first?.name ?? ""
        let direction = resolved?.direction ?? .fwd
        return RenderOptions(
            channel: channelName,
            direction: direction,
            processing: defaultProcessing(for: channelName),
            palette: previewPalette(for: channelName),
            invert: false
        )
    }

    internal static func encodeCGImage(
        _ image: CGImage,
        as type: UTType
    ) -> Data? {
        guard let mutableData = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                  mutableData,
                  type.identifier as CFString,
                  1,
                  nil
              ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    // MARK: - RenderCoordinator Event Handling & ±1 Prefetch

    internal func histogramBinsChanged() {
        guard mode == .single, let file = selection?.selectedFile else {
            return
        }
        renderCoordinator.updateHistogram(
            fileID: file.id,
            configuration: currentRenderConfiguration
        )
    }

    public func acceptsCoordinatorRequest(
        _ request: RenderRequestIdentity<SXMMetadata.ID>,
        configuration: SelectedRenderConfiguration,
        selectedID: SXMMetadata.ID?
    ) -> Bool {
        mode == .single
            && selectedID == request.fileID
            && configuration == currentRenderConfiguration
            && request.configuration == configuration.imageConfiguration
    }

    public func acceptsCoordinatorFrame(
        _ frame: CoordinatorRenderedFrame,
        selectedID: SXMMetadata.ID?
    ) -> Bool {
        if acceptsCoordinatorRequest(
            frame.request,
            configuration: frame.configuration,
            selectedID: selectedID
        ) {
            return true
        }
        guard inFlightCoalescedRequestID == frame.request.requestID,
              mode == .single,
              selectedID == frame.request.fileID,
              frame.request.configuration == frame.configuration.imageConfiguration else {
            return false
        }
        let current = currentRenderConfiguration
        return frame.configuration.processedConfiguration == current.processedConfiguration
            && frame.configuration.palette == current.palette
            && frame.configuration.invert == current.invert
            && frame.configuration.histogramBins == current.histogramBins
    }

    internal func handleRenderCoordinatorEvent(_ event: RenderCoordinatorEvent) {
        let selectedID = selection?.selectedID
        switch event {
        case .started(let request, let configuration):
            guard acceptsCoordinatorRequest(
                request,
                configuration: configuration,
                selectedID: selectedID
            ) else {
                return
            }
            dataset?.clearRenderFailureNotice()
            if renderedFrame?.request.processedKey == request.processedKey {
                selectedRenderState = .ready(fileID: request.fileID)
                isRendering = false
                cancelDelayedLoadingIndicator()
            } else {
                if let currentFrame = renderedFrame,
                   transitionPlaceholderImage == nil {
                    transitionPlaceholderImage = cachedOrWrappedImage(for: currentFrame)
                    transitionPlaceholderIsPriorFrame =
                        currentFrame.request.fileID != request.fileID
                }
                renderedFrame = nil
                selectedRenderState = .loading(fileID: request.fileID)
                isRendering = true
                scheduleDelayedLoadingIndicator(for: request.fileID)
            }

        case .imageReady(let frame):
            guard acceptsCoordinatorFrame(frame, selectedID: selectedID) else { return }
            dataset?.clearRenderFailureNotice()
            let finishedCoalescedRequest = inFlightCoalescedRequestID == frame.request.requestID
            if finishedCoalescedRequest {
                inFlightCoalescedRequestID = nil
            }
            renderedFrame = frame
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
            isRendering = false
            cancelDelayedLoadingIndicator()
            selectedRenderState = .ready(fileID: frame.request.fileID)
            if case .automatic = frame.configuration.scale, !isScaleLockedAcrossFiles {
                scaleMin = frame.automaticScaleMin
                scaleMax = frame.automaticScaleMax
            }
            if finishedCoalescedRequest && hasPendingScaleRender {
                dispatchCoalescedScaleRender()
            }
            scheduleNeighborPrefetch(around: frame.request.fileID)

        case .histogramReady(let frame):
            guard acceptsCoordinatorFrame(frame, selectedID: selectedID) else { return }
            renderedFrame = frame
            selectedRenderState = .ready(fileID: frame.request.fileID)

        case .failed(let failure):
            let wasInFlightCoalesced = inFlightCoalescedRequestID == failure.request.requestID
            guard (mode == .single
                && selectedID == failure.request.fileID
                && failure.request.configuration
                    == currentRenderConfiguration.imageConfiguration)
                || wasInFlightCoalesced else {
                return
            }
            if wasInFlightCoalesced, hasPendingScaleRender {
                inFlightCoalescedRequestID = nil
                dispatchCoalescedScaleRender()
                return
            }
            cancelCoalescedScaleRender()
            cancelDelayedLoadingIndicator()
            isRendering = false
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
            renderedFrame = nil
            selectedRenderState = .failed(
                fileID: failure.request.fileID,
                message: failure.message
            )
            dataset?.status = failure.message
            dataset?.renderFailureNoticeID = dataset?.presentBanner(
                title: "Image could not be rendered",
                message: failure.message,
                severity: .error,
                actions: [.retryRender, .showInFinder]
            )

        case .cleared:
            cancelCoalescedScaleRender()
            cancelDelayedLoadingIndicator()
            isRendering = false
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
            dataset?.clearRenderFailureNotice()
            renderedFrame = nil
            selectedRenderState = .idle
        }
    }

    // MARK: - Invalidation & Cleanup

    internal func cancelCoalescedScaleRender() {
        inFlightCoalescedRequestID = nil
        hasPendingScaleRender = false
    }

    public func invalidateActiveRender(clearFrame: Bool) {
        cancelCoalescedScaleRender()
        renderCoordinator.invalidate(clearFrame: clearFrame)
    }

    internal func resetForNewFolder() {
        cancelSelectionRenderDebounce()
        cancelPrefetch()
        cancelDelayedLoadingIndicator()
        cancelPNGExport()
        cleanupQuickLookTempFiles()
        clearFrequencyShiftBoundsCache()
        transitionPlaceholderImage = nil
        transitionPlaceholderIsPriorFrame = false
        isRendering = false
        viewerTransform = ViewerTransform()
        selectedRenderState = .idle
        invalidateActiveRender(clearFrame: true)
    }

    public func tearDown() {
        trackedTasks.cancelAll()
        selectionRenderDebounceTask = nil
        prefetchTask = nil
        delayedLoadingTask = nil
        pngExportTask = nil
        showsDelayedLoadingIndicator = false
        isRendering = false
        cleanupQuickLookTempFiles()
        invalidateActiveRender(clearFrame: true)
    }

    internal func cancelSelectionRenderDebounce() {
        selectionRenderDebounceTask?.cancel()
        selectionRenderDebounceTask = nil
    }

    internal func cancelPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
    }

    internal func cancelPNGExport() {
        pngExportTask?.cancel()
        pngExportTask = nil
    }

    internal func cancelDelayedLoadingIndicator() {
        delayedLoadingTask?.cancel()
        delayedLoadingTask = nil
        showsDelayedLoadingIndicator = false
    }

    internal func clearFrequencyShiftBoundsCache() {
        frequencyShiftBoundsCache.removeAll()
    }

    internal func removeFrequencyShiftBoundsEntries(forStandardizedPath path: String) {
        frequencyShiftBoundsCache = frequencyShiftBoundsCache.filter {
            $0.key.standardizedPath != path
        }
    }

    // MARK: - Private Helpers

    private func scheduleDelayedLoadingIndicator(for fileID: SXMMetadata.ID) {
        delayedLoadingTask?.cancel()
        showsDelayedLoadingIndicator = false
        delayedLoadingTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(80))
            } catch {
                return
            }
            guard let self,
                  !Task.isCancelled,
                  self.mode == .single,
                  self.selection?.selectedID == fileID,
                  case .loading(let loadingID) = self.selectedRenderState,
                  loadingID == fileID else {
                return
            }
            self.showsDelayedLoadingIndicator = true
        }
    }

    private func resolveTransitionPlaceholder(
        for file: SXMMetadata,
        priorFrameImage: NSImage?
    ) {
        if let thumbnails {
            let activeKey = ThumbnailPipeline.cacheKey(
                for: file,
                channel: selectedChannel,
                direction: selectedDirection,
                processing: selectedProcessing,
                palette: selectedPalette,
                invert: invertPalette
            )
            if let cached = thumbnails.cachedImage(forKey: activeKey) {
                transitionPlaceholderImage = cached
                transitionPlaceholderIsPriorFrame = false
                return
            }

            let defaultChannel = file.defaultChannel ?? file.channels.first?.name ?? ""
            if !defaultChannel.isEmpty {
                let channelInfo = file.channels.first { $0.name == defaultChannel }
                    ?? file.channels.first
                let defaultDirection = channelInfo?.directions.first ?? .fwd
                let defaultKey = ThumbnailPipeline.cacheKey(
                    for: file,
                    channel: defaultChannel,
                    direction: defaultDirection,
                    processing: defaultProcessing(for: defaultChannel),
                    palette: previewPalette(for: defaultChannel),
                    invert: false
                )
                if let cached = thumbnails.cachedImage(forKey: defaultKey) {
                    transitionPlaceholderImage = cached
                    transitionPlaceholderIsPriorFrame = false
                    return
                }
            }
        }

        if let priorFrameImage {
            transitionPlaceholderImage = priorFrameImage
            transitionPlaceholderIsPriorFrame = true
        } else {
            transitionPlaceholderImage = nil
            transitionPlaceholderIsPriorFrame = false
        }
    }

    private func scheduleNeighborPrefetch(around fileID: SXMMetadata.ID) {
        cancelPrefetch()
        guard mode == .single,
              let dataset,
              let selection,
              let currentIndex = selection.visibleIndex(of: fileID) else {
            return
        }
        let visible = dataset.visibleFiles
        var targets: [(file: SXMMetadata, key: MatrixKey)] = []
        for offset in [1, -1] {
            let neighborIndex = currentIndex + offset
            guard visible.indices.contains(neighborIndex) else { continue }
            let neighbor = visible[neighborIndex]
            guard neighbor.id != fileID,
                  let resolved = resolvedChannelAndDirection(for: neighbor) else {
                continue
            }
            targets.append((
                file: neighbor,
                key: MatrixKey(
                    channel: resolved.channel,
                    direction: resolved.direction
                )
            ))
        }
        guard !targets.isEmpty else { return }

        let coordinator = renderCoordinator
        let expectedRevision = coordinator.datasetRevision
        prefetchTask = Task(priority: .utility) {
            for target in targets {
                if Task.isCancelled { return }
                let isCurrentDataset = await MainActor.run {
                    coordinator.datasetRevision == expectedRevision
                }
                guard isCurrentDataset else { return }
                _ = try? await coordinator.matrix(
                    for: target.file,
                    key: target.key,
                    priority: .utility,
                    cachePolicy: .primary
                )
            }
        }
    }

    private func resolvedChannelAndDirection(
        for file: SXMMetadata
    ) -> (channel: String, direction: ScanDirection)? {
        guard !file.channels.isEmpty else { return nil }
        if isChannelLockedAcrossFiles {
            if !selectedChannel.isEmpty,
               let exactMatch = file.channels.first(where: { $0.name == selectedChannel }) {
                let direction = exactMatch.directions.contains(selectedDirection)
                    ? selectedDirection
                    : (exactMatch.directions.first ?? .fwd)
                return (exactMatch.name, direction)
            }
            if let lockedChannelKind,
               let kindMatch = file.channels.first(where: { $0.kind == lockedChannelKind }) {
                let direction = kindMatch.directions.contains(selectedDirection)
                    ? selectedDirection
                    : (kindMatch.directions.first ?? .fwd)
                return (kindMatch.name, direction)
            }
        }
        let defaultName = file.defaultChannel ?? file.channels.first?.name ?? ""
        let info = file.channels.first { $0.name == defaultName } ?? file.channels.first
        guard let info else { return nil }
        return (info.name, info.directions.first ?? .fwd)
    }

    private func autoUnlockScaleIfUnitChanged(for channel: SXMChannel?) {
        let newUnit = channel?.unit
        guard !Self.physicalUnitsMatch(lockedScaleUnit, newUnit) else {
            return
        }
        let oldDesc = Self.displayUnitDescription(lockedScaleUnit) ?? "unitless"
        let newDesc = Self.displayUnitDescription(newUnit) ?? "unitless"
        isScaleLockedAcrossFiles = false
        lockedScaleUnit = nil
        resetScaleState()
        dataset?.presentToast(
            title: "Scale lock cleared",
            message: "Channel unit changed from \(oldDesc) to \(newDesc).",
            severity: .warning
        )
    }

    private func resetScaleState() {
        scalePreset = .full
        scaleLocked = false
        scaleMin = nil
        scaleMax = nil
    }

    private static func physicalUnitsMatch(_ lhs: String?, _ rhs: String?) -> Bool {
        let a = (lhs ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let b = (rhs ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return a == b
    }

    private static func displayUnitDescription(_ unit: String?) -> String? {
        let trimmed = (unit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - X-04 Per-Channel Display Preferences (UserDefaults only)

    internal func persistCurrentChannelDisplayPreference() {
        guard let datasetID = dataset?.activeDatasetSession?.datasetID,
              !selectedChannel.isEmpty else {
            return
        }
        let key = Self.channelDisplayPreferencesDefaultsKey(datasetID: datasetID)
        var map = loadChannelDisplayPreferencesMap(forKey: key)
        map[selectedChannel] = ChannelDisplayPreference(
            processing: selectedProcessing,
            invert: invertPalette,
            palette: selectedPalette
        )
        if let encoded = try? JSONEncoder().encode(map) {
            userDefaults.set(encoded, forKey: key)
        }
    }

    internal func loadChannelDisplayPreference(
        for channel: String,
        datasetID: UUID
    ) -> ChannelDisplayPreference? {
        let key = Self.channelDisplayPreferencesDefaultsKey(datasetID: datasetID)
        return loadChannelDisplayPreferencesMap(forKey: key)[channel]
    }

    private func loadChannelDisplayPreferencesMap(
        forKey key: String
    ) -> [String: ChannelDisplayPreference] {
        guard let data = userDefaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(
                  [String: ChannelDisplayPreference].self,
                  from: data
              ) else {
            return [:]
        }
        return decoded
    }

    internal static func channelDisplayPreferencesDefaultsKey(datasetID: UUID) -> String {
        "\(BrowserDefaults.channelDisplayPreferencesByDataset)."
            + datasetID.uuidString.lowercased()
    }
}

private final class QuickLookTempFileBag: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return urls.count
    }

    func append(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func removeAll() {
        lock.lock()
        let pending = urls
        urls.removeAll()
        lock.unlock()
        for url in pending {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
