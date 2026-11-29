import AppKit
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

@Observable
@MainActor
public final class SelectionController {
    private struct ActionPresentationCache {
        let selectedIDs: Set<SXMMetadata.ID>
        let visibleFilesVersion: UInt64
        let value: SelectionActionPresentation<SXMMetadata.ID>
    }

    private struct SelectedFilesCache {
        let selectedIDs: Set<SXMMetadata.ID>
        let visibleFilesVersion: UInt64
        let inventoryRevision: UInt64
        let value: [SXMMetadata]
    }

    public var selection = SelectionState<SXMMetadata.ID>() {
        didSet {
            invalidateSelectionDerivedCaches()
            onMenuStateInvalidated?()
        }
    }
    public internal(set) var gridNavigationColumnCount = 1
    public internal(set) var lastSelectionTrigger: SelectionTrigger = .programmatic
    public internal(set) var scrollRevealRequestID = UUID()

    @ObservationIgnored internal var pendingGridNavigationColumnCount: Int?
    @ObservationIgnored private let dataset: DatasetSessionController

    @ObservationIgnored private var indexedInventoryRevision: UInt64?
    @ObservationIgnored private var cachedFileByID: [SXMMetadata.ID: SXMMetadata] = [:]
    @ObservationIgnored private var indexedVisibleFilesVersion: UInt64?
    @ObservationIgnored private var cachedVisibleIDs: [SXMMetadata.ID] = []
    @ObservationIgnored private var cachedVisibleIndexByID: [SXMMetadata.ID: Int] = [:]
    @ObservationIgnored private var cachedActionPresentation: ActionPresentationCache?
    @ObservationIgnored private var cachedSelectedFiles: SelectedFilesCache?

    @ObservationIgnored internal var modeProvider: (() -> BrowserMode)?
    @ObservationIgnored internal var displayItemsProvider: (() -> [GridDisplayItem])?
    @ObservationIgnored internal var defersGeometryProvider: (() -> Bool)?
    @ObservationIgnored internal var commitFilenameSearchProvider: (() -> Void)?
    @ObservationIgnored internal var onPrimarySelectionChanged: (
        (
            _ previousPrimaryID: SXMMetadata.ID?,
            _ trigger: SelectionTrigger,
            _ resetScale: Bool
        ) -> Void
    )?
    @ObservationIgnored internal var onMenuStateInvalidated: (() -> Void)?

    public init(dataset: DatasetSessionController) {
        self.dataset = dataset
    }

    // MARK: - Versioned O(1) Indices & Derived Selection State

    public var fileByID: [SXMMetadata.ID: SXMMetadata] {
        syncFileIndexIfNeeded()
        return cachedFileByID
    }

    public var visibleIDs: [SXMMetadata.ID] {
        syncVisibleIndexIfNeeded()
        return cachedVisibleIDs
    }

    public var visibleIndexByID: [SXMMetadata.ID: Int] {
        syncVisibleIndexIfNeeded()
        return cachedVisibleIndexByID
    }

    public var selectedID: SXMMetadata.ID? {
        selection.primaryID
    }

    public var selectedIDs: Set<SXMMetadata.ID> {
        selection.selectedIDs
    }

    public var selectedFile: SXMMetadata? {
        guard let selectedID = selection.primaryID else { return nil }
        return fileByID[selectedID]
    }

    public func file(for id: SXMMetadata.ID?) -> SXMMetadata? {
        guard let id else { return nil }
        return fileByID[id]
    }

    public func visibleIndex(of id: SXMMetadata.ID) -> Int? {
        visibleIndexByID[id]
    }

    public var selectionActionPresentation: SelectionActionPresentation<SXMMetadata.ID> {
        let currentSelectedIDs = selection.selectedIDs
        if currentSelectedIDs.isEmpty {
            return SelectionActionPresentation(visibleIDs: [], selectedIDs: [])
        }
        let currentVisibleIDs = visibleIDs
        let version = dataset.visibleFilesVersion
        if let cached = cachedActionPresentation,
           cached.visibleFilesVersion == version,
           cached.selectedIDs == currentSelectedIDs {
            return cached.value
        }

        let value: SelectionActionPresentation<SXMMetadata.ID>
        if currentSelectedIDs.count == 1, let onlyID = currentSelectedIDs.first {
            let singleVisible = cachedVisibleIndexByID[onlyID] != nil ? [onlyID] : []
            value = SelectionActionPresentation(
                visibleIDs: singleVisible,
                selectedIDs: currentSelectedIDs
            )
        } else {
            value = SelectionActionPresentation(
                visibleIDs: currentVisibleIDs,
                selectedIDs: currentSelectedIDs
            )
        }
        cachedActionPresentation = ActionPresentationCache(
            selectedIDs: currentSelectedIDs,
            visibleFilesVersion: version,
            value: value
        )
        return value
    }

    public var selectedFiles: [SXMMetadata] {
        let currentSelectedIDs = selection.selectedIDs
        guard !currentSelectedIDs.isEmpty else { return [] }
        let map = fileByID
        let presentation = selectionActionPresentation
        let visibleVersion = dataset.visibleFilesVersion
        let inventoryRev = dataset.inventoryRevision
        if let cached = cachedSelectedFiles,
           cached.selectedIDs == currentSelectedIDs,
           cached.visibleFilesVersion == visibleVersion,
           cached.inventoryRevision == inventoryRev {
            return cached.value
        }
        let resolved = presentation.orderedIDs.compactMap { map[$0] }
        cachedSelectedFiles = SelectedFilesCache(
            selectedIDs: currentSelectedIDs,
            visibleFilesVersion: visibleVersion,
            inventoryRevision: inventoryRev,
            value: resolved
        )
        return resolved
    }

    public var selectedCount: Int {
        selectionActionPresentation.orderedIDs.count
    }

    public var selectedPositionText: String {
        let ids = visibleIDs
        guard !ids.isEmpty,
              let selectedID = selection.primaryID,
              let index = cachedVisibleIndexByID[selectedID] else {
            return "0 / 0"
        }
        return "\(index + 1) / \(ids.count)"
    }

    // MARK: - Selection Actions

    public func clear(trigger: SelectionTrigger = .programmatic) {
        lastSelectionTrigger = trigger
        guard selection != SelectionState<SXMMetadata.ID>() else { return }
        let previousPrimaryID = selection.primaryID
        selection.clear()
        if previousPrimaryID != selection.primaryID {
            onPrimarySelectionChanged?(previousPrimaryID, trigger, true)
        }
    }

    public func select(
        _ file: SXMMetadata,
        tagContext: UUID? = nil,
        trigger: SelectionTrigger = .programmatic
    ) {
        dataset.activateTagContextIfNeeded(tagContext)
        updateSelection(trigger: trigger, requestRevealIfUnchanged: true) { state, ids in
            if cachedVisibleIndexByID[file.id] != nil {
                state.selectOnly(file.id, in: [file.id])
            } else {
                state.selectOnly(file.id, in: ids)
            }
        }
    }

    public func select(
        _ file: SXMMetadata,
        modifiers: NSEvent.ModifierFlags,
        tagContext: UUID? = nil,
        trigger: SelectionTrigger = .pointer
    ) {
        dataset.activateTagContextIfNeeded(tagContext)
        let relevantModifiers = modifiers.intersection([.command, .shift])
        if relevantModifiers.contains(.shift) {
            updateSelection(trigger: trigger) { state, ids in
                state.selectRange(to: file.id, in: ids)
            }
        } else if relevantModifiers.contains(.command) {
            updateSelection(trigger: trigger) { state, ids in
                state.toggle(file.id, in: ids)
            }
        } else {
            select(file, tagContext: tagContext, trigger: trigger)
        }
    }

    public func selectAll() {
        if let textResponder = NSApp?.keyWindow?.firstResponder as? NSText {
            textResponder.selectAll(nil)
            return
        }
        let ids = visibleIDs
        guard !ids.isEmpty else {
            dataset.presentToast(
                title: "No files to select",
                message: "Open a folder or adjust your search filter first.",
                severity: .information
            )
            return
        }
        updateSelection(trigger: .programmatic) { state, currentIDs in
            state.selectAll(in: currentIDs)
        }
        dataset.status = "Selected \(selectedIDs.count) files."
    }

    public func jumpToFilenameSearch() {
        commitFilenameSearchProvider?()
        let query = dataset.appliedFilenameSearch.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !query.isEmpty else { return }

        let list = dataset.visibleFiles
        guard !list.isEmpty else {
            dataset.reportValidationRejection(
                title: "No matching files",
                message: "No file matching \"\(query)\".",
                severity: .information
            )
            return
        }
        let currentIndex = selection.primaryID.flatMap { visibleIndex(of: $0) } ?? -1
        let orderedIndices = Array((currentIndex + 1)..<list.count)
            + Array(0...max(currentIndex, 0))

        guard let matchIndex = orderedIndices.first else {
            dataset.reportValidationRejection(
                title: "No matching files",
                message: "No file matching \"\(query)\".",
                severity: .information
            )
            return
        }

        select(list[matchIndex], trigger: .programmatic)
        dataset.status = "Selected \(list[matchIndex].filename)"
    }

    public func canStepSelection(by delta: Int) -> Bool {
        guard delta != 0, let primaryID = selection.primaryID else {
            return false
        }
        let ids = visibleIDs
        guard let currentIndex = cachedVisibleIndexByID[primaryID] else {
            return false
        }
        let (targetIndex, overflowed) = currentIndex.addingReportingOverflow(delta)
        return !overflowed && ids.indices.contains(targetIndex)
    }

    public func stepSelection(
        _ delta: Int,
        extendingSelection: Bool = false,
        trigger: SelectionTrigger = .programmatic
    ) {
        guard delta != 0,
              let primaryID = selection.primaryID else {
            return
        }
        let ids = visibleIDs
        guard let currentIndex = cachedVisibleIndexByID[primaryID] else {
            return
        }
        let (targetIndex, overflowed) = currentIndex.addingReportingOverflow(delta)
        guard !overflowed, ids.indices.contains(targetIndex) else {
            return
        }
        let targetID = ids[targetIndex]
        updateSelection(trigger: trigger, requestRevealIfUnchanged: true) { state, currentIDs in
            if extendingSelection {
                state.selectRange(to: targetID, in: currentIDs)
            } else {
                state.selectOnly(targetID, in: [targetID])
            }
        }
    }

    public func moveSelectionForArrow(
        _ direction: GridNavigationDirection,
        extendingSelection: Bool = false,
        isRepeat: Bool = false
    ) {
        let trigger = SelectionTrigger.keyboard(isRepeat: isRepeat)
        let currentMode = modeProvider?() ?? .grid
        switch currentMode {
        case .single:
            switch direction {
            case .left, .up:
                stepSelection(
                    -1,
                    extendingSelection: extendingSelection,
                    trigger: trigger
                )
            case .right, .down:
                stepSelection(
                    1,
                    extendingSelection: extendingSelection,
                    trigger: trigger
                )
            }
        case .grid:
            let items = displayItemsProvider?()
                ?? dataset.visibleFiles.map(GridDisplayItem.sxm)
            let itemFileIDs: [SXMMetadata.ID?] = items.map { item in
                switch item {
                case .sxm(let file):
                    return file.id
                case .spectroscopy:
                    return nil
                }
            }
            guard let targetID = AdaptiveGridNavigation.targetFileID(
                from: selectedID,
                direction: direction,
                columnCount: gridNavigationColumnCount,
                itemFileIDs: itemFileIDs
            ) else {
                return
            }
            updateSelection(trigger: trigger, requestRevealIfUnchanged: true) { state, currentIDs in
                if extendingSelection {
                    state.selectRange(to: targetID, in: currentIDs)
                } else {
                    state.selectOnly(targetID, in: [targetID])
                }
            }
        }
    }

    public func jumpToBoundary(
        start: Bool,
        extendingSelection: Bool = false
    ) {
        let ids = visibleIDs
        guard let targetID = start ? ids.first : ids.last else { return }
        updateSelection(
            trigger: .keyboard(isRepeat: false),
            requestRevealIfUnchanged: true
        ) { state, currentIDs in
            if extendingSelection {
                state.selectRange(to: targetID, in: currentIDs)
            } else {
                state.selectOnly(targetID, in: [targetID])
            }
        }
    }

    public func stepPage(
        forward: Bool,
        extendingSelection: Bool = false
    ) {
        let ids = visibleIDs
        guard !ids.isEmpty else { return }
        let currentMode = modeProvider?() ?? .grid
        let pageStride = currentMode == .single
            ? 1
            : max(1, gridNavigationColumnCount * 3)
        let delta = forward ? pageStride : -pageStride
        let currentIndex: Int
        if let primaryID = selection.primaryID,
           let idx = cachedVisibleIndexByID[primaryID] {
            currentIndex = idx
        } else {
            currentIndex = forward ? -1 : ids.count
        }
        let targetIndex = max(0, min(ids.count - 1, currentIndex + delta))
        let targetID = ids[targetIndex]
        updateSelection(
            trigger: .keyboard(isRepeat: false),
            requestRevealIfUnchanged: true
        ) { state, currentIDs in
            if extendingSelection {
                state.selectRange(to: targetID, in: currentIDs)
            } else {
                state.selectOnly(targetID, in: [targetID])
            }
        }
    }

    public func contextFiles(
        containing file: SXMMetadata,
        tagContext: UUID? = nil
    ) -> [SXMMetadata] {
        let scopedFiles: [SXMMetadata]
        if let tagContext {
            guard dataset.tags.contains(where: { $0.id == tagContext }),
                  dataset.activeDatasetSession != nil else {
                return []
            }
            scopedFiles = dataset.visibleFiles(forTagID: tagContext)
            guard scopedFiles.contains(where: { $0.id == file.id }) else {
                return []
            }
        } else {
            scopedFiles = dataset.visibleFiles
        }
        return selectedIDs.contains(file.id)
            ? scopedFiles.filter { selectedIDs.contains($0.id) }
            : [file]
    }

    public func ensureSelectionIsVisible(
        fallbackToFirst: Bool = true,
        trigger: SelectionTrigger = .programmatic
    ) {
        updateSelection(trigger: trigger) { state, currentIDs in
            state.reconcile(with: currentIDs, fallbackToFirst: fallbackToFirst)
        }
    }

    public func setGridNavigationColumnCount(_ value: Int) {
        let normalized = max(1, value)
        if defersGeometryProvider?() == true {
            pendingGridNavigationColumnCount = normalized
            return
        }
        guard gridNavigationColumnCount != normalized else { return }
        gridNavigationColumnCount = normalized
    }

    internal func flushPendingGridNavigationColumnCount() {
        guard let columns = pendingGridNavigationColumnCount else { return }
        pendingGridNavigationColumnCount = nil
        setGridNavigationColumnCount(columns)
    }

    internal func updateSelection(
        resetScale: Bool = true,
        trigger: SelectionTrigger = .programmatic,
        requestRevealIfUnchanged: Bool = false,
        _ mutation: (
            inout SelectionState<SXMMetadata.ID>,
            [SXMMetadata.ID]
        ) -> Void
    ) {
        var updatedSelection = selection
        mutation(&updatedSelection, visibleIDs)
        commitSelection(
            updatedSelection,
            resetScale: resetScale,
            trigger: trigger,
            requestRevealIfUnchanged: requestRevealIfUnchanged
        )
    }

    internal func commitSelection(
        _ updatedSelection: SelectionState<SXMMetadata.ID>,
        resetScale: Bool,
        trigger: SelectionTrigger = .programmatic,
        requestRevealIfUnchanged: Bool = false
    ) {
        lastSelectionTrigger = trigger
        let previousPrimaryID = selection.primaryID
        let selectionChanged = selection != updatedSelection
        if selectionChanged {
            selection = updatedSelection
        }
        if (selectionChanged || requestRevealIfUnchanged), selection.primaryID != nil {
            switch trigger {
            case .pointer:
                break
            case .keyboard, .programmatic:
                scrollRevealRequestID = UUID()
            }
        }
        guard selectionChanged, previousPrimaryID != selection.primaryID else {
            return
        }
        onPrimarySelectionChanged?(previousPrimaryID, trigger, resetScale)
    }

    // MARK: - X-04 Selection Restoration & Persistence

    @discardableResult
    internal func restoreInitialSelection(
        explicitSelectedPath: URL?,
        session: ActiveDatasetSession?,
        userDefaults: UserDefaults
    ) -> Bool {
        let ids = visibleIDs
        guard !ids.isEmpty else {
            clear()
            return false
        }

        if let explicitSelectedPath {
            let standardizedTarget = explicitSelectedPath.standardizedFileURL
            if let droppedFile = dataset.files.first(where: {
                $0.path.standardizedFileURL == standardizedTarget
            }) {
                var state = selection
                state.selectOnly(droppedFile.id, in: ids)
                commitSelection(
                    state,
                    resetScale: true,
                    trigger: .programmatic,
                    requestRevealIfUnchanged: true
                )
                return true
            }
        }

        if let session,
           let savedRaw = userDefaults.string(
               forKey: Self.lastSelectedRelativePathDefaultsKey(
                   datasetID: session.datasetID
               )
           ),
           let relPath = try? DatasetRelativePath(savedRaw, requiring: .sxm),
           let restoredID = session.pathIndex.sxmID(for: relPath),
           cachedVisibleIndexByID[restoredID] != nil {
            var state = selection
            state.selectOnly(restoredID, in: [restoredID])
            commitSelection(
                state,
                resetScale: true,
                trigger: .programmatic,
                requestRevealIfUnchanged: true
            )
            return false
        }

        if let firstID = dataset.sortedFiles.first?.id {
            var state = selection
            state.selectOnly(firstID, in: ids)
            commitSelection(
                state,
                resetScale: true,
                trigger: .programmatic,
                requestRevealIfUnchanged: true
            )
        }
        return false
    }

    internal func persistLastSelectedPathIfNeeded(
        session: ActiveDatasetSession?,
        userDefaults: UserDefaults
    ) {
        guard dataset.datasetLoadState == .ready,
              let session,
              let selectedID = selection.primaryID,
              let relativePath = session.pathIndex.sxmPath(for: selectedID) else {
            return
        }
        userDefaults.set(
            relativePath.rawValue,
            forKey: Self.lastSelectedRelativePathDefaultsKey(
                datasetID: session.datasetID
            )
        )
    }

    internal static func lastSelectedRelativePathDefaultsKey(datasetID: UUID) -> String {
        "\(BrowserDefaults.lastSelectedRelativePathByDataset)."
            + datasetID.uuidString.lowercased()
    }

    // MARK: - Index Synchronization

    private func syncFileIndexIfNeeded() {
        let currentFiles = dataset.files
        let rev = dataset.inventoryRevision
        guard indexedInventoryRevision != rev else { return }
        var map: [SXMMetadata.ID: SXMMetadata] = Dictionary(
            minimumCapacity: currentFiles.count
        )
        for file in currentFiles where map[file.id] == nil {
            map[file.id] = file
        }
        cachedFileByID = map
        indexedInventoryRevision = rev
        cachedSelectedFiles = nil
    }

    private func syncVisibleIndexIfNeeded() {
        let currentVisible = dataset.visibleFiles
        let version = dataset.visibleFilesVersion
        guard indexedVisibleFilesVersion != version else { return }
        var ids: [SXMMetadata.ID] = []
        ids.reserveCapacity(currentVisible.count)
        var indexMap: [SXMMetadata.ID: Int] = Dictionary(
            minimumCapacity: currentVisible.count
        )
        for (index, file) in currentVisible.enumerated() {
            ids.append(file.id)
            if indexMap[file.id] == nil {
                indexMap[file.id] = index
            }
        }
        cachedVisibleIDs = ids
        cachedVisibleIndexByID = indexMap
        indexedVisibleFilesVersion = version
        invalidateSelectionDerivedCaches()
    }

    private func invalidateSelectionDerivedCaches() {
        cachedActionPresentation = nil
        cachedSelectedFiles = nil
    }
}
