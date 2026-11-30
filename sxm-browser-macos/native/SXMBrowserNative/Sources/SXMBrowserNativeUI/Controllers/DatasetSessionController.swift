import AppKit
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

@Observable
@MainActor
public final class DatasetSessionController {
    internal struct DatasetMetadataPreparation {
        let record: DatasetRecordV1?
        let warnings: MetadataWarningCollection
    }

    private static let recentFoldersDefaultsKey = "native.recentFolders"
    public static let maxRecentFolders = 10

    private enum TaskKey {
        static let startup = "startup"
        static let scan = "scan"
        static let reconcile = "reconcile"
        static let metadataMutation = "metadataMutation"
        static let filenameSearch = "filenameSearch"
        static let toastDismiss = "toastDismiss"
    }

    internal static let metadataUnavailableForTagChangesMessage =
        "Tag metadata is unavailable for this folder. Reopen the folder to retry."
    internal static let metadataUnavailableForSpectrumChangesMessage =
        "Spectrum association metadata is unavailable for this folder. "
        + "Reopen the folder to retry."
    internal static let metadataUnavailableForSpectrumVisibilityMessage =
        "Spectrum visibility metadata is unavailable for this folder. "
        + "Reopen the folder to retry."
    internal static let metadataUnavailableForSpectrumAxesMessage =
        "Spectrum axis metadata is unavailable for this folder. "
        + "Reopen the folder to retry."

    private struct SortedFilesCache {
        let inventoryRevision: UInt64
        let sortMode: SortMode
        let sortAscending: Bool
        let result: [SXMMetadata]
    }

    private struct TagFilesCacheKey: Equatable {
        let inventoryRevision: UInt64
        let sessionRevision: UInt64
        let tagsRevision: UInt64
        let sortMode: SortMode
        let sortAscending: Bool
    }

    private struct TagFilesCacheEntry {
        let key: TagFilesCacheKey
        let result: [SXMMetadata]
    }

    private struct SearchScopedFilesCacheKey: Equatable {
        let inventoryRevision: UInt64
        let sessionRevision: UInt64
        let tagsRevision: UInt64
        let sortMode: SortMode
        let sortAscending: Bool
        let sidebarMode: SidebarMode
        let activeTagID: UUID?
    }

    private struct SearchScopedFilesCache {
        let key: SearchScopedFilesCacheKey
        let result: [SXMMetadata]
    }

    private struct VisibleFilesCacheKey: Equatable {
        let scopedKey: SearchScopedFilesCacheKey
        let search: String
        let associationRevision: UInt64?
    }

    private struct VisibleFilesCache {
        let key: VisibleFilesCacheKey
        let result: [SXMMetadata]
    }

    public var folder: URL?
    public var files: [SXMMetadata] = [] {
        didSet {
            inventoryRevision &+= 1
            invalidateAllDerivedCaches()
            onMenuStateInvalidated?()
        }
    }
    public var spectra: [SpectroscopyFile] = [] {
        didSet {
            onMenuStateInvalidated?()
        }
    }
    public var scanIssues: [ScanIssue] = []

    public var sidebarMode: SidebarMode = .all {
        didSet {
            invalidateSearchScopedCaches()
        }
    }
    public var activeTagID: UUID? {
        didSet {
            invalidateSearchScopedCaches()
        }
    }
    public var filenameSearch = ""
    public var appliedFilenameSearch = "" {
        didSet {
            cachedVisibleFiles = nil
        }
    }
    public var sortMode: SortMode {
        didSet {
            userDefaults.set(sortMode.rawValue, forKey: BrowserDefaults.sortMode)
            invalidateAllDerivedCaches()
        }
    }
    public var sortAscending: Bool {
        didSet {
            userDefaults.set(sortAscending, forKey: BrowserDefaults.sortAscending)
            invalidateAllDerivedCaches()
        }
    }

    public var datasetLoadState: DatasetLoadState = .idle {
        didSet {
            onMenuStateInvalidated?()
        }
    }
    public internal(set) var watchState: DatasetWatchState = .idle

    @ObservationIgnored private var _status = "Choose a folder with .sxm files."
    public var status: String {
        get {
            access(keyPath: \.status)
            return _status
        }
        set {
            guard _status != newValue else { return }
            withMutation(keyPath: \.status) {
                _status = newValue
            }
        }
    }

    public var metadataWarnings = MetadataWarningPresentationState()
    public var noticePresentation = NoticePresentationState()
    public var corruptMetadataBackupURL: URL?
    public var activeDatasetSession: ActiveDatasetSession? {
        didSet {
            sessionRevision &+= 1
            invalidateTagScopedCaches()
            onMenuStateInvalidated?()
        }
    }
    public var tags: [DatasetTagV1] = [] {
        didSet {
            tagsRevision &+= 1
            invalidateTagScopedCaches()
        }
    }
    public var expandedTagIDs: Set<UUID> = []
    public var isMetadataMutationInFlight = false {
        didSet {
            onMenuStateInvalidated?()
            if !isMetadataMutationInFlight {
                flushDeferredReconciliationIfNeeded()
            }
        }
    }
    public var isMetadataTransferInFlight = false {
        didSet {
            onMenuStateInvalidated?()
            if !isMetadataTransferInFlight {
                flushDeferredReconciliationIfNeeded()
            }
        }
    }
    public var isDeletingFiles = false {
        didSet {
            onMenuStateInvalidated?()
            if !isDeletingFiles {
                flushDeferredReconciliationIfNeeded()
            }
        }
    }
    public internal(set) var isReconciling = false {
        didSet {
            onMenuStateInvalidated?()
        }
    }
    public var metadataImportWorkflow: MetadataImportWorkflow? {
        didSet {
            onMenuStateInvalidated?()
            if metadataImportWorkflow == nil {
                flushDeferredReconciliationIfNeeded()
            }
        }
    }

    @ObservationIgnored internal var currentSessionID: UUID?
    @ObservationIgnored internal var datasetSessionGate = DatasetSessionGate()
    @ObservationIgnored internal var datasetInventoryRevisionID: UUID?
    @ObservationIgnored internal var renderFailureNoticeID: UUID?
    @ObservationIgnored public private(set) var inventoryRevision: UInt64 = 0
    @ObservationIgnored public private(set) var sessionRevision: UInt64 = 0
    @ObservationIgnored public private(set) var tagsRevision: UInt64 = 0
    @ObservationIgnored public private(set) var visibleFilesVersion: UInt64 = 0

    @ObservationIgnored public private(set) var sortedFilesComputeCount = 0
    @ObservationIgnored public private(set) var visibleFilesComputeCount = 0

    @ObservationIgnored private var cachedSortedFiles: SortedFilesCache?
    @ObservationIgnored private var cachedFilesByTag: [UUID: TagFilesCacheEntry] = [:]
    @ObservationIgnored private var cachedSearchScopedFiles: SearchScopedFilesCache?
    @ObservationIgnored private var cachedVisibleFiles: VisibleFilesCache?

    @ObservationIgnored internal let parser = SXMParser()
    @ObservationIgnored internal let spectroscopyParser = SpectroscopyParser()
    @ObservationIgnored internal let metadataStore: DatasetMetadataStore
    @ObservationIgnored internal let legacyTagMigrator: LegacyTagMigrator
    @ObservationIgnored internal let folderBookmarker: any FolderBookmarking
    @ObservationIgnored internal let persistsLastFolder: Bool
    @ObservationIgnored internal let userDefaults: UserDefaults

    @ObservationIgnored private let trackedTasks = TrackedTaskBag()
    @ObservationIgnored internal var startupTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(startupTask, forKey: TaskKey.startup)
        }
    }
    @ObservationIgnored internal var startupRequestID: UUID?
    @ObservationIgnored internal var scanTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(scanTask, forKey: TaskKey.scan)
        }
    }
    @ObservationIgnored internal var reconcileTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(reconcileTask, forKey: TaskKey.reconcile)
        }
    }
    @ObservationIgnored private var reconcileTaskID: UUID?
    @ObservationIgnored internal var hasDeferredReconciliation = false
    @ObservationIgnored private var deferredReconciliationFromWatcher = true
    @ObservationIgnored internal var suppressedWatcherPaths: Set<String> = []
    @ObservationIgnored private var suppressionTokensByKey: [String: UUID] = [:]
    @ObservationIgnored private var knownFileSizesByKey: [String: UInt64] = [:]
    @ObservationIgnored public let folderWatcher: DatasetFolderWatcher
    @ObservationIgnored internal var metadataMutationTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(metadataMutationTask, forKey: TaskKey.metadataMutation)
        }
    }
    @ObservationIgnored internal var metadataMutationID: UUID?
    @ObservationIgnored internal var filenameSearchTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(filenameSearchTask, forKey: TaskKey.filenameSearch)
        }
    }
    @ObservationIgnored internal var filenameSearchRequestGate = FilenameSearchRequestGate()
    @ObservationIgnored internal var toastDismissTask: Task<Void, Never>? {
        didSet {
            trackedTasks.set(toastDismissTask, forKey: TaskKey.toastDismiss)
        }
    }
    @ObservationIgnored internal var securityScopedFolderURL: URL?
    @ObservationIgnored public weak var hostWindow: NSWindow?
    @ObservationIgnored public var onUndoLastDeletionRequested: (() -> Void)?
    @ObservationIgnored public internal(set) var didReceiveExplicitOpenURL = false
    @ObservationIgnored public internal(set) var didReceiveExplicitFileOpen = false
    public private(set) var recentFolderURLs: [URL] = []

    @ObservationIgnored internal var associatedSpectraProvider: ((SXMMetadata) -> [SpectroscopyFile])?
    @ObservationIgnored internal var associatedDATFilenamesProvider: ((SXMMetadata) -> [String])?
    @ObservationIgnored internal var associationRevisionProvider: (() -> UInt64)?
    @ObservationIgnored internal var onMenuStateInvalidated: (() -> Void)?

    @ObservationIgnored internal weak var selection: SelectionController?
    @ObservationIgnored internal weak var viewer: ImageViewerController?
    @ObservationIgnored internal weak var spectroscopy: SpectroscopyController?
    @ObservationIgnored internal weak var thumbnails: ThumbnailPipeline?
    @ObservationIgnored internal weak var curvePipeline: SpectroscopyCurvePipeline?
    @ObservationIgnored internal weak var metadataTransfer: DatasetMetadataTransferController?
    @ObservationIgnored internal weak var tagAndDeletion: TagAndDeletionController?

    public init(
        metadataStore: DatasetMetadataStore = DatasetMetadataStore(),
        legacyTagMigrator: LegacyTagMigrator? = nil,
        folderBookmarker: any FolderBookmarking = MacOSFolderBookmarker(),
        persistsLastFolder: Bool = true,
        userDefaults: UserDefaults = .standard,
        watcherProbeInterval: Duration = DatasetFolderWatcher.defaultProbeInterval,
        watcherRequiredStableProbes: Int = DatasetFolderWatcher.defaultRequiredStableProbes
    ) {
        self.metadataStore = metadataStore
        self.legacyTagMigrator = legacyTagMigrator ?? LegacyTagMigrator(metadataStore: metadataStore)
        self.folderBookmarker = folderBookmarker
        self.persistsLastFolder = persistsLastFolder
        self.userDefaults = userDefaults
        self.sortMode = BrowserDefaults.loadSortMode(from: userDefaults)
        self.sortAscending = BrowserDefaults.loadBool(
            BrowserDefaults.sortAscending,
            fallback: false,
            from: userDefaults
        )
        self.recentFolderURLs = Self.loadRecentFolders(from: userDefaults)
        self.folderWatcher = DatasetFolderWatcher(
            probeInterval: watcherProbeInterval,
            requiredStableProbes: watcherRequiredStableProbes
        )
        configureFolderWatcher()
    }

    deinit {
        trackedTasks.cancelAll()
    }

    // MARK: - Capabilities & Status

    public var isLoading: Bool {
        datasetLoadState.isLoading
    }

    public var isMetadataBusy: Bool {
        isLoading
            || isMetadataMutationInFlight
            || isMetadataTransferInFlight
            || metadataImportWorkflow != nil
            || isDeletingFiles
            || isReconciling
            || reconcileTask != nil
    }

    private var hasBlockingMetadataActivityForReconcile: Bool {
        isMetadataMutationInFlight
            || isDeletingFiles
            || tagAndDeletion?.activeDeleteOperationID != nil
            || isMetadataTransferInFlight
            || metadataImportWorkflow != nil
    }

    public var canModifyTags: Bool {
        activeDatasetSession != nil && !isMetadataBusy
    }

    public var canAssociateSpectra: Bool {
        activeDatasetSession != nil && !isMetadataBusy
    }

    public var canModifySpectrumVisibility: Bool {
        activeDatasetSession != nil && !isMetadataBusy
    }

    public var canModifySpectrumAxes: Bool {
        activeDatasetSession != nil && !isMetadataBusy
    }

    public var canExportMetadata: Bool {
        activeDatasetSession != nil && !isMetadataBusy
    }

    public var canImportMetadata: Bool {
        activeDatasetSession != nil && !isMetadataBusy
    }

    public var canOpenFolder: Bool {
        guard let workflow = metadataImportWorkflow else {
            return true
        }
        if case .applying = workflow.phase {
            return false
        }
        return true
    }

    public var metadataWarning: String? {
        metadataWarnings.collection.isEmpty
            ? nil
            : metadataWarnings.collection.detailText
    }

    public var shouldPresentMetadataWarning: Bool {
        metadataWarnings.isPresented
    }

    public var metadataWarningSummary: String {
        let collection = metadataWarnings.collection
        guard collection.count > 1 else {
            return collection.messages.first ?? ""
        }
        return "\(collection.count) metadata issues require attention."
    }

    public var canRetryMetadataWarning: Bool {
        folder != nil
            && !isLoading
            && !isMetadataMutationInFlight
            && !isMetadataTransferInFlight
            && !isDeletingFiles
            && canOpenFolder
    }

    // MARK: - Derived Sorted & Filtered Lists

    public var sortedFiles: [SXMMetadata] {
        let currentFiles = self.files
        let currentSortMode = self.sortMode
        let currentSortAscending = self.sortAscending
        let revision = self.inventoryRevision

        if let cached = cachedSortedFiles,
           cached.inventoryRevision == revision,
           cached.sortMode == currentSortMode,
           cached.sortAscending == currentSortAscending {
            return cached.result
        }

        sortedFilesComputeCount += 1
        let criterion = currentSortMode.sortCriterion
        let ascending = currentSortAscending
        // Decorate-sort-undecorate precomputes standardized paths once in O(N)
        // so the sort comparator makes zero filesystem standardization calls.
        let decorated: [(file: SXMMetadata, sortKey: FileSortValue)] = currentFiles.map { file in
            (
                file: file,
                sortKey: FileSortValue(
                    identity: file.path.standardizedFileURL.path,
                    filename: file.filename,
                    modifiedTime: file.modifiedTime,
                    recordedTime: file.recordedTime
                )
            )
        }
        let computed = decorated.sorted { lhs, rhs in
            FileSortComparator.orderedBefore(
                lhs.sortKey,
                rhs.sortKey,
                criterion: criterion,
                ascending: ascending
            )
        }
        .map(\.file)
        cachedSortedFiles = SortedFilesCache(
            inventoryRevision: revision,
            sortMode: currentSortMode,
            sortAscending: currentSortAscending,
            result: computed
        )
        return computed
    }

    public func files(forTagID tagID: UUID) -> [SXMMetadata] {
        let session = self.activeDatasetSession
        let currentTags = self.tags
        let sorted = self.sortedFiles
        let key = TagFilesCacheKey(
            inventoryRevision: inventoryRevision,
            sessionRevision: sessionRevision,
            tagsRevision: tagsRevision,
            sortMode: sortMode,
            sortAscending: sortAscending
        )

        if let cached = cachedFilesByTag[tagID], cached.key == key {
            return cached.result
        }

        let computed: [SXMMetadata]
        if let session, let tag = currentTags.first(where: { $0.id == tagID }) {
            let taggedPaths = Set(tag.sxmPaths)
            computed = sorted.filter { file in
                guard let path = session.pathIndex.sxmPath(for: file.id) else {
                    return false
                }
                return taggedPaths.contains(path)
            }
        } else {
            computed = []
        }

        cachedFilesByTag[tagID] = TagFilesCacheEntry(key: key, result: computed)
        return computed
    }

    public func visibleFiles(forTagID tagID: UUID) -> [SXMMetadata] {
        filesMatchingSearch(in: files(forTagID: tagID), query: appliedFilenameSearch)
    }

    private var searchScopedFiles: [SXMMetadata] {
        let mode = self.sidebarMode
        let tagID = self.activeTagID
        let currentTags = self.tags
        let sorted = self.sortedFiles

        let key = SearchScopedFilesCacheKey(
            inventoryRevision: inventoryRevision,
            sessionRevision: sessionRevision,
            tagsRevision: tagsRevision,
            sortMode: sortMode,
            sortAscending: sortAscending,
            sidebarMode: mode,
            activeTagID: tagID
        )
        if let cached = cachedSearchScopedFiles, cached.key == key {
            return cached.result
        }

        let computed: [SXMMetadata]
        switch mode {
        case .all:
            computed = sorted
        case .tag:
            if let tagID, currentTags.contains(where: { $0.id == tagID }) {
                computed = files(forTagID: tagID)
            } else {
                computed = []
            }
        }
        cachedSearchScopedFiles = SearchScopedFilesCache(key: key, result: computed)
        return computed
    }

    public var visibleFiles: [SXMMetadata] {
        let scoped = searchScopedFiles
        let search = self.appliedFilenameSearch
        let trimmed = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let assocRevision: UInt64? = trimmed.isEmpty ? nil : associationRevisionProvider?()

        let scopedKey = SearchScopedFilesCacheKey(
            inventoryRevision: inventoryRevision,
            sessionRevision: sessionRevision,
            tagsRevision: tagsRevision,
            sortMode: sortMode,
            sortAscending: sortAscending,
            sidebarMode: sidebarMode,
            activeTagID: activeTagID
        )
        let key = VisibleFilesCacheKey(
            scopedKey: scopedKey,
            search: search,
            associationRevision: assocRevision
        )
        if let cached = cachedVisibleFiles, cached.key == key {
            return cached.result
        }

        visibleFilesComputeCount += 1
        let computed = filesMatchingSearch(in: scoped, query: search)
        visibleFilesVersion &+= 1
        cachedVisibleFiles = VisibleFilesCache(key: key, result: computed)
        return computed
    }

    public var searchResultCountText: String {
        let scopedCount = searchScopedFiles.count
        let hasQuery = !appliedFilenameSearch.trimmingCharacters(
            in: .whitespacesAndNewlines
        ).isEmpty
        guard hasQuery else {
            return "\(scopedCount)"
        }
        return "\(visibleFiles.count) / \(scopedCount)"
    }

    private func filesMatchingSearch(
        in candidates: [SXMMetadata],
        query: String
    ) -> [SXMMetadata] {
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return candidates
        }
        let projection = FilenameSearchProjection(
            query: query,
            candidates: candidates.map { file in
                let datFilenames: [String]
                if let associatedDATFilenamesProvider {
                    datFilenames = associatedDATFilenamesProvider(file)
                } else if let associatedSpectraProvider {
                    datFilenames = associatedSpectraProvider(file).map(\.filename)
                } else {
                    datFilenames = []
                }
                return FilenameSearchCandidate(
                    id: file.id,
                    sxmFilename: file.filename,
                    associatedDATFilenames: datFilenames
                )
            }
        )
        let matchingIDs = Set(projection.matchingIDs)
        return candidates.filter { matchingIDs.contains($0.id) }
    }

    private func invalidateAllDerivedCaches() {
        cachedSortedFiles = nil
        invalidateTagScopedCaches()
    }

    private func invalidateTagScopedCaches() {
        cachedFilesByTag.removeAll()
        invalidateSearchScopedCaches()
    }

    private func invalidateSearchScopedCaches() {
        cachedSearchScopedFiles = nil
        cachedVisibleFiles = nil
    }

    // MARK: - Search Controls

    public func setFilenameSearch(_ value: String) {
        guard filenameSearch != value else { return }
        filenameSearch = value
        filenameSearchTask?.cancel()
        filenameSearchTask = nil

        let request = filenameSearchRequestGate.begin(query: value)
        if value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            applyFilenameSearch(request)
            return
        }

        filenameSearchTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(100))
            } catch {
                return
            }
            guard let self else { return }
            self.applyFilenameSearch(request)
        }
    }

    public func clearFilenameSearch() {
        filenameSearchTask?.cancel()
        filenameSearchTask = nil
        filenameSearchRequestGate.cancel()
        filenameSearch = ""
        setAppliedFilenameSearch("")
    }

    internal func commitFilenameSearch() {
        filenameSearchTask?.cancel()
        filenameSearchTask = nil
        let request = filenameSearchRequestGate.begin(query: filenameSearch)
        applyFilenameSearch(request)
    }

    internal func applyFilenameSearch(_ request: FilenameSearchRequest) {
        guard filenameSearchRequestGate.accepts(request) else { return }
        filenameSearchTask = nil
        setAppliedFilenameSearch(request.query)
    }

    internal func setAppliedFilenameSearch(_ value: String) {
        guard appliedFilenameSearch != value else { return }
        appliedFilenameSearch = value
        selection?.ensureSelectionIsVisible(fallbackToFirst: false, trigger: .programmatic)
    }

    // MARK: - Notices, Warnings, & Toasts (S-08)

    @discardableResult
    public func presentBanner(
        title: String,
        message: String,
        severity: NoticeSeverity,
        actions: [NoticeAction] = []
    ) -> UUID {
        let notice = UserNotice(
            title: title,
            message: message,
            severity: severity,
            actions: actions
        )
        var next = noticePresentation
        next.presentBanner(notice)
        noticePresentation = next
        return notice.id
    }

    public func presentToast(
        title: String,
        message: String,
        severity: NoticeSeverity = .success,
        actions: [NoticeAction] = []
    ) {
        toastDismissTask?.cancel()
        let notice = UserNotice(
            title: title,
            message: message,
            severity: severity,
            actions: actions
        )
        var next = noticePresentation
        next.presentToast(notice)
        noticePresentation = next

        toastDismissTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard let self else { return }
            var current = self.noticePresentation
            guard current.dismissToast(id: notice.id) else { return }
            self.noticePresentation = current
            self.toastDismissTask = nil
        }
    }

    internal func reportValidationRejection(
        title: String,
        message: String,
        severity: NoticeSeverity = .warning
    ) {
        status = message
        presentToast(
            title: title,
            message: message,
            severity: severity
        )
    }

    public func dismissNoticeBanner(id: UUID) {
        var next = noticePresentation
        guard next.dismissBanner(id: id) else { return }
        noticePresentation = next
        if renderFailureNoticeID == id {
            renderFailureNoticeID = nil
        }
    }

    public func dismissNoticeToast(id: UUID) {
        var next = noticePresentation
        guard next.dismissToast(id: id) else { return }
        noticePresentation = next
        toastDismissTask?.cancel()
        toastDismissTask = nil
    }

    public func performNoticeAction(_ action: NoticeAction) {
        switch action {
        case .retryFolder:
            retryCurrentFolder()
        case .retryRender:
            viewer?.retrySelectedRender()
        case .showInFinder:
            revealSelectedFileInFinder()
        case .showScanIssues:
            showScanIssues()
        case .showMetadataDetails:
            showMetadataWarningDetails()
        case .revealCorruptBackup:
            revealCorruptMetadataBackupInFinder()
        case .undoLastDeletion:
            if let onUndoLastDeletionRequested {
                onUndoLastDeletionRequested()
            } else if let windowUndo = hostWindow?.undoManager {
                windowUndo.undo()
            } else {
                tagAndDeletion?.activeUndoManager?.undo()
            }
        }
    }

    public func dismissMetadataWarning() {
        var next = metadataWarnings
        next.dismiss()
        metadataWarnings = next
    }

    public func retryMetadataWarning() {
        guard canRetryMetadataWarning, let folderURL = folder else {
            reportValidationRejection(
                title: "Retry unavailable",
                message: "Wait for the current operation to finish before retrying metadata setup.",
                severity: .warning
            )
            return
        }
        let selectedPath = selection?.selectedFile?.path
        status = "Retrying metadata setup..."
        openFolder(folderURL, selecting: selectedPath)
    }

    public func showMetadataWarningDetails() {
        let messages = metadataWarnings.collection.messages
        guard !messages.isEmpty else { return }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = messages.count == 1
            ? "Metadata warning"
            : "\(messages.count) metadata warnings"
        alert.informativeText =
            "Image browsing remains available. Some metadata features "
            + "may be limited until these issues are resolved."
        let details = messages.enumerated().map { index, message in
            "\(index + 1). \(message)"
        }
        let lineCount = details.reduce(0) { count, detail in
            count + max(1, detail.split(separator: "\n").count)
        }
        alert.accessoryView = Self.fileListAccessoryView(
            details.joined(separator: "\n\n"),
            lineCount: lineCount
        )
        alert.addButton(withTitle: "OK")
        if let hostWindow {
            alert.beginSheetModal(for: hostWindow) { _ in }
        } else {
            alert.runModal()
        }
    }

    public func showScanIssues() {
        guard !scanIssues.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = scanIssues.count == 1
            ? "1 scan issue"
            : "\(scanIssues.count) scan issues"
        alert.informativeText = "Usable files were loaded. Review the files that were skipped or partially read."
        let details = scanIssues.map { issue in
            var title = "\(issue.file.lastPathComponent) — \(issue.stage.rawValue)"
            if let badLineCount = issue.badLineCount {
                title += " (\(badLineCount) bad line\(badLineCount == 1 ? "" : "s"))"
            }
            return "\(title)\n\(issue.reason)"
        }
        alert.accessoryView = Self.fileListAccessoryView(
            details.joined(separator: "\n\n"),
            lineCount: details.count * 2
        )
        alert.addButton(withTitle: "OK")
        if let hostWindow {
            alert.beginSheetModal(for: hostWindow) { _ in }
        } else {
            alert.runModal()
        }
    }

    public func revealSelectedFileInFinder() {
        guard let path = selection?.selectedFile?.path else {
            reportValidationRejection(
                title: "No file selected",
                message: "Select an SXM file first.",
                severity: .information
            )
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([path])
    }

    public func revealSelectedFilesInFinder() {
        let paths = (selection?.selectedFiles ?? []).map(\.path)
        guard !paths.isEmpty else {
            reportValidationRejection(
                title: "No files selected",
                message: "Select one or more SXM files first.",
                severity: .information
            )
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(paths)
    }

    public func revealCorruptMetadataBackupInFinder() {
        guard let backupURL = corruptMetadataBackupURL else {
            reportValidationRejection(
                title: "Backup unavailable",
                message: "No corrupt metadata backup file is associated with this session.",
                severity: .information
            )
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
    }

    internal func clearRenderFailureNotice() {
        guard let renderFailureNoticeID else { return }
        var next = noticePresentation
        if next.dismissBanner(id: renderFailureNoticeID) {
            noticePresentation = next
        }
        self.renderFailureNoticeID = nil
    }

    internal func clearUserNotices() {
        toastDismissTask?.cancel()
        toastDismissTask = nil
        renderFailureNoticeID = nil
        var next = noticePresentation
        next.clear()
        noticePresentation = next
    }

    internal func resetMetadataWarnings(
        to collection: MetadataWarningCollection = MetadataWarningCollection()
    ) {
        metadataWarnings = MetadataWarningPresentationState(
            collection: collection
        )
    }

    internal func mergeMetadataWarnings(
        _ collection: MetadataWarningCollection
    ) {
        var next = metadataWarnings
        for message in collection.messages {
            _ = next.append(message)
        }
        metadataWarnings = next
    }

    internal func appendMetadataWarning(_ message: String?) {
        var next = metadataWarnings
        guard next.append(message) else { return }
        metadataWarnings = next
    }

    // MARK: - Folder Opening, Startup, Recent Folders & Metadata Preparation

    public var canRefreshCurrentFolder: Bool {
        folder != nil && canOpenFolder && !isLoading
    }

    public func markExternalOpenReceived(isFileURL: Bool) {
        didReceiveExplicitOpenURL = true
        if isFileURL {
            didReceiveExplicitFileOpen = true
        }
        cancelStartupLookup()
    }

    public func openStartupFolder() {
        guard !didReceiveExplicitOpenURL else { return }
        cancelStartupLookup()
        let requestID = UUID()
        startupRequestID = requestID
        startupTask = Task { [weak self] in
            guard let self else { return }
            await restoreStartupFolder(requestID: requestID)
        }
    }

    public func chooseFolder() {
        guard canOpenFolder else {
            reportValidationRejection(
                title: "Import in progress",
                message: "Wait for the metadata import to finish before opening another folder.",
                severity: .warning
            )
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url {
            openFolder(url)
        }
    }

    public func retryCurrentFolder() {
        guard let folder else {
            chooseFolder()
            return
        }
        openFolder(
            folder,
            selecting: selection?.selectedFile?.path,
            preserveCurrentMode: true
        )
    }

    public func refreshCurrentFolder() {
        guard canOpenFolder else {
            reportValidationRejection(
                title: "Import in progress",
                message: "Wait for the metadata import to finish before refreshing.",
                severity: .warning
            )
            return
        }
        guard let folder else {
            reportValidationRejection(
                title: "No folder open",
                message: "Open a folder before refreshing.",
                severity: .information
            )
            return
        }
        if datasetLoadState == .ready {
            reconcileFolderChanges(fromWatcher: false)
            return
        }
        openFolder(
            folder,
            selecting: selection?.selectedFile?.path,
            preserveCurrentMode: true
        )
    }

    public func openExternalURL(_ url: URL) {
        var isDirectory: ObjCBool = false
        let isSupportedFile = FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ) && !isDirectory.boolValue && ["sxm", "dat"].contains(url.pathExtension.lowercased())
        markExternalOpenReceived(isFileURL: isSupportedFile)
        openDroppedURL(url)
    }

    public func openDroppedURL(_ url: URL) {
        guard canOpenFolder else {
            reportValidationRejection(
                title: "Import in progress",
                message: "Wait for the metadata import to finish before opening another folder.",
                severity: .warning
            )
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            reportValidationRejection(
                title: "File unavailable",
                message: "“\(url.lastPathComponent)” could not be found.",
                severity: .warning
            )
            return
        }
        if isDirectory.boolValue {
            didReceiveExplicitOpenURL = true
            openFolder(url)
        } else if ["sxm", "dat"].contains(url.pathExtension.lowercased()) {
            didReceiveExplicitOpenURL = true
            didReceiveExplicitFileOpen = true
            openFolder(url.deletingLastPathComponent(), selecting: url)
        } else {
            reportValidationRejection(
                title: "Unsupported file",
                message: "Only folders, .sxm, and .dat files can be opened.",
                severity: .warning
            )
        }
    }

    public func openFolder(
        _ url: URL,
        selecting selectedPath: URL? = nil,
        preserveCurrentMode: Bool = false
    ) {
        guard canOpenFolder else {
            reportValidationRejection(
                title: "Import in progress",
                message: "Wait for the metadata import to finish before opening another folder.",
                severity: .warning
            )
            return
        }
        cancelStartupLookup()
        beginOpeningFolder(
            url,
            selecting: selectedPath,
            preserveCurrentMode: preserveCurrentMode
        )
    }

    public func recordRecentFolder(_ url: URL) {
        let standardized = url.standardizedFileURL
        let standardizedPath = standardized.path
        guard !standardizedPath.isEmpty else { return }
        var updated = recentFolderURLs.filter {
            $0.standardizedFileURL.path != standardizedPath
        }
        updated.insert(standardized, at: 0)
        if updated.count > Self.maxRecentFolders {
            updated.removeSubrange(Self.maxRecentFolders..<updated.count)
        }
        recentFolderURLs = updated
        userDefaults.set(
            updated.map(\.path),
            forKey: Self.recentFoldersDefaultsKey
        )
    }

    public func clearRecentFolders() {
        recentFolderURLs = []
        userDefaults.removeObject(forKey: Self.recentFoldersDefaultsKey)
    }

    private static func loadRecentFolders(from defaults: UserDefaults) -> [URL] {
        let rawPaths = defaults.stringArray(forKey: recentFoldersDefaultsKey) ?? []
        var seen: Set<String> = []
        var loaded: [URL] = []
        for rawPath in rawPaths {
            guard !rawPath.isEmpty else { continue }
            let url = URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
            if seen.insert(url.path).inserted {
                loaded.append(url)
                if loaded.count >= maxRecentFolders {
                    break
                }
            }
        }
        return loaded
    }

    internal func beginOpeningFolder(
        _ url: URL,
        selecting selectedPath: URL? = nil,
        preferredDatasetID: UUID? = nil,
        existingBookmark: Data? = nil,
        initialMetadataWarnings: MetadataWarningCollection = MetadataWarningCollection(),
        initialCorruptBackupURL: URL? = nil,
        initialRecoveryBanner: UserNotice? = nil,
        preserveCurrentMode: Bool = false
    ) {
        scanTask?.cancel()
        reconcileTask?.cancel()
        reconcileTask = nil
        reconcileTaskID = nil
        isReconciling = false
        hasDeferredReconciliation = false
        deferredReconciliationFromWatcher = true
        folderWatcher.stop()
        watchState = .idle
        suppressedWatcherPaths.removeAll()
        suppressionTokensByKey.removeAll()
        knownFileSizesByKey.removeAll()
        hostWindow?.undoManager?.removeAllActions()
        tagAndDeletion?.clearUndoHistory()
        metadataTransfer?.cancelMetadataTransfer(clearImportWorkflow: true)
        cancelMetadataMutation()
        viewer?.resetForNewFolder()
        viewer?.isScaleLockedAcrossFiles = false
        viewer?.lockedScaleUnit = nil
        viewer?.isChannelLockedAcrossFiles = false
        viewer?.lockedChannelKind = nil
        stopSecurityScopedFolderAccess()
        clearUserNotices()

        let sessionID = datasetSessionGate.begin()
        currentSessionID = sessionID
        tagAndDeletion?.activeDeleteOperationID = nil
        isDeletingFiles = false
        corruptMetadataBackupURL = initialCorruptBackupURL
        if let initialRecoveryBanner {
            var next = noticePresentation
            next.presentBanner(initialRecoveryBanner)
            noticePresentation = next
        }
        viewer?.renderCoordinator.beginDataset(revision: sessionID)
        let openedURL = url.standardizedFileURL
        if openedURL.startAccessingSecurityScopedResource() {
            securityScopedFolderURL = openedURL
        }

        folder = openedURL
        datasetLoadState = .loading
        viewer?.selectedRenderState = .idle
        status = "Scanning folder..."
        resetMetadataWarnings(to: initialMetadataWarnings)
        activeDatasetSession = nil
        tags = []
        activeTagID = nil
        expandedTagIDs = []
        files.removeAll()
        spectra.removeAll()
        scanIssues.removeAll()
        spectroscopy?.resetForNewFolder()
        selection?.clear()
        sidebarMode = .all
        clearFilenameSearch()
        spectroscopy?.reconcileSingleSpectroscopyState()
        datasetInventoryRevisionID = nil
        thumbnails?.invalidateAll()
        curvePipeline?.invalidateAll()

        scanTask = Task {
            do {
                let parser = self.parser
                let spectroscopyParser = self.spectroscopyParser
                let sxmReport = try await runDetachedCancellable(priority: .userInitiated) {
                    try parser.scanFolder(openedURL)
                }
                try Task.checkCancellation()
                let spectroscopyReport = try await spectroscopyParser.scanFolderHeaders(
                    openedURL,
                    maxConcurrency: 6
                )
                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                    return
                }

                if persistsLastFolder {
                    userDefaults.set(
                        openedURL.path,
                        forKey: BrowserDefaults.lastFolder
                    )
                    recordRecentFolder(openedURL)
                }

                let metadataPreparation: DatasetMetadataPreparation
                do {
                    metadataPreparation = try await prepareDatasetMetadata(
                        for: openedURL,
                        preferredDatasetID: preferredDatasetID,
                        existingBookmark: existingBookmark,
                        initialWarnings: initialMetadataWarnings
                    )
                } catch is CancellationError {
                    return
                } catch {
                    guard datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                        return
                    }
                    var warnings = initialMetadataWarnings
                    warnings.append(
                        "Metadata preparation failed: "
                            + error.localizedDescription
                    )
                    metadataPreparation = DatasetMetadataPreparation(
                        record: nil,
                        warnings: warnings
                    )
                }
                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                    return
                }
                mergeMetadataWarnings(metadataPreparation.warnings)

                if let record = metadataPreparation.record {
                    do {
                        let pathIndex = try DatasetPathIndex(
                            folderURL: openedURL,
                            sxmFiles: sxmReport.items,
                            spectroscopyFiles: spectroscopyReport.items
                        )
                        let session = try ActiveDatasetSession(
                            sessionID: sessionID,
                            datasetID: record.id,
                            folderURL: openedURL,
                            verifiedRecord: record,
                            pathIndex: pathIndex
                        )
                        guard datasetSessionGate.activate(session) else {
                            return
                        }
                        activeDatasetSession = session
                        publishInitialTagPresentation(for: session)
                    } catch {
                        activeDatasetSession = nil
                        tags = []
                        activeTagID = nil
                        expandedTagIDs = []
                        sidebarMode = .all
                        appendMetadataWarning(
                            "Metadata session is unavailable: "
                                + error.localizedDescription
                        )
                    }
                } else {
                    activeDatasetSession = nil
                    tags = []
                    activeTagID = nil
                    expandedTagIDs = []
                    sidebarMode = .all
                }

                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                    return
                }

                let manualProjection: ManualSpectrumAssociationProjection?
                if let session = activeDatasetSession {
                    manualProjection = ManualSpectrumAssociationProjection(
                        associations: session.verifiedRecord.manualAssociations,
                        pathIndex: session.pathIndex,
                        availableSXMIDs: Set(sxmReport.items.map(\.id))
                    )
                } else {
                    manualProjection = nil
                }

                let associations = try await runDetachedCancellable(
                    priority: .userInitiated
                ) {
                    try SpectroscopyController.computeAssociations(
                        spectra: spectroscopyReport.items,
                        sxmFiles: sxmReport.items,
                        manualAssociationProjection: manualProjection,
                        checkCancellation: true
                    )
                }

                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                    return
                }
                files = sxmReport.items
                spectra = spectroscopyReport.items
                datasetInventoryRevisionID = UUID()
                scanIssues = sxmReport.issues + spectroscopyReport.issues
                spectroscopy?.manualAssociationProjection = manualProjection
                spectroscopy?.restoreHiddenSpectrumVisibility()
                spectroscopy?.applySpectrumAssociations(associations)

                var resolvedSelectedPath = selectedPath
                var explicitTargetSpectrum: SpectroscopyFile?
                if let selectedPath {
                    let standardizedTarget = selectedPath.standardizedFileURL
                    let canonicalTarget = DatasetFolderWatcher.canonicalPathKey(standardizedTarget)
                    if let matchedSpectrum = spectroscopyReport.items.first(where: {
                        $0.path.standardizedFileURL == standardizedTarget
                            || DatasetFolderWatcher.canonicalPathKey($0.path) == canonicalTarget
                    }) {
                        explicitTargetSpectrum = matchedSpectrum
                        if let parentID = spectroscopy?.spectrumParentIDBySpectrumID[matchedSpectrum.id],
                           let parentFile = sxmReport.items.first(where: { $0.id == parentID }) {
                            resolvedSelectedPath = parentFile.path
                        }
                    }
                }

                let opensDroppedFileInSingleMode = selection?.restoreInitialSelection(
                    explicitSelectedPath: resolvedSelectedPath,
                    session: activeDatasetSession,
                    userDefaults: userDefaults
                ) ?? false

                if let explicitTargetSpectrum {
                    if spectroscopy?.spectrumParentIDBySpectrumID[explicitTargetSpectrum.id] != nil {
                        spectroscopy?.focusSingleSpectrum(explicitTargetSpectrum)
                        if opensDroppedFileInSingleMode,
                           let spectroscopy,
                           !spectroscopy.singleSpectroscopyState.isExpanded {
                            spectroscopy.setSingleSpectroscopyDrawerExpanded(true)
                        }
                    } else {
                        spectroscopy?.sidebarSelectedSpectrumIDs = [explicitTargetSpectrum.id]
                    }
                } else {
                    spectroscopy?.reconcileSingleSpectroscopyState()
                }
                viewer?.applyDefaultsFromSelection()
                let initialKnownSizes = try await runDetachedCancellable(priority: .utility) {
                    Self.collectKnownFileSizes(
                        sxmFiles: sxmReport.items,
                        spectra: spectroscopyReport.items
                    )
                }
                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                    return
                }
                knownFileSizesByKey = initialKnownSizes
                datasetLoadState = .ready
                startFolderWatcher(for: openedURL)
                selection?.persistLastSelectedPathIfNeeded(
                    session: activeDatasetSession,
                    userDefaults: userDefaults
                )

                let groupCount = (spectroscopy?.spectrumGroupsByFileID.values ?? [:].values)
                    .reduce(0) { $0 + $1.count }
                let axisIssueCount = spectroscopy?.presentedSpectrumAxisRestoreIssues.count ?? 0
                let axisIssueText = axisIssueCount == 0
                    ? ""
                    : " Axis preference issues: \(axisIssueCount)."
                status = "Loaded \(sxmReport.items.count) SXM files and \(spectroscopyReport.items.count) spectra in \(groupCount) groups. Scan issues: \(scanIssues.count).\(axisIssueText)"
                let loadedSummary =
                    "\(sxmReport.items.count) SXM files, "
                    + "\(spectroscopyReport.items.count) spectra, "
                    + "\(groupCount) spectrum groups."
                if !scanIssues.isEmpty || axisIssueCount > 0 {
                    var issueLabels: [String] = []
                    if !scanIssues.isEmpty {
                        issueLabels.append(
                            "\(scanIssues.count) scan issue"
                                + (scanIssues.count == 1 ? "" : "s")
                        )
                    }
                    if axisIssueCount > 0 {
                        issueLabels.append(
                            "\(axisIssueCount) axis preference issue"
                                + (axisIssueCount == 1 ? "" : "s")
                        )
                    }
                    var actions: [NoticeAction] = []
                    if !scanIssues.isEmpty {
                        actions.append(.showScanIssues)
                    }
                    if shouldPresentMetadataWarning {
                        actions.append(.showMetadataDetails)
                    }
                    if corruptMetadataBackupURL != nil {
                        actions.append(.revealCorruptBackup)
                    }
                    _ = presentBanner(
                        title: "Some files need attention",
                        message:
                            "\(loadedSummary) "
                            + issueLabels.joined(separator: " and ")
                            + " need attention.",
                        severity: .warning,
                        actions: actions
                    )
                } else if !sxmReport.items.isEmpty {
                    presentToast(
                        title: "Folder loaded",
                        message: loadedSummary
                    )
                }
                if !preserveCurrentMode && opensDroppedFileInSingleMode {
                    viewer?.setMode(.single)
                } else if viewer?.mode == .single {
                    viewer?.refreshSelectedImage(resetScale: true)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(sessionID: sessionID) else {
                    return
                }
                let message = error.localizedDescription
                datasetLoadState = .failed(message: message)
                status = message
                _ = presentBanner(
                    title: "Folder could not be opened",
                    message: message,
                    severity: .error,
                    actions: [.retryFolder]
                )
            }
        }
    }

    internal func prepareDatasetMetadata(
        for folderURL: URL,
        preferredDatasetID: UUID?,
        existingBookmark: Data?,
        initialWarnings: MetadataWarningCollection
    ) async throws -> DatasetMetadataPreparation {
        var warnings = initialWarnings
        var bookmark = existingBookmark

        let migrationReport = await legacyTagMigrator.migrateIfNeeded()
        switch migrationReport.status {
        case .alreadyCompleted, .completed:
            break
        case .completedWithIssues:
            let issueCount = migrationReport.issues.count
            var migrationMessage =
                "Legacy tag migration completed with \(issueCount) "
                + (issueCount == 1 ? "issue" : "issues")
                + "; invalid legacy entries were skipped."
            let sampleReasons = migrationReport.issues.prefix(3).map(\.reason)
            if !sampleReasons.isEmpty {
                migrationMessage += " " + sampleReasons.joined(separator: "; ")
            }
            warnings.append(migrationMessage)
        case .incomplete:
            var migrationMessage =
                "Legacy tag migration is incomplete; the original tag data "
                + "was preserved and migration will retry."
            if !migrationReport.issues.isEmpty {
                migrationMessage += " Issues: \(migrationReport.issues.count)."
            }
            warnings.append(migrationMessage)
        }
        try Task.checkCancellation()

        if bookmark == nil {
            do {
                bookmark = try await createFolderBookmark(for: folderURL)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                warnings.append(
                    "Folder access could not be saved: "
                        + error.localizedDescription
                )
            }
        }
        try Task.checkCancellation()

        do {
            let outcome = try await metadataStore.loadResilient()
            try Task.checkCancellation()
            var resolvedPreferredDatasetID = preferredDatasetID
            if !outcome.salvagedIssues.isEmpty {
                let backupURL =
                    try await metadataStore.backupAndPersistSalvagedDocument(
                        outcome
                    )
                try Task.checkCancellation()
                corruptMetadataBackupURL = backupURL
                let recovery = Self.salvageRecoveryNotice(
                    issueCount: outcome.salvagedIssues.count,
                    backupURL: backupURL
                )
                warnings.append(recovery.warning)
                _ = presentBanner(
                    title: recovery.banner.title,
                    message: recovery.banner.message,
                    severity: recovery.banner.severity,
                    actions: recovery.banner.actions
                )
                if let preferredID = resolvedPreferredDatasetID,
                   !outcome.document.datasets.contains(where: {
                       $0.id == preferredID
                   }) {
                    resolvedPreferredDatasetID = nil
                }
            }

            let record = try await upsertDatasetRecord(
                for: folderURL,
                preferredDatasetID: resolvedPreferredDatasetID,
                bookmark: bookmark
            )
            try Task.checkCancellation()
            return DatasetMetadataPreparation(
                record: record,
                warnings: warnings
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch DatasetMetadataStoreError.corruptDocument {
            do {
                let backupURL = try await metadataStore.backupCorruptDocumentAndReset()
                try Task.checkCancellation()
                corruptMetadataBackupURL = backupURL
                let recovery = Self.corruptResetRecoveryNotice(
                    backupURL: backupURL
                )
                warnings.append(recovery.warning)
                _ = presentBanner(
                    title: recovery.banner.title,
                    message: recovery.banner.message,
                    severity: recovery.banner.severity,
                    actions: recovery.banner.actions
                )
                let record = try await upsertDatasetRecord(
                    for: folderURL,
                    preferredDatasetID: nil,
                    bookmark: bookmark
                )
                try Task.checkCancellation()
                return DatasetMetadataPreparation(
                    record: record,
                    warnings: warnings
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                warnings.append(
                    "Metadata is read-only for this folder: "
                        + error.localizedDescription
                )
                return DatasetMetadataPreparation(
                    record: nil,
                    warnings: warnings
                )
            }
        } catch {
            warnings.append(
                "Metadata is read-only for this folder: "
                    + error.localizedDescription
            )
            return DatasetMetadataPreparation(
                record: nil,
                warnings: warnings
            )
        }
    }

    internal func restoreStartupFolder(requestID: UUID) async {
        var warnings = MetadataWarningCollection()
        var recoveryBackupURL: URL?
        var recoveryBanner: UserNotice?

        do {
            let outcome = try await metadataStore.loadResilient()
            guard startupRequestIsCurrent(requestID) else { return }

            if !outcome.salvagedIssues.isEmpty {
                let backupURL =
                    try await metadataStore.backupAndPersistSalvagedDocument(
                        outcome
                    )
                guard startupRequestIsCurrent(requestID) else { return }
                recoveryBackupURL = backupURL
                corruptMetadataBackupURL = backupURL
                let recovery = Self.salvageRecoveryNotice(
                    issueCount: outcome.salvagedIssues.count,
                    backupURL: backupURL
                )
                warnings.append(recovery.warning)
                recoveryBanner = recovery.banner
            }

            let lastOpenedRecord = outcome.document.lastOpenedDatasetID.flatMap { id in
                outcome.document.datasets.first { $0.id == id }
            }
            if let record = lastOpenedRecord {
                if let storedBookmark = record.folderBookmark {
                    do {
                        if let resolution = try await resolveFolderBookmark(storedBookmark) {
                            guard startupRequestIsCurrent(requestID) else { return }
                            if let resolvedFolder = existingSecurityScopedDirectory(
                                at: resolution.folderURL
                            ) {
                                var bookmark = storedBookmark
                                if resolution.isStale {
                                    do {
                                        if let refreshed = try await createFolderBookmark(
                                            for: resolvedFolder
                                        ) {
                                            bookmark = refreshed
                                        } else {
                                            warnings.append(
                                                "The stored folder bookmark is stale "
                                                    + "and could not be refreshed."
                                            )
                                        }
                                    } catch is CancellationError {
                                        return
                                    } catch {
                                        warnings.append(
                                            "The stored folder bookmark is stale and could not "
                                                + "be refreshed: "
                                                + error.localizedDescription
                                        )
                                    }
                                }
                                guard startupRequestIsCurrent(requestID) else { return }
                                openStartupFolderCandidate(
                                    resolvedFolder,
                                    requestID: requestID,
                                    datasetID: record.id,
                                    bookmark: bookmark,
                                    warnings: warnings,
                                    corruptBackupURL: recoveryBackupURL,
                                    recoveryBanner: recoveryBanner
                                )
                                return
                            }
                            warnings.append(
                                "The stored folder bookmark points to an unavailable directory."
                            )
                        } else {
                            warnings.append(
                                "The stored folder bookmark could not be resolved."
                            )
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        warnings.append(
                            "The stored folder bookmark could not be resolved: "
                                + error.localizedDescription
                        )
                    }
                }

                let lastKnownURL = URL(
                    fileURLWithPath: record.lastKnownPath,
                    isDirectory: true
                )
                if let existingFolder = existingDirectory(at: lastKnownURL) {
                    guard startupRequestIsCurrent(requestID) else { return }
                    openStartupFolderCandidate(
                        existingFolder,
                        requestID: requestID,
                        datasetID: record.id,
                        bookmark: nil,
                        warnings: warnings,
                        corruptBackupURL: recoveryBackupURL,
                        recoveryBanner: recoveryBanner
                    )
                    return
                }
            }
        } catch is CancellationError {
            return
        } catch DatasetMetadataStoreError.corruptDocument {
            guard startupRequestIsCurrent(requestID) else { return }
            do {
                let backupURL = try await metadataStore.backupCorruptDocumentAndReset()
                guard startupRequestIsCurrent(requestID) else { return }
                recoveryBackupURL = backupURL
                corruptMetadataBackupURL = backupURL
                let recovery = Self.corruptResetRecoveryNotice(
                    backupURL: backupURL
                )
                warnings.append(recovery.warning)
                recoveryBanner = recovery.banner
            } catch is CancellationError {
                return
            } catch {
                warnings.append(
                    "Saved dataset metadata could not be loaded: "
                        + error.localizedDescription
                )
            }
        } catch {
            warnings.append(
                "Saved dataset metadata could not be loaded: "
                    + error.localizedDescription
            )
        }

        guard startupRequestIsCurrent(requestID) else { return }
        if let savedPath = userDefaults.string(forKey: BrowserDefaults.lastFolder),
           let savedFolder = existingDirectory(
               at: URL(fileURLWithPath: savedPath, isDirectory: true)
           ) {
            openStartupFolderCandidate(
                savedFolder,
                requestID: requestID,
                warnings: warnings,
                corruptBackupURL: recoveryBackupURL,
                recoveryBanner: recoveryBanner
            )
            return
        }

        if let exampleFolder = firstAvailableExampleFolder() {
            openStartupFolderCandidate(
                exampleFolder,
                requestID: requestID,
                warnings: warnings,
                corruptBackupURL: recoveryBackupURL,
                recoveryBanner: recoveryBanner
            )
            return
        }

        startupRequestID = nil
        startupTask = nil
        corruptMetadataBackupURL = recoveryBackupURL
        resetMetadataWarnings(to: warnings)
        if let recoveryBanner {
            var next = noticePresentation
            next.presentBanner(recoveryBanner)
            noticePresentation = next
        }
    }

    internal func openStartupFolderCandidate(
        _ folderURL: URL,
        requestID: UUID,
        datasetID: UUID? = nil,
        bookmark: Data? = nil,
        warnings: MetadataWarningCollection,
        corruptBackupURL: URL? = nil,
        recoveryBanner: UserNotice? = nil
    ) {
        guard startupRequestIsCurrent(requestID) else { return }
        startupRequestID = nil
        startupTask = nil
        beginOpeningFolder(
            folderURL,
            preferredDatasetID: datasetID,
            existingBookmark: bookmark,
            initialMetadataWarnings: warnings,
            initialCorruptBackupURL: corruptBackupURL,
            initialRecoveryBanner: recoveryBanner
        )
    }

    // MARK: - Metadata Transactions & Tag Presentation Helpers

    internal func performMetadataMutation(
        unavailableMessage: String,
        successMessage: String? = nil,
        toastTitle: String = "Metadata updated",
        failurePrefix: String,
        mutation: @escaping @Sendable (
            inout DatasetRecordV1
        ) throws -> Void,
        onVerified: @escaping @MainActor (
            ActiveDatasetSession
        ) -> Void
    ) {
        guard let session = activeDatasetSession else {
            reportValidationRejection(
                title: "Metadata unavailable",
                message: unavailableMessage,
                severity: .warning
            )
            return
        }
        guard !isMetadataBusy else {
            reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }

        let identity = session.identity
        let datasetID = session.datasetID
        let mutationID = UUID()
        metadataMutationID = mutationID
        isMetadataMutationInFlight = true

        metadataMutationTask = Task { [weak self] in
            guard let self else { return }
            defer {
                finishMetadataMutation(id: mutationID)
            }
            do {
                let verifiedRecord = try await metadataStore.updateDataset(
                    id: datasetID,
                    mutation: mutation
                )
                try Task.checkCancellation()
                guard metadataMutationID == mutationID,
                      datasetSessionGate.accepts(identity),
                      let currentSession = activeDatasetSession,
                      currentSession.matches(identity) else {
                    return
                }
                let updatedSession = try ActiveDatasetSession(
                    sessionID: currentSession.sessionID,
                    datasetID: currentSession.datasetID,
                    folderURL: currentSession.folderURL,
                    verifiedRecord: verifiedRecord,
                    pathIndex: currentSession.pathIndex
                )
                guard datasetSessionGate.activate(updatedSession) else {
                    return
                }
                activeDatasetSession = updatedSession
                onVerified(updatedSession)
                if let successMessage {
                    status = successMessage
                    presentToast(
                        title: toastTitle,
                        message: successMessage
                    )
                }
            } catch is CancellationError {
                return
            } catch {
                guard metadataMutationID == mutationID,
                      datasetSessionGate.accepts(identity) else {
                    return
                }
                status = "\(failurePrefix): \(error.localizedDescription)"
                _ = presentBanner(
                    title: failurePrefix,
                    message: error.localizedDescription,
                    severity: .error,
                    actions: shouldPresentMetadataWarning
                        ? [.showMetadataDetails]
                        : []
                )
            }
        }
    }

    internal func finishMetadataMutation(id: UUID) {
        guard metadataMutationID == id else { return }
        metadataMutationID = nil
        metadataMutationTask = nil
        isMetadataMutationInFlight = false
    }

    internal func cancelMetadataMutation() {
        metadataMutationID = nil
        metadataMutationTask?.cancel()
        metadataMutationTask = nil
        isMetadataMutationInFlight = false
    }

    internal func activateTagContextIfNeeded(_ tagID: UUID?) {
        guard let tagID,
              let session = activeDatasetSession,
              tags.contains(where: { $0.id == tagID }) else {
            return
        }
        sidebarMode = .tag
        activeTagID = tagID
        expandedTagIDs.insert(tagID)
        saveExpandedTagIDs(for: session.datasetID)
    }

    internal func publishInitialTagPresentation(
        for session: ActiveDatasetSession
    ) {
        tags = session.verifiedRecord.tags
        activeTagID = nil
        let storedExpandedIDs = Set(
            userDefaults
                .stringArray(
                    forKey: expandedTagIDsDefaultsKey(datasetID: session.datasetID)
                )?
                .compactMap(UUID.init(uuidString:)) ?? []
        )
        expandedTagIDs = TagPresentationProjection.filteredExpandedTagIDs(
            storedExpandedIDs,
            tags: tags
        )
    }

    internal func publishUpdatedTagPresentation(
        tags updatedTags: [DatasetTagV1],
        expandingTagID: UUID?,
        activeTagResolution: MissingActiveTagResolution,
        datasetID: UUID
    ) {
        tags = updatedTags
        activeTagID = TagPresentationProjection.reconciledActiveTagID(
            activeTagID,
            tags: updatedTags
        )
        expandedTagIDs = TagPresentationProjection.filteredExpandedTagIDs(
            expandedTagIDs,
            tags: updatedTags
        )
        if let expandingTagID,
           updatedTags.contains(where: { $0.id == expandingTagID }) {
            expandedTagIDs.insert(expandingTagID)
        }
        if sidebarMode == .tag {
            if activeTagID == nil {
                switch activeTagResolution {
                case .firstAvailable:
                    activeTagID = updatedTags.first?.id
                case .preferred(let preferredID):
                    if let preferredID,
                       updatedTags.contains(where: { $0.id == preferredID }) {
                        activeTagID = preferredID
                    }
                }
                if activeTagID == nil {
                    sidebarMode = .all
                }
            }
            if sidebarMode == .tag {
                selection?.ensureSelectionIsVisible()
            }
        }
        saveExpandedTagIDs(for: datasetID)
    }

    internal func saveExpandedTagIDs(for datasetID: UUID) {
        let values = expandedTagIDs
            .map { $0.uuidString.lowercased() }
            .sorted()
        userDefaults.set(
            values,
            forKey: expandedTagIDsDefaultsKey(datasetID: datasetID)
        )
    }

    internal func expandedTagIDsDefaultsKey(datasetID: UUID) -> String {
        "\(BrowserDefaults.expandedTagIDsByDataset)."
            + datasetID.uuidString.lowercased()
    }

    // MARK: - Private Utilities

    private func upsertDatasetRecord(
        for folderURL: URL,
        preferredDatasetID: UUID?,
        bookmark: Data?
    ) async throws -> DatasetRecordV1 {
        if let preferredDatasetID {
            do {
                return try await metadataStore.rebindDataset(
                    id: preferredDatasetID,
                    toFolderURL: folderURL,
                    folderBookmark: bookmark
                )
            } catch DatasetMetadataValidationError.datasetNotFound {
                return try await metadataStore.findOrCreateDataset(
                    forFolderURL: folderURL,
                    folderBookmark: bookmark
                )
            }
        }
        return try await metadataStore.findOrCreateDataset(
            forFolderURL: folderURL,
            folderBookmark: bookmark
        )
    }

    private static func salvageRecoveryNotice(
        issueCount: Int,
        backupURL: URL
    ) -> (warning: String, banner: UserNotice) {
        let issueNoun = issueCount == 1 ? "issue" : "issues"
        let entryNoun = issueCount == 1 ? "entry" : "entries"
        let warning =
            "Recovered partially corrupt metadata (\(issueCount) "
            + "\(issueNoun)). Original file backed up to "
            + "\(backupURL.lastPathComponent)."
        let banner = UserNotice(
            title: "Metadata recovered with warnings",
            message:
                "Skipped \(issueCount) corrupt metadata \(entryNoun). "
                + "Backup saved to \(backupURL.lastPathComponent).",
            severity: .warning,
            actions: [.revealCorruptBackup, .showMetadataDetails]
        )
        return (warning, banner)
    }

    private static func corruptResetRecoveryNotice(
        backupURL: URL
    ) -> (warning: String, banner: UserNotice) {
        let warning =
            "Metadata file was corrupt and reset to an empty store. "
            + "Corrupt file backed up to \(backupURL.lastPathComponent)."
        let banner = UserNotice(
            title: "Metadata store was corrupt and reset",
            message:
                "The unreadable metadata file was backed up to "
                + "\(backupURL.lastPathComponent).",
            severity: .error,
            actions: [.revealCorruptBackup, .showMetadataDetails]
        )
        return (warning, banner)
    }

    internal func startupRequestIsCurrent(_ requestID: UUID) -> Bool {
        !Task.isCancelled && startupRequestID == requestID && !didReceiveExplicitOpenURL
    }

    internal func cancelStartupLookup() {
        startupTask?.cancel()
        startupTask = nil
        startupRequestID = nil
    }

    public func tearDown() {
        folderWatcher.stop()
        watchState = .idle
        hasDeferredReconciliation = false
        deferredReconciliationFromWatcher = true
        suppressedWatcherPaths.removeAll()
        suppressionTokensByKey.removeAll()
        knownFileSizesByKey.removeAll()
        hostWindow?.undoManager?.removeAllActions()
        tagAndDeletion?.clearUndoHistory()
        trackedTasks.cancelAll()
        startupTask = nil
        startupRequestID = nil
        scanTask = nil
        reconcileTask = nil
        reconcileTaskID = nil
        isReconciling = false
        metadataMutationTask = nil
        metadataMutationID = nil
        filenameSearchTask = nil
        toastDismissTask = nil
        isDeletingFiles = false
        metadataTransfer?.cancelMetadataTransfer(clearImportWorkflow: false)
        stopSecurityScopedFolderAccess()
        hostWindow = nil
    }

    // MARK: - Live Folder Watcher & Incremental Reconciliation (X-01)

    private struct ReconcileScanDiff: Sendable {
        let nextSXMFiles: [SXMMetadata]
        let nextSpectra: [SpectroscopyFile]
        let nextKnownSizesByKey: [String: UInt64]
        let nextScanIssues: [ScanIssue]
        let removedSXMFiles: [SXMMetadata]
        let modifiedSXMPaths: [String]
        let removedSXMPaths: [String]
        let modifiedDATPaths: [String]
        let removedDATPaths: [String]
        let unapprovedCandidateURLs: [URL]
        let consumedApprovedKeys: [String]
        let hasChanges: Bool
    }

    private func configureFolderWatcher() {
        folderWatcher.onStateChanged = { [weak self] nextState in
            self?.watchState = nextState
        }
        folderWatcher.isPathSuppressed = { [weak self] canonicalKey in
            self?.suppressedWatcherPaths.contains(canonicalKey) ?? false
        }
        folderWatcher.onReconciliationNeeded = { [weak self] _ in
            self?.reconcileFolderChanges(fromWatcher: true)
        }
    }

    private func startFolderWatcher(for folderURL: URL) {
        let watching = folderWatcher.start(watching: folderURL)
        watchState = watching ? .watching : .degraded
    }

    internal func beginSuppressingWatcher(for urls: [URL]) -> [String: UUID] {
        var tokens: [String: UUID] = [:]
        for url in urls {
            let key = DatasetFolderWatcher.canonicalPathKey(url)
            let token = UUID()
            suppressionTokensByKey[key] = token
            suppressedWatcherPaths.insert(key)
            tokens[key] = token
        }
        return tokens
    }

    internal func endSuppressingWatcher(
        tokens: [String: UUID],
        cooldown: Duration = .milliseconds(450)
    ) {
        guard !tokens.isEmpty else { return }
        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: cooldown)
            } catch {
                return
            }
            guard let self else { return }
            for (key, token) in tokens {
                if self.suppressionTokensByKey[key] == token {
                    self.suppressionTokensByKey.removeValue(forKey: key)
                    self.suppressedWatcherPaths.remove(key)
                }
            }
        }
    }

    internal func recordKnownFileSizes(for urls: [URL]) {
        for url in urls {
            if let probe = DatasetFolderWatcher.probeFile(at: url) {
                knownFileSizesByKey[DatasetFolderWatcher.canonicalPathKey(url)] = probe.fileSize
            }
        }
    }

    internal func removeKnownFileSizes(for urls: [URL]) {
        for url in urls {
            knownFileSizesByKey.removeValue(forKey: DatasetFolderWatcher.canonicalPathKey(url))
        }
    }

    private func deferReconciliation(fromWatcher: Bool) {
        if !hasDeferredReconciliation {
            deferredReconciliationFromWatcher = fromWatcher
        } else if !fromWatcher {
            deferredReconciliationFromWatcher = false
        }
        hasDeferredReconciliation = true
    }

    internal func flushDeferredReconciliationIfNeeded() {
        guard hasDeferredReconciliation,
              datasetLoadState == .ready,
              !isMetadataBusy,
              tagAndDeletion?.activeDeleteOperationID == nil,
              reconcileTask == nil else {
            return
        }
        let fromWatcher = deferredReconciliationFromWatcher
        hasDeferredReconciliation = false
        deferredReconciliationFromWatcher = true
        Task { @MainActor [weak self] in
            self?.reconcileFolderChanges(fromWatcher: fromWatcher)
        }
    }

    public func reconcileFolderChanges(fromWatcher: Bool = false) {
        guard datasetLoadState == .ready,
              let folderURL = folder,
              let expectedSessionID = currentSessionID else {
            return
        }
        if hasBlockingMetadataActivityForReconcile
            || reconcileTask != nil {
            deferReconciliation(fromWatcher: fromWatcher)
            return
        }

        let openedURL = folderURL.standardizedFileURL
        let currentFiles = files
        let currentSpectra = spectra
        let currentIssues = scanIssues
        let knownSizes = knownFileSizesByKey
        let pendingWatcherKeys = fromWatcher ? folderWatcher.pendingCandidateKeys : []
        let approvedWatcherKeys = fromWatcher ? folderWatcher.approvedCandidateKeys : []
        let suppressedKeys = fromWatcher ? suppressedWatcherPaths : []
        let expectedInventoryRevID = datasetInventoryRevisionID
        let parser = self.parser
        let spectroscopyParser = self.spectroscopyParser
        let taskID = UUID()
        reconcileTaskID = taskID
        isReconciling = true

        reconcileTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.reconcileTaskID == taskID {
                    self.reconcileTaskID = nil
                    self.reconcileTask = nil
                    self.isReconciling = false
                    self.flushDeferredReconciliationIfNeeded()
                }
            }
            do {
                let diff = try await runDetachedCancellable(priority: .userInitiated) {
                    try Self.computeFolderReconcileDiff(
                        folderURL: openedURL,
                        currentFiles: currentFiles,
                        currentSpectra: currentSpectra,
                        currentIssues: currentIssues,
                        knownSizes: knownSizes,
                        pendingWatcherKeys: pendingWatcherKeys,
                        approvedWatcherKeys: approvedWatcherKeys,
                        suppressedKeys: suppressedKeys,
                        fromWatcher: fromWatcher,
                        parser: parser,
                        spectroscopyParser: spectroscopyParser
                    )
                }

                try Task.checkCancellation()
                guard self.reconcileTaskID == taskID,
                      self.datasetLoadState == .ready,
                      self.currentSessionID == expectedSessionID else {
                    return
                }

                if self.hasBlockingMetadataActivityForReconcile
                    || self.datasetInventoryRevisionID != expectedInventoryRevID {
                    self.deferReconciliation(fromWatcher: fromWatcher)
                    return
                }

                let issuesChanged = diff.nextScanIssues != self.scanIssues
                guard diff.hasChanges || issuesChanged else {
                    self.commitWatcherAndKnownSizes(from: diff)
                    return
                }

                var rebuiltSession: ActiveDatasetSession?
                var manualProjection: ManualSpectrumAssociationProjection?
                if let currentSession = self.activeDatasetSession {
                    let pathIndex = try DatasetPathIndex(
                        folderURL: openedURL,
                        sxmFiles: diff.nextSXMFiles,
                        spectroscopyFiles: diff.nextSpectra
                    )
                    let updatedSession = try ActiveDatasetSession(
                        sessionID: currentSession.sessionID,
                        datasetID: currentSession.datasetID,
                        folderURL: currentSession.folderURL,
                        verifiedRecord: currentSession.verifiedRecord,
                        pathIndex: pathIndex
                    )
                    rebuiltSession = updatedSession
                    manualProjection = ManualSpectrumAssociationProjection(
                        associations: currentSession.verifiedRecord.manualAssociations,
                        pathIndex: pathIndex,
                        availableSXMIDs: Set(diff.nextSXMFiles.map(\.id))
                    )
                }

                let associations = try await SpectroscopyController.computeAssociations(
                    spectra: diff.nextSpectra,
                    sxmFiles: diff.nextSXMFiles,
                    manualAssociationProjection: manualProjection,
                    priority: .userInitiated
                )

                try Task.checkCancellation()
                guard self.reconcileTaskID == taskID,
                      self.datasetLoadState == .ready,
                      self.currentSessionID == expectedSessionID else {
                    return
                }
                if self.hasBlockingMetadataActivityForReconcile
                    || self.datasetInventoryRevisionID != expectedInventoryRevID {
                    self.deferReconciliation(fromWatcher: fromWatcher)
                    return
                }

                let invalidatedSXMPaths = diff.modifiedSXMPaths + diff.removedSXMPaths
                if !invalidatedSXMPaths.isEmpty {
                    await self.viewer?.renderCoordinator.invalidate(
                        forStandardizedPaths: invalidatedSXMPaths
                    )
                    try Task.checkCancellation()
                    guard self.reconcileTaskID == taskID,
                          self.datasetLoadState == .ready,
                          self.currentSessionID == expectedSessionID else {
                        return
                    }
                    if self.hasBlockingMetadataActivityForReconcile
                        || self.datasetInventoryRevisionID != expectedInventoryRevID {
                        self.deferReconciliation(fromWatcher: fromWatcher)
                        return
                    }
                }

                if let updatedSession = rebuiltSession {
                    guard self.datasetSessionGate.activate(updatedSession) else {
                        return
                    }
                    self.activeDatasetSession = updatedSession
                }

                self.commitWatcherAndKnownSizes(from: diff)

                for path in invalidatedSXMPaths {
                    self.viewer?.removeFrequencyShiftBoundsEntries(forStandardizedPath: path)
                }
                if !invalidatedSXMPaths.isEmpty {
                    self.thumbnails?.invalidate(standardizedPaths: invalidatedSXMPaths)
                }
                let invalidatedDATPaths = diff.modifiedDATPaths + diff.removedDATPaths
                if !invalidatedDATPaths.isEmpty {
                    self.curvePipeline?.invalidate(standardizedPaths: invalidatedDATPaths)
                }

                let oldVisibleIDs = self.selection?.visibleIDs ?? []
                let previousPrimaryID = self.selection?.selectedID
                self.files = diff.nextSXMFiles
                self.spectra = diff.nextSpectra
                self.datasetInventoryRevisionID = UUID()
                self.scanIssues = diff.nextScanIssues
                self.spectroscopy?.manualAssociationProjection = manualProjection
                self.spectroscopy?.restoreHiddenSpectrumVisibility()
                self.spectroscopy?.applySpectrumAssociations(associations)

                let removedIDs = Set(diff.removedSXMFiles.map(\.id))
                if let selection = self.selection, !removedIDs.isEmpty {
                    let selectedIDs = selection.selection.selectedIDs
                    let anySelectedRemoved = !removedIDs.isDisjoint(with: selectedIDs)
                        || selection.selection.primaryID.map { removedIDs.contains($0) } == true
                    if anySelectedRemoved {
                        var updatedSelection = selection.selection
                        updatedSelection.reconcileAfterRemoval(
                            removedIDs: removedIDs,
                            oldVisibleIDs: oldVisibleIDs,
                            newVisibleIDs: selection.visibleIDs
                        )
                        selection.commitSelection(
                            updatedSelection,
                            resetScale: true,
                            trigger: .pointer
                        )
                    }
                }

                if let selectedPath = self.selection?.selectedFile?.path.standardizedFileURL.path,
                   self.selection?.selectedID == previousPrimaryID,
                   diff.modifiedSXMPaths.contains(selectedPath),
                   self.viewer?.mode == .single {
                    self.viewer?.refreshSelectedImage(resetScale: false)
                }

                self.status = "Updated folder: \(diff.nextSXMFiles.count) SXM files, \(diff.nextSpectra.count) spectra."
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      self.reconcileTaskID == taskID,
                      self.datasetLoadState == .ready,
                      self.currentSessionID == expectedSessionID else {
                    return
                }
                self.status = "Folder refresh failed: \(error.localizedDescription)"
            }
        }
    }

    private func commitWatcherAndKnownSizes(from diff: ReconcileScanDiff) {
        folderWatcher.consumeApproved(canonicalKeys: diff.consumedApprovedKeys)
        if !diff.unapprovedCandidateURLs.isEmpty {
            folderWatcher.enqueueCandidateURLs(diff.unapprovedCandidateURLs)
        }
        knownFileSizesByKey = diff.nextKnownSizesByKey
    }

    private struct ReconcileTypePassResult<Item: Sendable>: Sendable {
        let items: [Item]
        let removedItems: [Item]
        let knownSizes: [String: UInt64]
        let seenKeys: Set<String>
        let reloadedOrHealthyKeys: Set<String>
        let modifiedPaths: [String]
        let issues: [ScanIssue]
        let unapprovedURLs: [URL]
        let consumedApprovedKeys: [String]
        let hasChanges: Bool
    }

    private nonisolated static func reconcileDirectoryEntries<Item: Sendable>(
        urls: [URL],
        currentItems: [Item],
        pathOf: (Item) -> URL,
        modifiedTimeOf: (Item) -> Date,
        knownSizes: [String: UInt64],
        pendingWatcherKeys: Set<String>,
        approvedWatcherKeys: Set<String>,
        suppressedKeys: Set<String>,
        fromWatcher: Bool,
        loadItem: (URL, Item?) throws -> Item,
        makeIssue: (URL, Error) -> ScanIssue
    ) throws -> ReconcileTypePassResult<Item> {
        var existingByKey: [String: Item] = Dictionary(minimumCapacity: currentItems.count)
        for item in currentItems {
            let key = DatasetFolderWatcher.canonicalPathKey(pathOf(item))
            if existingByKey[key] == nil {
                existingByKey[key] = item
            }
        }

        var nextItems: [Item] = []
        var nextKnownSizes: [String: UInt64] = [:]
        var seenKeys: Set<String> = []
        var reloadedOrHealthyKeys: Set<String> = []
        var modifiedPaths: [String] = []
        var issues: [ScanIssue] = []
        var unapprovedURLs: [URL] = []
        var consumedApprovedKeys: [String] = []
        var hasChanges = false

        for url in urls {
            try Task.checkCancellation()
            let key = DatasetFolderWatcher.canonicalPathKey(url)
            seenKeys.insert(key)

            let existing = existingByKey[key]
            if pendingWatcherKeys.contains(key) || suppressedKeys.contains(key) {
                if let existing {
                    nextItems.append(existing)
                    if let size = knownSizes[key] { nextKnownSizes[key] = size }
                }
                continue
            }

            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let diskModifiedTime = values?.contentModificationDate ?? Date.distantPast
            let diskSize = values?.fileSize.map(UInt64.init)

            if let existing {
                let sizeMatches = knownSizes[key].map { diskSize == $0 } ?? true
                if modifiedTimeOf(existing) == diskModifiedTime && sizeMatches {
                    nextItems.append(existing)
                    if let diskSize { nextKnownSizes[key] = diskSize }
                    reloadedOrHealthyKeys.insert(key)
                    continue
                }
            }

            if fromWatcher && !approvedWatcherKeys.contains(key) {
                unapprovedURLs.append(url)
                if let existing {
                    nextItems.append(existing)
                    if let size = knownSizes[key] { nextKnownSizes[key] = size }
                }
                continue
            }

            do {
                let loaded = try loadItem(url, existing)
                nextItems.append(loaded)
                if let diskSize { nextKnownSizes[key] = diskSize }
                reloadedOrHealthyKeys.insert(key)
                if existing != nil {
                    modifiedPaths.append(url.standardizedFileURL.path)
                }
                if approvedWatcherKeys.contains(key) {
                    consumedApprovedKeys.append(key)
                }
                hasChanges = true
            } catch let error as CancellationError {
                throw error
            } catch {
                if fromWatcher {
                    unapprovedURLs.append(url)
                    if let existing {
                        nextItems.append(existing)
                        if let size = knownSizes[key] { nextKnownSizes[key] = size }
                    }
                } else {
                    issues.append(makeIssue(url, error))
                    reloadedOrHealthyKeys.insert(key)
                    if existing != nil {
                        modifiedPaths.append(url.standardizedFileURL.path)
                        hasChanges = true
                    }
                }
            }
        }

        let removedItems = currentItems.filter {
            !seenKeys.contains(DatasetFolderWatcher.canonicalPathKey(pathOf($0)))
        }
        if !removedItems.isEmpty {
            hasChanges = true
        }

        return ReconcileTypePassResult(
            items: nextItems,
            removedItems: removedItems,
            knownSizes: nextKnownSizes,
            seenKeys: seenKeys,
            reloadedOrHealthyKeys: reloadedOrHealthyKeys,
            modifiedPaths: modifiedPaths,
            issues: issues,
            unapprovedURLs: unapprovedURLs,
            consumedApprovedKeys: consumedApprovedKeys,
            hasChanges: hasChanges
        )
    }

    private nonisolated static func computeFolderReconcileDiff(
        folderURL: URL,
        currentFiles: [SXMMetadata],
        currentSpectra: [SpectroscopyFile],
        currentIssues: [ScanIssue],
        knownSizes: [String: UInt64],
        pendingWatcherKeys: Set<String>,
        approvedWatcherKeys: Set<String>,
        suppressedKeys: Set<String>,
        fromWatcher: Bool,
        parser: SXMParser,
        spectroscopyParser: SpectroscopyParser
    ) throws -> ReconcileScanDiff {
        try Task.checkCancellation()
        let directoryURLs = try FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        var diskSXMURLs: [URL] = []
        var diskDATURLs: [URL] = []
        for url in directoryURLs {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true { continue }
            switch url.pathExtension.lowercased() {
            case "sxm":
                diskSXMURLs.append(url.standardizedFileURL)
            case "dat":
                diskDATURLs.append(url.standardizedFileURL)
            default:
                continue
            }
        }
        diskSXMURLs.sort(by: SXMScanPathOrdering.orderedBefore)
        diskDATURLs.sort(by: SXMScanPathOrdering.orderedBefore)

        let sxmPass = try reconcileDirectoryEntries(
            urls: diskSXMURLs,
            currentItems: currentFiles,
            pathOf: \.path,
            modifiedTimeOf: \.modifiedTime,
            knownSizes: knownSizes,
            pendingWatcherKeys: pendingWatcherKeys,
            approvedWatcherKeys: approvedWatcherKeys,
            suppressedKeys: suppressedKeys,
            fromWatcher: fromWatcher,
            loadItem: { url, existing in
                if fromWatcher { try parser.validateCompleteness(url) }
                let loaded = try parser.loadMetadata(url)
                guard let existing else { return loaded }
                return SXMMetadata(
                    id: existing.id,
                    path: loaded.path,
                    filename: loaded.filename,
                    header: loaded.header,
                    recordedTime: loaded.recordedTime,
                    modifiedTime: loaded.modifiedTime,
                    pixels: loaded.pixels,
                    scanRange: loaded.scanRange,
                    scanOffset: loaded.scanOffset,
                    scanAngle: loaded.scanAngle,
                    scanDir: loaded.scanDir,
                    zControllerOn: loaded.zControllerOn,
                    channels: loaded.channels,
                    defaultChannel: loaded.defaultChannel
                )
            },
            makeIssue: { url, error in
                ScanIssue(file: url, stage: .sxmMetadata, reason: error.localizedDescription)
            }
        )

        let datPass = try reconcileDirectoryEntries(
            urls: diskDATURLs,
            currentItems: currentSpectra,
            pathOf: \.path,
            modifiedTimeOf: \.modifiedTime,
            knownSizes: knownSizes,
            pendingWatcherKeys: pendingWatcherKeys,
            approvedWatcherKeys: approvedWatcherKeys,
            suppressedKeys: suppressedKeys,
            fromWatcher: fromWatcher,
            loadItem: { url, existing in
                let loaded = try spectroscopyParser.loadHeader(url)
                guard let existing else { return loaded }
                return SpectroscopyFile(
                    id: existing.id,
                    path: loaded.path,
                    filename: loaded.filename,
                    kind: loaded.kind,
                    experiment: loaded.experiment,
                    experimentIdentity: loaded.experimentIdentity,
                    modifiedTime: loaded.modifiedTime,
                    savedTime: loaded.savedTime,
                    position: loaded.position,
                    xLabel: loaded.xLabel,
                    yLabel: loaded.yLabel,
                    colorIndex: loaded.colorIndex,
                    curve: loaded.curve
                )
            },
            makeIssue: { url, error in
                let badLineCount: Int?
                if case .insufficientValidRows(_, _, let count) = error as? SpectroscopyParserError {
                    badLineCount = count
                } else {
                    badLineCount = nil
                }
                return ScanIssue(
                    file: url,
                    stage: .spectroscopyFile,
                    reason: error.localizedDescription,
                    badLineCount: badLineCount
                )
            }
        )

        var mergedKnownSizes = sxmPass.knownSizes
        for (key, size) in datPass.knownSizes {
            mergedKnownSizes[key] = size
        }

        let survivingDiskKeys = sxmPass.seenKeys.union(datPass.seenKeys)
        let reloadedOrHealthyKeys = sxmPass.reloadedOrHealthyKeys.union(datPass.reloadedOrHealthyKeys)
        let retainedIssues = currentIssues.filter { issue in
            let key = DatasetFolderWatcher.canonicalPathKey(issue.file)
            return survivingDiskKeys.contains(key) && !reloadedOrHealthyKeys.contains(key)
        }
        let nextScanIssues = retainedIssues + sxmPass.issues + datPass.issues

        return ReconcileScanDiff(
            nextSXMFiles: sxmPass.items,
            nextSpectra: datPass.items,
            nextKnownSizesByKey: mergedKnownSizes,
            nextScanIssues: nextScanIssues,
            removedSXMFiles: sxmPass.removedItems,
            modifiedSXMPaths: sxmPass.modifiedPaths,
            removedSXMPaths: sxmPass.removedItems.map { $0.path.standardizedFileURL.path },
            modifiedDATPaths: datPass.modifiedPaths,
            removedDATPaths: datPass.removedItems.map { $0.path.standardizedFileURL.path },
            unapprovedCandidateURLs: sxmPass.unapprovedURLs + datPass.unapprovedURLs,
            consumedApprovedKeys: sxmPass.consumedApprovedKeys + datPass.consumedApprovedKeys,
            hasChanges: sxmPass.hasChanges || datPass.hasChanges
        )
    }

    private nonisolated static func collectKnownFileSizes(
        sxmFiles: [SXMMetadata],
        spectra: [SpectroscopyFile]
    ) -> [String: UInt64] {
        var sizes: [String: UInt64] = Dictionary(minimumCapacity: sxmFiles.count + spectra.count)
        for file in sxmFiles {
            if let probe = DatasetFolderWatcher.probeFile(at: file.path) {
                sizes[DatasetFolderWatcher.canonicalPathKey(file.path)] = probe.fileSize
            }
        }
        for spectrum in spectra {
            if let probe = DatasetFolderWatcher.probeFile(at: spectrum.path) {
                sizes[DatasetFolderWatcher.canonicalPathKey(spectrum.path)] = probe.fileSize
            }
        }
        return sizes
    }

    internal func createFolderBookmark(for folderURL: URL) async throws -> Data? {
        let bookmarker = folderBookmarker
        return try await runDetachedCancellable(priority: .utility) {
            try bookmarker.createBookmark(for: folderURL)
        }
    }

    internal func resolveFolderBookmark(_ bookmark: Data) async throws -> FolderBookmarkResolution? {
        let bookmarker = folderBookmarker
        return try await runDetachedCancellable(priority: .utility) {
            try bookmarker.resolveBookmark(bookmark)
        }
    }

    internal func existingDirectory(at url: URL) -> URL? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            return nil
        }
        return url.standardizedFileURL
    }

    internal func existingSecurityScopedDirectory(at url: URL) -> URL? {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        return existingDirectory(at: url)
    }

    internal func firstAvailableExampleFolder() -> URL? {
#if DEBUG
        let appParent = Bundle.main.bundleURL.deletingLastPathComponent()
        let workspaceParent = appParent.deletingLastPathComponent()
        let cwd = URL(
            fileURLWithPath: FileManager.default.currentDirectoryPath,
            isDirectory: true
        )
        let baseDirectories = [
            workspaceParent,
            appParent,
            cwd,
            cwd.appendingPathComponent("..").standardizedFileURL,
            cwd.appendingPathComponent("../..").standardizedFileURL,
            cwd.appendingPathComponent("../../..").standardizedFileURL,
        ]
        let relativeCandidates = [
            "examples/example-graph",
            "examples",
            "example-graph",
            "example",
        ]
        let candidates = baseDirectories.flatMap { base in
            relativeCandidates.map { base.appendingPathComponent($0).standardizedFileURL }
        }
        return candidates.lazy.compactMap(existingDirectory(at:)).first
#else
        return nil
#endif
    }

    internal func stopSecurityScopedFolderAccess() {
        guard let securityScopedFolderURL else { return }
        securityScopedFolderURL.stopAccessingSecurityScopedResource()
        self.securityScopedFolderURL = nil
    }

    internal static func fileListAccessoryView(
        _ text: String,
        lineCount: Int
    ) -> NSView {
        let width: CGFloat = 380
        let height = min(220, max(64, CGFloat(lineCount) * 18 + 18))
        let scrollView = NSScrollView(
            frame: NSRect(x: 0, y: 0, width: width, height: height)
        )
        scrollView.borderType = .bezelBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true

        let textView = NSTextView(
            frame: NSRect(x: 0, y: 0, width: width, height: height)
        )
        textView.string = text
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView
        return scrollView
    }
}
