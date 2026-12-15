import AppKit
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

@Observable
@MainActor
public final class AppModel {
    public static let defaultSidebarWidth: CGFloat = 300
    public static let defaultInspectorWidth: CGFloat = 320
    public static let sidebarWidthRange: ClosedRange<CGFloat> = 220...460
    public static let inspectorWidthRange: ClosedRange<CGFloat> = 260...430

    public let services: SharedAppServices
    public let dataset: DatasetSessionController
    public let selectionController: SelectionController
    public let viewer: ImageViewerController
    public let spectroscopy: SpectroscopyController
    public let tagAndDeletion: TagAndDeletionController
    public let metadataTransfer: DatasetMetadataTransferController
    public let thumbnails: ThumbnailPipeline
    public let curvePipeline: SpectroscopyCurvePipeline

    public private(set) var menuCommandState = MenuCommandState()
    public internal(set) var isTextInputFocused = false
    @ObservationIgnored public internal(set) weak var hostWindow: NSWindow?

    public var sidebarWidth: CGFloat = BrowserDefaults.loadCGFloat(
        BrowserDefaults.sidebarWidth,
        fallback: AppModel.defaultSidebarWidth,
        range: AppModel.sidebarWidthRange
    )
    public var inspectorWidth: CGFloat = BrowserDefaults.loadCGFloat(
        BrowserDefaults.inspectorWidth,
        fallback: AppModel.defaultInspectorWidth,
        range: AppModel.inspectorWidthRange
    )
    public var isSidebarVisible = BrowserDefaults.loadBool(BrowserDefaults.sidebarVisible, fallback: true) {
        didSet { UserDefaults.standard.set(isSidebarVisible, forKey: BrowserDefaults.sidebarVisible) }
    }
    public var isInspectorVisible = BrowserDefaults.loadBool(BrowserDefaults.inspectorVisible, fallback: true) {
        didSet { UserDefaults.standard.set(isInspectorVisible, forKey: BrowserDefaults.inspectorVisible) }
    }
    public internal(set) var actualSidebarVisible = true {
        didSet { syncMenuCommandState() }
    }
    public internal(set) var actualInspectorVisible = true {
        didSet { syncMenuCommandState() }
    }
    public internal(set) var sidebarVisibilityRequestID: UUID?
    public internal(set) var inspectorVisibilityRequestID: UUID?

    public var gridDensity: GridDensity = BrowserDefaults.loadGridDensity() {
        didSet { UserDefaults.standard.set(gridDensity.rawValue, forKey: BrowserDefaults.gridDensity) }
    }
    public internal(set) var filenameSearchFocusRequestID: UUID?
    public internal(set) var filenameSearchBlurRequestID: UUID?

    @ObservationIgnored internal var splitLayoutInteracting = false
    @ObservationIgnored internal var viewportResizing = false
    internal var defersViewportGeometry: Bool { splitLayoutInteracting || viewportResizing }

    public init(
        services: SharedAppServices = .shared,
        metadataStore: DatasetMetadataStore? = nil,
        legacyTagMigrator: LegacyTagMigrator? = nil,
        folderBookmarker: (any FolderBookmarking)? = nil,
        renderCoordinator: RenderCoordinator? = nil,
        thumbnailPipeline: ThumbnailPipeline? = nil,
        curvePipeline: SpectroscopyCurvePipeline? = nil,
        persistsLastFolder: Bool = true,
        userDefaults: UserDefaults = .standard
    ) {
        self.services = services
        let resolvedMetadataStore = metadataStore ?? services.metadataStore
        let resolvedBookmarker = folderBookmarker ?? MacOSFolderBookmarker()
        let resolvedRenderCoordinator = renderCoordinator ?? RenderCoordinator(
            makeMatrixCache: { services.matrixCache }
        )
        let dataset = DatasetSessionController(
            metadataStore: resolvedMetadataStore,
            legacyTagMigrator: legacyTagMigrator,
            folderBookmarker: resolvedBookmarker,
            persistsLastFolder: persistsLastFolder,
            userDefaults: userDefaults
        )
        let selectionController = SelectionController(dataset: dataset)
        let viewer = ImageViewerController(
            renderCoordinator: resolvedRenderCoordinator,
            userDefaults: userDefaults
        )
        let spectroscopy = SpectroscopyController()
        let thumbnails = thumbnailPipeline ?? ThumbnailPipeline(renderCoordinator: resolvedRenderCoordinator)
        let curvePipeline = curvePipeline ?? SpectroscopyCurvePipeline()
        let tagAndDeletion = TagAndDeletionController(
            dataset: dataset,
            selection: selectionController,
            viewer: viewer,
            spectroscopy: spectroscopy,
            thumbnails: thumbnails,
            curvePipeline: curvePipeline
        )
        let metadataTransfer = DatasetMetadataTransferController(
            dataset: dataset,
            selection: selectionController,
            spectroscopy: spectroscopy
        )

        self.dataset = dataset
        self.selectionController = selectionController
        self.viewer = viewer
        self.spectroscopy = spectroscopy
        self.tagAndDeletion = tagAndDeletion
        self.metadataTransfer = metadataTransfer
        self.thumbnails = thumbnails
        self.curvePipeline = curvePipeline

        dataset.selection = selectionController
        dataset.viewer = viewer
        dataset.spectroscopy = spectroscopy
        dataset.thumbnails = thumbnails
        dataset.curvePipeline = curvePipeline
        dataset.metadataTransfer = metadataTransfer
        dataset.tagAndDeletion = tagAndDeletion

        viewer.dataset = dataset
        viewer.selection = selectionController
        viewer.thumbnails = thumbnails

        spectroscopy.dataset = dataset
        spectroscopy.selection = selectionController
        spectroscopy.curvePipeline = curvePipeline

        dataset.associatedSpectraProvider = { [weak spectroscopy, weak dataset] file in
            guard let spectroscopy, let dataset else { return [] }
            return spectroscopy.spectra(for: file, in: dataset.spectra)
        }
        dataset.associatedDATFilenamesProvider = { [weak spectroscopy] file in
            spectroscopy?.associatedDATFilenames(for: file) ?? []
        }
        dataset.associationRevisionProvider = { [weak spectroscopy] in
            spectroscopy?.associationRevision ?? 0
        }

        selectionController.modeProvider = { [weak viewer] in viewer?.mode ?? .grid }
        selectionController.displayItemsProvider = { [weak spectroscopy, weak dataset] in
            guard let spectroscopy, let dataset else { return [] }
            return spectroscopy.visibleDisplayItems(for: dataset.visibleFiles, version: dataset.visibleFilesVersion)
        }
        selectionController.defersGeometryProvider = { [weak self] in self?.defersViewportGeometry ?? false }
        selectionController.commitFilenameSearchProvider = { [weak dataset] in dataset?.commitFilenameSearch() }
        selectionController.onPrimarySelectionChanged = { [weak viewer, weak spectroscopy, weak selectionController, weak dataset] prev, trigger, resetScale in
            viewer?.handleSelectionChange(previousPrimaryID: prev, trigger: trigger, resetScale: resetScale)
            spectroscopy?.reconcileSingleSpectroscopyState()
            if let dataset, dataset.datasetLoadState == .ready {
                selectionController?.persistLastSelectedPathIfNeeded(
                    session: dataset.activeDatasetSession,
                    userDefaults: dataset.userDefaults
                )
            }
        }

        viewer.onSTMPreviewPaletteChanged = { [weak thumbnails] in thumbnails?.invalidateAll() }
        viewer.onHistogramBinsChanged = { [weak viewer] in viewer?.histogramBinsChanged() }
        resolvedRenderCoordinator.onEvent = { [weak viewer] event in viewer?.handleRenderCoordinatorEvent(event) }

        let syncMenu: () -> Void = { [weak self] in self?.syncMenuCommandState() }
        dataset.onMenuStateInvalidated = syncMenu
        selectionController.onMenuStateInvalidated = syncMenu
        viewer.onMenuStateInvalidated = syncMenu
        spectroscopy.onMenuStateInvalidated = syncMenu
        syncMenuCommandState()
    }

    // MARK: - Sub-controller Forwarders

    public var folder: URL? { get { dataset.folder } set { dataset.folder = newValue } }
    public var files: [SXMMetadata] { get { dataset.files } set { dataset.files = newValue } }
    public var spectra: [SpectroscopyFile] { get { dataset.spectra } set { dataset.spectra = newValue } }
    public var scanIssues: [ScanIssue] { get { dataset.scanIssues } set { dataset.scanIssues = newValue } }
    public var datasetLoadState: DatasetLoadState { get { dataset.datasetLoadState } set { dataset.datasetLoadState = newValue } }
    public var status: String { get { dataset.status } set { dataset.status = newValue } }
    public var metadataWarnings: MetadataWarningPresentationState { get { dataset.metadataWarnings } set { dataset.metadataWarnings = newValue } }
    public var noticePresentation: NoticePresentationState { get { dataset.noticePresentation } set { dataset.noticePresentation = newValue } }
    public var activeDatasetSession: ActiveDatasetSession? { get { dataset.activeDatasetSession } set { dataset.activeDatasetSession = newValue } }
    public var tags: [DatasetTagV1] { get { dataset.tags } set { dataset.tags = newValue } }
    public var expandedTagIDs: Set<UUID> { get { dataset.expandedTagIDs } set { dataset.expandedTagIDs = newValue } }
    public var sidebarMode: SidebarMode { get { dataset.sidebarMode } set { dataset.sidebarMode = newValue } }
    public var activeTagID: UUID? { get { dataset.activeTagID } set { dataset.activeTagID = newValue } }
    public var filenameSearch: String { get { dataset.filenameSearch } set { dataset.filenameSearch = newValue } }
    public var appliedFilenameSearch: String { get { dataset.appliedFilenameSearch } set { dataset.appliedFilenameSearch = newValue } }
    public var sortMode: SortMode { get { dataset.sortMode } set { dataset.sortMode = newValue } }
    public var sortAscending: Bool { get { dataset.sortAscending } set { dataset.sortAscending = newValue } }
    public var isMetadataMutationInFlight: Bool { get { dataset.isMetadataMutationInFlight } set { dataset.isMetadataMutationInFlight = newValue } }
    public var isMetadataTransferInFlight: Bool { get { dataset.isMetadataTransferInFlight } set { dataset.isMetadataTransferInFlight = newValue } }
    public var metadataImportWorkflow: MetadataImportWorkflow? { get { dataset.metadataImportWorkflow } set { dataset.metadataImportWorkflow = newValue } }

    public var selection: SelectionState<SXMMetadata.ID> { get { selectionController.selection } set { selectionController.selection = newValue } }
    public var gridNavigationColumnCount: Int { selectionController.gridNavigationColumnCount }
    public var lastSelectionTrigger: SelectionTrigger { selectionController.lastSelectionTrigger }
    public var scrollRevealRequestID: UUID { selectionController.scrollRevealRequestID }

    public var mode: BrowserMode { get { viewer.mode } set { viewer.mode = newValue } }
    public var selectedChannel: String { get { viewer.selectedChannel } set { viewer.selectedChannel = newValue } }
    public var selectedDirection: ScanDirection { get { viewer.selectedDirection } set { viewer.selectedDirection = newValue } }
    public var selectedProcessing: ProcessingMode { get { viewer.selectedProcessing } set { viewer.selectedProcessing = newValue } }
    public var selectedPalette: PaletteName { get { viewer.selectedPalette } set { viewer.selectedPalette = newValue } }
    public var stmPreviewPalette: PaletteName { get { viewer.stmPreviewPalette } set { viewer.stmPreviewPalette = newValue } }
    public var afmPreviewPalette: PaletteName { get { viewer.afmPreviewPalette } set { viewer.afmPreviewPalette = newValue } }
    public var paletteScope: PaletteApplicationScope { get { viewer.paletteScope } set { viewer.paletteScope = newValue } }
    public var showsScreenColorbar: Bool { get { viewer.showsScreenColorbar } set { viewer.showsScreenColorbar = newValue } }
    public var showsHoverReadout: Bool { get { viewer.showsHoverReadout } set { viewer.showsHoverReadout = newValue } }
    public var invertPalette: Bool { get { viewer.invertPalette } set { viewer.invertPalette = newValue } }
    public var scalePreset: ScalePreset { get { viewer.scalePreset } set { viewer.scalePreset = newValue } }
    public var histogramBins: Int { get { viewer.histogramBins } set { viewer.histogramBins = newValue } }
    public var scaleLocked: Bool { get { viewer.scaleLocked } set { viewer.scaleLocked = newValue } }
    public var scaleMin: Double? { get { viewer.scaleMin } set { viewer.scaleMin = newValue } }
    public var scaleMax: Double? { get { viewer.scaleMax } set { viewer.scaleMax = newValue } }
    public var isScaleLockedAcrossFiles: Bool { get { viewer.isScaleLockedAcrossFiles } set { viewer.isScaleLockedAcrossFiles = newValue } }
    public var isChannelLockedAcrossFiles: Bool { get { viewer.isChannelLockedAcrossFiles } set { viewer.isChannelLockedAcrossFiles = newValue } }
    public var renderedFrame: CoordinatorRenderedFrame? { get { viewer.renderedFrame } set { viewer.renderedFrame = newValue } }
    public var selectedRenderState: SelectedRenderState<SXMMetadata.ID> { get { viewer.selectedRenderState } set { viewer.selectedRenderState = newValue } }
    public var viewerTransform: ViewerTransform { get { viewer.viewerTransform } set { viewer.viewerTransform = newValue } }
    public var renderCoordinator: RenderCoordinator { viewer.renderCoordinator }

    public var spectrumGroupsByFileID: [SXMMetadata.ID: [SpectroscopyGroup]] { get { spectroscopy.spectrumGroupsByFileID } set { spectroscopy.spectrumGroupsByFileID = newValue } }
    public var spectrumParentIDBySpectrumID: [SpectroscopyFile.ID: SXMMetadata.ID] { get { spectroscopy.spectrumParentIDBySpectrumID } set { spectroscopy.spectrumParentIDBySpectrumID = newValue } }
    public var hiddenSpectrumIDs: Set<SpectroscopyFile.ID> { get { spectroscopy.hiddenSpectrumIDs } set { spectroscopy.hiddenSpectrumIDs = newValue } }
    public var sidebarSelectedSpectrumIDs: Set<SpectroscopyFile.ID> { get { spectroscopy.sidebarSelectedSpectrumIDs } set { spectroscopy.sidebarSelectedSpectrumIDs = newValue } }
    public var unassociatedSpectrumIDs: Set<SpectroscopyFile.ID> { get { spectroscopy.unassociatedSpectrumIDs } set { spectroscopy.unassociatedSpectrumIDs = newValue } }
    public var showsGridSpectroscopyCards: Bool { get { spectroscopy.showsGridSpectroscopyCards } set { spectroscopy.showsGridSpectroscopyCards = newValue } }
    public var singleSpectroscopyState: SingleSpectroscopyState { get { spectroscopy.singleSpectroscopyState } set { spectroscopy.singleSpectroscopyState = newValue } }
    public var spectrumAxisState: SpectroscopyAxisState { get { spectroscopy.spectrumAxisState } set { spectroscopy.spectrumAxisState = newValue } }
    public var spectrumAxisRestoreIssues: [SpectrumAxisPreferenceRestoreIssue] { get { spectroscopy.spectrumAxisRestoreIssues } set { spectroscopy.spectrumAxisRestoreIssues = newValue } }
    internal var manualAssociationProjection: ManualSpectrumAssociationProjection? { get { spectroscopy.manualAssociationProjection } set { spectroscopy.manualAssociationProjection = newValue } }

    public var confirmDeletion: @MainActor ([SXMMetadata]) async -> Bool { get { tagAndDeletion.confirmDeletion } set { tagAndDeletion.confirmDeletion = newValue } }
    public var trashFile: @Sendable (URL) throws -> Void {
        get { let fn = tagAndDeletion.trashFile; return { url in _ = try fn(url) } }
        set { tagAndDeletion.trashFile = { url in try newValue(url); return nil } }
    }
    public var trashFileReturningURL: @Sendable (URL) throws -> URL? { get { tagAndDeletion.trashFile } set { tagAndDeletion.trashFile = newValue } }
    public var presentDeletionResultAlert: @MainActor ([String], [String]) -> Void { get { tagAndDeletion.presentDeletionResultAlert } set { tagAndDeletion.presentDeletionResultAlert = newValue } }

    // MARK: - Derived State

    public var selectedID: SXMMetadata.ID? { selectionController.selectedID }
    public var selectedIDs: Set<SXMMetadata.ID> { selectionController.selectedIDs }
    public var selectedFile: SXMMetadata? { selectionController.selectedFile }
    public var selectedFiles: [SXMMetadata] { selectionController.selectedFiles }
    public var selectedCount: Int { selectionController.selectedCount }
    public var selectionActionPresentation: SelectionActionPresentation<SXMMetadata.ID> { selectionController.selectionActionPresentation }
    public var selectedPositionText: String { selectionController.selectedPositionText }

    public var selectedImage: NSImage? { viewer.renderedImage(for: selectedID) }
    public var selectedStats: HistogramStats? { viewer.renderedStats(for: selectedID) }
    public var canAdjustViewerTransform: Bool { viewer.canAdjustViewerTransform(selectedID: selectedID) }
    public var canZoomViewerIn: Bool { viewer.canZoomViewerIn(selectedID: selectedID) }
    public var canZoomViewerOut: Bool { viewer.canZoomViewerOut(selectedID: selectedID) }
    public var viewerZoomLabel: String { viewer.viewerZoomLabel }
    public var selectedChannelInfo: SXMChannel? { viewer.selectedChannelInfo(for: selectedFile) }

    public var isLoading: Bool { dataset.isLoading }
    public var watchState: DatasetWatchState { dataset.watchState }
    public var isMetadataBusy: Bool { dataset.isMetadataBusy }
    public var canDeleteSelection: Bool { !selectedFiles.isEmpty && !isMetadataBusy }
    public var canModifyTags: Bool { dataset.canModifyTags }
    public var canAssociateSpectra: Bool { dataset.canAssociateSpectra }
    public var canModifySpectrumVisibility: Bool { dataset.canModifySpectrumVisibility }
    public var canModifySpectrumAxes: Bool { dataset.canModifySpectrumAxes }
    public var canExportMetadata: Bool { dataset.canExportMetadata }
    public var canImportMetadata: Bool { dataset.canImportMetadata }
    public var canOpenFolder: Bool { dataset.canOpenFolder }
    public var metadataWarning: String? { dataset.metadataWarning }
    public var shouldPresentMetadataWarning: Bool { dataset.shouldPresentMetadataWarning }
    public var metadataWarningSummary: String { dataset.metadataWarningSummary }
    public var canRetryMetadataWarning: Bool { dataset.canRetryMetadataWarning }
    public var sortedFiles: [SXMMetadata] { dataset.sortedFiles }
    public var visibleFiles: [SXMMetadata] { dataset.visibleFiles }
    public var searchResultCountText: String { dataset.searchResultCountText }

    public var presentedSpectrumAxisRestoreIssues: [SpectrumAxisPreferenceRestoreIssue] { spectroscopy.presentedSpectrumAxisRestoreIssues }
    public var visibleUnassociatedSpectra: [SpectroscopyFile] { spectroscopy.visibleUnassociatedSpectra(in: spectra, search: appliedFilenameSearch) }
    public var visibleDisplayItems: [GridDisplayItem] { spectroscopy.visibleDisplayItems(for: dataset.visibleFiles, version: dataset.visibleFilesVersion) }

    public var browserContentState: BrowserContentState<SXMMetadata.ID> {
        BrowserContentProjection.resolve(
            datasetState: datasetLoadState,
            totalFileCount: files.count,
            visibleFileCount: visibleFiles.count,
            searchIsActive: !appliedFilenameSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            isSingleMode: mode == .single,
            selectedFileID: selectedID,
            renderState: selectedRenderState,
            hasTransitionPlaceholder: viewer.hasTransitionPlaceholder
        )
    }

    // MARK: - Actions (Pure Composition Forwarders)

    public func files(forTagID tagID: UUID) -> [SXMMetadata] { dataset.files(forTagID: tagID) }
    public func visibleFiles(forTagID tagID: UUID) -> [SXMMetadata] { dataset.visibleFiles(forTagID: tagID) }
    public func openStartupFolder() { dataset.openStartupFolder() }
    public func chooseFolder() { dataset.chooseFolder() }
    public func retryCurrentFolder() { dataset.retryCurrentFolder() }
    public func refreshCurrentFolder() { dataset.refreshCurrentFolder() }
    public func openDroppedURL(_ url: URL) { dataset.openDroppedURL(url) }
    public func openExternalURL(_ url: URL) { dataset.openExternalURL(url) }
    public func openFolder(_ url: URL, selecting selectedPath: URL? = nil, preserveCurrentMode: Bool = false) { dataset.openFolder(url, selecting: selectedPath, preserveCurrentMode: preserveCurrentMode) }
    internal func prepareDatasetMetadata(for folderURL: URL, preferredDatasetID: UUID?, existingBookmark: Data?, initialWarnings: MetadataWarningCollection) async throws -> DatasetSessionController.DatasetMetadataPreparation { try await dataset.prepareDatasetMetadata(for: folderURL, preferredDatasetID: preferredDatasetID, existingBookmark: existingBookmark, initialWarnings: initialWarnings) }
    public func revealSelectedFileInFinder() { dataset.revealSelectedFileInFinder() }
    public func revealSelectedFilesInFinder() { dataset.revealSelectedFilesInFinder() }
    public func dismissNoticeBanner(id: UUID) { dataset.dismissNoticeBanner(id: id) }
    public func dismissNoticeToast(id: UUID) { dataset.dismissNoticeToast(id: id) }
    public func performNoticeAction(_ action: NoticeAction) { dataset.performNoticeAction(action) }
    public func dismissMetadataWarning() { dataset.dismissMetadataWarning() }
    public func retryMetadataWarning() { dataset.retryMetadataWarning() }
    public func showMetadataWarningDetails() { dataset.showMetadataWarningDetails() }
    public func showScanIssues() { dataset.showScanIssues() }
    public func setFilenameSearch(_ value: String) { dataset.setFilenameSearch(value) }
    public func clearFilenameSearch() { dataset.clearFilenameSearch() }
    public func requestFilenameSearchFocus() { showSidebar(); filenameSearchFocusRequestID = UUID() }
    public func requestFilenameSearchBlur() { filenameSearchBlurRequestID = UUID() }

    public func select(_ file: SXMMetadata, tagContext: UUID? = nil, trigger: SelectionTrigger = .programmatic) { selectionController.select(file, tagContext: tagContext, trigger: trigger) }
    public func select(_ file: SXMMetadata, modifiers: NSEvent.ModifierFlags, tagContext: UUID? = nil, trigger: SelectionTrigger = .pointer) { selectionController.select(file, modifiers: modifiers, tagContext: tagContext, trigger: trigger) }
    public func selectAll() { selectionController.selectAll() }
    public func jumpToFilenameSearch() { selectionController.jumpToFilenameSearch() }
    public func canStepSelection(by delta: Int) -> Bool { selectionController.canStepSelection(by: delta) }
    public func stepSelection(_ delta: Int, extendingSelection: Bool = false, trigger: SelectionTrigger = .programmatic) { selectionController.stepSelection(delta, extendingSelection: extendingSelection, trigger: trigger) }
    public func moveSelectionForArrow(_ direction: GridNavigationDirection, extendingSelection: Bool = false, isRepeat: Bool = false) { selectionController.moveSelectionForArrow(direction, extendingSelection: extendingSelection, isRepeat: isRepeat) }
    public func jumpToBoundary(start: Bool, extendingSelection: Bool = false) { selectionController.jumpToBoundary(start: start, extendingSelection: extendingSelection) }
    public func stepPage(forward: Bool, extendingSelection: Bool = false) { selectionController.stepPage(forward: forward, extendingSelection: extendingSelection) }
    public func contextFiles(containing file: SXMMetadata, tagContext: UUID? = nil) -> [SXMMetadata] { selectionController.contextFiles(containing: file, tagContext: tagContext) }
    public func setGridNavigationColumnCount(_ value: Int) { selectionController.setGridNavigationColumnCount(value) }

    public func setSidebarMode(_ mode: SidebarMode) { tagAndDeletion.setSidebarMode(mode) }
    public func addTagToSelection(_ tagID: UUID) { tagAndDeletion.addTagToSelection(tagID) }
    public func removeTagFromSelection(_ tagID: UUID) { tagAndDeletion.removeTagFromSelection(tagID) }
    public func removableTagsForSelection() -> [DatasetTagV1] { tagAndDeletion.removableTagsForSelection() }
    public func promptForNewTagForSelection() { tagAndDeletion.promptForNewTagForSelection() }
    public func toggleTag(atSlot index: Int) { tagAndDeletion.toggleTag(atSlot: index) }
    public func deleteSelectedFiles() { tagAndDeletion.deleteSelectedFiles() }
    public func deleteFilesForContext(containing file: SXMMetadata, tagContext: UUID? = nil) { tagAndDeletion.deleteFilesForContext(containing: file, tagContext: tagContext) }
    public func canDeleteFilesForContext(containing file: SXMMetadata, tagContext: UUID? = nil) -> Bool { tagAndDeletion.canDeleteFilesForContext(containing: file, tagContext: tagContext) }
    public func revealInFinderForContext(containing file: SXMMetadata, tagContext: UUID? = nil) { tagAndDeletion.revealInFinderForContext(containing: file, tagContext: tagContext) }
    public func openFilesForContext(containing file: SXMMetadata, tagContext: UUID? = nil) { requestFilenameSearchBlur(); tagAndDeletion.openFilesForContext(containing: file, tagContext: tagContext) }
    public func addTag(_ tagID: UUID, toContextContaining file: SXMMetadata, tagContext: UUID? = nil) { tagAndDeletion.addTag(tagID, toContextContaining: file, tagContext: tagContext) }
    public func removableTagsForContext(containing file: SXMMetadata, tagContext: UUID? = nil) -> [DatasetTagV1] { tagAndDeletion.removableTagsForContext(containing: file, tagContext: tagContext) }
    public func removeTag(_ tagID: UUID, fromContextContaining file: SXMMetadata, tagContext: UUID? = nil) { tagAndDeletion.removeTag(tagID, fromContextContaining: file, tagContext: tagContext) }
    public func promptForNewTag(toContextContaining file: SXMMetadata? = nil, tagContext: UUID? = nil) { tagAndDeletion.promptForNewTag(toContextContaining: file, tagContext: tagContext) }
    public func promptToRenameTag(_ tagID: UUID) { tagAndDeletion.promptToRenameTag(tagID) }
    public func renameTag(id tagID: UUID, to name: String) { tagAndDeletion.renameTag(id: tagID, to: name) }
    public func deleteTag(id tagID: UUID) { tagAndDeletion.deleteTag(id: tagID) }
    public func sortTagsByName() { tagAndDeletion.sortTagsByName() }
    public func moveTag(sourceID: UUID, toTargetID targetID: UUID) { tagAndDeletion.moveTag(sourceID: sourceID, toTargetID: targetID) }
    public func moveTag(fromDropData data: Data, typeIdentifier: String, toTargetID targetID: UUID) { tagAndDeletion.moveTag(fromDropData: data, typeIdentifier: typeIdentifier, toTargetID: targetID) }
    public func toggleTagExpansion(_ tagID: UUID) { tagAndDeletion.toggleTagExpansion(tagID) }
    public func selectTag(_ tagID: UUID) { tagAndDeletion.selectTag(tagID) }
    public func performDeleteFiles(_ targets: [SXMMetadata]) async { await tagAndDeletion.performDeleteFiles(targets) }
    internal func removeCachedData(for url: URL, clearThumbnails: Bool = true) { tagAndDeletion.removeCachedData(for: url, clearThumbnails: clearThumbnails) }

    public func exportMetadata() { metadataTransfer.exportMetadata() }
    public func importMetadata() { metadataTransfer.importMetadata() }
    public func confirmMetadataImport() { metadataTransfer.confirmMetadataImport() }
    public func dismissMetadataImport() { metadataTransfer.dismissMetadataImport() }

    public func previewPalette(for channelName: String) -> PaletteName { viewer.previewPalette(for: channelName) }
    public func setSTMPreviewPalette(_ palette: PaletteName) { viewer.setSTMPreviewPalette(palette) }
    public func applyPalette(_ palette: PaletteName, scope: PaletteApplicationScope? = nil) { viewer.applyPalette(palette, scope: scope) }
    public func setPaletteScope(_ scope: PaletteApplicationScope) { viewer.setPaletteScope(scope) }
    public func setMode(_ newMode: BrowserMode) { viewer.setMode(newMode) }
    public func controlsChanged(resetScale: Bool = false) { viewer.controlsChanged(resetScale: resetScale) }
    public func channelChanged() { viewer.channelChanged() }
    public func setFullScale() { viewer.setFullScale() }
    public func setPercentileScale() { viewer.setPercentileScale() }
    public func setSigmaScale(_ sigma: Double = 2.5) { viewer.setSigmaScale(sigma) }
    public func applyScalePreset(_ preset: ScalePreset) { viewer.applyScalePreset(preset) }
    public func updateScale(min: Double, max: Double) { viewer.updateScale(min: min, max: max) }
    public func toggleScaleLockAcrossFiles() { viewer.toggleScaleLockAcrossFiles() }
    public func toggleChannelLockAcrossFiles() { viewer.toggleChannelLockAcrossFiles() }
    public func retrySelectedRender() { viewer.retrySelectedRender() }
    public func thumbnail(for file: SXMMetadata, usingSelection: Bool = false) async -> NSImage? { await viewer.thumbnail(for: file, usingSelection: usingSelection) }
    public func frequencyShiftBoundsKey(for file: SXMMetadata, channel: String, direction: ScanDirection) -> FrequencyShiftBoundsKey? { viewer.frequencyShiftBoundsKey(for: file, channel: channel, direction: direction) }
    public func cachedFrequencyShiftBounds(for key: FrequencyShiftBoundsKey) -> FrequencyShiftBounds? { viewer.cachedFrequencyShiftBounds(for: key) }
    public func loadFrequencyShiftBounds(for file: SXMMetadata, key: FrequencyShiftBoundsKey) async -> FrequencyShiftBounds? { await viewer.loadFrequencyShiftBounds(for: file, key: key) }
    public func exportPNG() { viewer.exportPNG() }
    @discardableResult
    public func copySelectedImageToPasteboard(pasteboard: NSPasteboard = .general) -> Bool {
        viewer.copySelectedImageToPasteboard(pasteboard: pasteboard)
    }
    @discardableResult
    public func toggleQuickLookPreview() -> Bool { QuickLookCoordinator.shared.togglePreview(for: self) }
    public func refreshQuickLookIfVisible() { QuickLookCoordinator.shared.refreshIfVisible(for: self) }
    public func reconcileViewerGeometry(imageSize: CGSize, viewportSize: CGSize) { viewer.reconcileViewerGeometry(imageSize: imageSize, viewportSize: viewportSize, defersViewportGeometry: defersViewportGeometry) }
    public func fitViewer() { viewer.fitViewer() }
    public func showViewerActualSize() { viewer.showViewerActualSize() }
    public func setViewerScale(_ scale: Double) { viewer.setViewerScale(scale) }
    public func zoomViewerIn() { viewer.zoomViewerIn() }
    public func zoomViewerOut() { viewer.zoomViewerOut() }
    public func zoomViewer(by factor: Double, around anchor: ViewerPoint? = nil) { viewer.zoomViewer(by: factor, around: anchor) }
    public func toggleViewerFitOrActualSize(around anchor: ViewerPoint? = nil) { viewer.toggleViewerFitOrActualSize(around: anchor) }
    public func commitViewerTransform(_ proposed: ViewerTransform) { viewer.commitViewerTransform(proposed) }

    public func toggleGridSpectroscopyCards() { spectroscopy.toggleGridSpectroscopyCards() }
    public func setGridSpectroscopyCardsVisible(_ value: Bool) { spectroscopy.setGridSpectroscopyCardsVisible(value) }
    public func setSingleSpectroscopyDrawerExpanded(_ value: Bool) { spectroscopy.setSingleSpectroscopyDrawerExpanded(value) }
    public func setSingleSpectroscopyDrawerHeight(_ value: CGFloat) { spectroscopy.setSingleSpectroscopyDrawerHeight(value) }
    public func activateSingleSpectroscopyGroup(_ id: String?) { spectroscopy.activateSingleSpectroscopyGroup(id) }
    public func focusSingleSpectrum(_ spectrum: SpectroscopyFile) { spectroscopy.focusSingleSpectrum(spectrum) }
    public func spectrumGroups(for file: SXMMetadata) -> [SpectroscopyGroup] { spectroscopy.spectrumGroups(for: file) }
    public func presentedSpectrumGroups(for file: SXMMetadata) -> [PresentedSpectroscopyGroup] { spectroscopy.presentedSpectrumGroups(for: file) }
    public func ensureCurvesLoaded(for group: SpectroscopyGroup) async { await spectroscopy.ensureCurvesLoaded(for: group) }
    public func resolvedSpectroscopyGroup(_ group: SpectroscopyGroup) -> SpectroscopyGroup { spectroscopy.resolvedSpectroscopyGroup(group) }
    internal func resolvedPlotContext(for presentation: PresentedSpectroscopyGroup) -> SpectroscopyController.ResolvedPlotContext { spectroscopy.resolvedPlotContext(for: presentation) }
    internal func curveErrorMessage(for spectrum: SpectroscopyFile) -> String? { spectroscopy.curveErrorMessage(for: spectrum) }
    public func spectrumXAxis(for group: SpectroscopyGroup) -> String { spectroscopy.spectrumXAxis(for: group) }
    public func spectrumYAxis(for group: SpectroscopyGroup) -> String { spectroscopy.spectrumYAxis(for: group) }
    public func setSpectrumXAxis(_ column: String, for group: SpectroscopyGroup) { spectroscopy.setSpectrumXAxis(column, for: group) }
    public func setSpectrumYAxis(_ column: String, for group: SpectroscopyGroup) { spectroscopy.setSpectrumYAxis(column, for: group) }
    public func spectra(for file: SXMMetadata) -> [SpectroscopyFile] { spectroscopy.spectra(for: file) }
    public func spectraForMarkers(on file: SXMMetadata) -> [SpectroscopyFile] { spectroscopy.spectraForMarkers(on: file) }
    public func isSpectrumVisible(_ spectrum: SpectroscopyFile) -> Bool { spectroscopy.isSpectrumVisible(spectrum) }
    public func setSpectrum(_ spectrum: SpectroscopyFile, visible: Bool) { spectroscopy.setSpectrum(spectrum, visible: visible) }
    public func selectSpectrumRow(_ spectrum: SpectroscopyFile, modifiers: NSEvent.ModifierFlags, tagContext: UUID? = nil) { spectroscopy.selectSpectrumRow(spectrum, modifiers: modifiers, tagContext: tagContext) }
    public func dragToken(for spectrum: SpectroscopyFile) -> String { spectroscopy.dragToken(for: spectrum) }
    public func associateSpectra(fromDragToken token: String, to file: SXMMetadata, tagContext: UUID? = nil) -> Bool { spectroscopy.associateSpectra(fromDragToken: token, to: file, tagContext: tagContext) }
    public func manualAssociationResolution(for spectrum: SpectroscopyFile) -> ManualSpectrumAssociationResolution { spectroscopy.manualAssociationResolution(for: spectrum) }
    public func resetManualSpectrumAssociations(for targets: [SpectroscopyFile]) { spectroscopy.resetManualSpectrumAssociations(for: targets) }
    public func normalizedMarkerPosition(for spectrum: SpectroscopyFile, on file: SXMMetadata) -> CGPoint? { spectroscopy.normalizedMarkerPosition(for: spectrum, on: file) }
    internal func applySpectrumAssociations(_ result: SpectroscopyAssociationResult) { spectroscopy.applySpectrumAssociations(result) }
    internal func rebuildSpectrumGroups() { spectroscopy.rebuildSpectrumGroups() }

    // MARK: - Window Host, Text Focus Guards & Menu State

    public var hasActiveTextInputFocus: Bool {
        if isTextInputFocused || Self.isTextInputResponder(hostWindow?.firstResponder) {
            return true
        }
        return hostWindow == nil && Self.isTextInputResponder(NSApp?.keyWindow?.firstResponder)
    }

    public static func isTextInputResponder(_ responder: NSResponder?) -> Bool {
        if responder is NSText { return true }
        if let textField = responder as? NSTextField, textField.isEditable { return true }
        return false
    }

    public func bindHostWindow(_ window: NSWindow?) {
        if let previous = hostWindow, previous !== window {
            previous.undoManager?.removeAllActions()
        }
        hostWindow = window
        dataset.hostWindow = window
        if window != nil {
            tagAndDeletion.clearAutoInstalledHeadlessUndoHookIfNeeded()
        }
        updateFirstResponder(window?.firstResponder)
    }

    public func updateFirstResponder(_ responder: NSResponder?) {
        let focused = Self.isTextInputResponder(responder)
        if isTextInputFocused != focused { isTextInputFocused = focused }
    }

    public func matchesHostWindowNotification(_ notification: Notification) -> Bool {
        guard let hostWindow else { return true }
        return (notification.object as AnyObject?) === hostWindow
    }

    public func deleteSelectedFilesFromCommand() {
        guard !hasActiveTextInputFocus else { return }
        deleteSelectedFiles()
    }

    @discardableResult
    public func copySelectedImageFromCommand() -> Bool {
        guard !hasActiveTextInputFocus else { return false }
        return copySelectedImageToPasteboard()
    }

    public func toggleTagFromCommand(atSlot index: Int) {
        guard !hasActiveTextInputFocus else { return }
        toggleTag(atSlot: index)
    }

    public func tearDownWindowResources() {
        QuickLookCoordinator.shared.tearDownIfActive(for: self)
        dataset.tearDown()
        viewer.tearDown()
        thumbnails.cancelAll()
        curvePipeline.cancelAll()
        spectroscopy.clearAllDragPayloads()
        hostWindow = nil
        isTextInputFocused = false
    }

    public func updatePaneVisibility(sidebar: Bool, inspector: Bool) {
        if actualSidebarVisible != sidebar { actualSidebarVisible = sidebar }
        if actualInspectorVisible != inspector { actualInspectorVisible = inspector }
    }

    public func setSplitLayoutInteracting(_ interacting: Bool) {
        guard splitLayoutInteracting != interacting else { return }
        splitLayoutInteracting = interacting
        flushDeferredViewportGeometry()
    }

    public func setViewportResizing(_ resizing: Bool) {
        guard viewportResizing != resizing else { return }
        viewportResizing = resizing
        flushDeferredViewportGeometry()
    }

    private func flushDeferredViewportGeometry() {
        guard !defersViewportGeometry else { return }
        if let pending = viewer.pendingViewerGeometry {
            viewer.pendingViewerGeometry = nil
            reconcileViewerGeometry(imageSize: pending.imageSize, viewportSize: pending.viewportSize)
        }
        selectionController.flushPendingGridNavigationColumnCount()
    }

    public func toggleSidebar() { isSidebarVisible = !actualSidebarVisible; sidebarVisibilityRequestID = UUID() }
    public func showSidebar() { isSidebarVisible = true; sidebarVisibilityRequestID = UUID() }
    public func toggleInspector() { isInspectorVisible = !actualInspectorVisible; inspectorVisibilityRequestID = UUID() }

    public func resetLayout() {
        sidebarVisibilityRequestID = nil
        inspectorVisibilityRequestID = nil
        isSidebarVisible = true
        isInspectorVisible = true
        sidebarWidth = Self.defaultSidebarWidth
        inspectorWidth = Self.defaultInspectorWidth
        setSingleSpectroscopyDrawerExpanded(true)
        setSingleSpectroscopyDrawerHeight(CGFloat(SingleSpectroscopyState.defaultHeight))
        saveLayoutWidths()
    }

    public func saveLayoutWidths() {
        UserDefaults.standard.set(Double(sidebarWidth), forKey: BrowserDefaults.sidebarWidth)
        UserDefaults.standard.set(Double(inspectorWidth), forKey: BrowserDefaults.inspectorWidth)
    }

    private func syncMenuCommandState() {
        let primaryID = selectionController.selection.primaryID
        let hasSelectionIDs = !selectionController.selection.selectedIDs.isEmpty
        var next = MenuCommandState()
        next.canOpenFolder = dataset.canOpenFolder
        next.hasSelection = hasSelectionIDs && selectionController.selectedCount > 0
        next.hasSelectedImage = viewer.mode == .single && viewer.renderedImage(for: primaryID) != nil
        next.canExportMetadata = dataset.canExportMetadata
        next.canImportMetadata = dataset.canImportMetadata
        next.canDeleteSelection = next.hasSelection && !dataset.isMetadataBusy
        next.mode = viewer.mode
        next.canStepBackward = primaryID != nil && selectionController.canStepSelection(by: -1)
        next.canStepForward = primaryID != nil && selectionController.canStepSelection(by: 1)
        next.canAdjustViewerTransform = viewer.canAdjustViewerTransform(selectedID: primaryID)
        next.canZoomViewerIn = viewer.canZoomViewerIn(selectedID: primaryID)
        next.canZoomViewerOut = viewer.canZoomViewerOut(selectedID: primaryID)
        next.showsGridSpectroscopyCards = spectroscopy.showsGridSpectroscopyCards
        next.hasSpectra = !dataset.spectra.isEmpty
        next.actualSidebarVisible = actualSidebarVisible
        next.actualInspectorVisible = actualInspectorVisible
        next.isScaleLockedAcrossFiles = viewer.isScaleLockedAcrossFiles
        next.isChannelLockedAcrossFiles = viewer.isChannelLockedAcrossFiles
        guard menuCommandState != next else { return }
        menuCommandState = next
    }
}
