import AppKit
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

public struct DeletedFileUndoSnapshot: Sendable {
    public let file: SXMMetadata
    public let originalURL: URL
    public let trashedURL: URL
    public let relativePath: DatasetRelativePath?
    public let memberTagIDs: [UUID]
    public let manualAssociations: [DatasetManualAssociationV1]
    public let spectrumAxisPreferences: [SpectrumAxisPreferenceV1]

    public init(
        file: SXMMetadata,
        originalURL: URL,
        trashedURL: URL,
        relativePath: DatasetRelativePath?,
        memberTagIDs: [UUID],
        manualAssociations: [DatasetManualAssociationV1],
        spectrumAxisPreferences: [SpectrumAxisPreferenceV1]
    ) {
        self.file = file
        self.originalURL = originalURL
        self.trashedURL = trashedURL
        self.relativePath = relativePath
        self.memberTagIDs = memberTagIDs
        self.manualAssociations = manualAssociations
        self.spectrumAxisPreferences = spectrumAxisPreferences
    }
}

@MainActor
private final class DeletionHistoryBatch: NSObject {
    let expectedSessionID: UUID?
    let historyGeneration: UInt64
    var snapshots: [DeletedFileUndoSnapshot]

    init(
        expectedSessionID: UUID?,
        historyGeneration: UInt64,
        snapshots: [DeletedFileUndoSnapshot]
    ) {
        self.expectedSessionID = expectedSessionID
        self.historyGeneration = historyGeneration
        self.snapshots = snapshots
        super.init()
    }
}

@Observable
@MainActor
public final class TagAndDeletionController {
    @ObservationIgnored internal var activeDeleteOperationID: UUID?
    @ObservationIgnored public var confirmDeletion: @MainActor ([SXMMetadata]) async -> Bool = { targets in
        await TagAndDeletionController.runDeletionConfirmationAlert(for: targets)
    }
    @ObservationIgnored public var trashFile: @Sendable (URL) throws -> URL? = { url in
        var trashedURL: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashedURL)
        return trashedURL as URL?
    }
    @ObservationIgnored public var presentDeletionResultAlert: @MainActor ([String], [String]) -> Void = { trashedNames, failedNames in
        TagAndDeletionController.runDeletionResultAlert(
            trashedNames: trashedNames,
            failedNames: failedNames
        )
    }
    @ObservationIgnored public var fallbackUndoManager = UndoManager()
    @ObservationIgnored private var undoHistoryGeneration: UInt64 = 0
    @ObservationIgnored private var installedHeadlessUndoHook = false
    @ObservationIgnored private var retainedUndoBatches: [DeletionHistoryBatch] = []

    public var activeUndoManager: UndoManager? {
        dataset.hostWindow?.undoManager ?? fallbackUndoManager
    }

    @ObservationIgnored private let dataset: DatasetSessionController
    @ObservationIgnored private let selection: SelectionController
    @ObservationIgnored private let viewer: ImageViewerController
    @ObservationIgnored private let spectroscopy: SpectroscopyController
    @ObservationIgnored private let thumbnails: ThumbnailPipeline
    @ObservationIgnored private let curvePipeline: SpectroscopyCurvePipeline

    public init(
        dataset: DatasetSessionController,
        selection: SelectionController,
        viewer: ImageViewerController,
        spectroscopy: SpectroscopyController,
        thumbnails: ThumbnailPipeline,
        curvePipeline: SpectroscopyCurvePipeline
    ) {
        self.dataset = dataset
        self.selection = selection
        self.viewer = viewer
        self.spectroscopy = spectroscopy
        self.thumbnails = thumbnails
        self.curvePipeline = curvePipeline
        self.confirmDeletion = { [weak dataset] targets in
            await TagAndDeletionController.runDeletionConfirmationAlert(
                for: targets,
                hostWindow: dataset?.hostWindow
            )
        }
        self.presentDeletionResultAlert = { [weak dataset] trashedNames, failedNames in
            TagAndDeletionController.runDeletionResultAlert(
                trashedNames: trashedNames,
                failedNames: failedNames,
                hostWindow: dataset?.hostWindow
            )
        }
    }

    internal func clearUndoHistory() {
        undoHistoryGeneration &+= 1
        fallbackUndoManager.removeAllActions()
        retainedUndoBatches.removeAll()
        if installedHeadlessUndoHook {
            dataset.onUndoLastDeletionRequested = nil
            installedHeadlessUndoHook = false
        }
    }

    internal func clearAutoInstalledHeadlessUndoHookIfNeeded() {
        guard installedHeadlessUndoHook else { return }
        dataset.onUndoLastDeletionRequested = nil
        installedHeadlessUndoHook = false
    }

    // MARK: - Sidebar & Tag Context Actions

    public func setSidebarMode(_ mode: SidebarMode) {
        if mode == .tag, dataset.activeDatasetSession == nil {
            dataset.sidebarMode = .all
            dataset.activeTagID = nil
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            selection.ensureSelectionIsVisible()
            return
        }
        dataset.sidebarMode = mode
        if mode == .all {
            dataset.activeTagID = nil
            selection.ensureSelectionIsVisible()
        } else if let activeTagID = dataset.activeTagID,
                  dataset.tags.contains(where: { $0.id == activeTagID }) {
            selectTag(activeTagID)
        } else if let firstTagID = dataset.tags.first?.id {
            selectTag(firstTagID)
        } else {
            selection.ensureSelectionIsVisible()
        }
    }

    public func addTagToSelection(_ tagID: UUID) {
        addTag(tagID, to: selection.selectedFiles)
    }

    public func removeTagFromSelection(_ tagID: UUID) {
        removeTag(tagID, from: selection.selectedFiles)
    }

    public func removableTagsForSelection() -> [DatasetTagV1] {
        guard let session = dataset.activeDatasetSession else { return [] }
        let selectedPaths = Set(
            selection.selectedFiles.compactMap {
                session.pathIndex.sxmPath(for: $0.id)
            }
        )
        guard !selectedPaths.isEmpty else { return [] }
        return dataset.tags.filter {
            !Set($0.sxmPaths).intersection(selectedPaths).isEmpty
        }
    }

    public func promptForNewTagForSelection() {
        guard let first = selection.selectedFiles.first else {
            dataset.reportValidationRejection(
                title: "No files selected",
                message: "Select one or more files before creating a tag.",
                severity: .information
            )
            return
        }
        promptForNewTag(
            toContextContaining: first,
            tagContext: dataset.sidebarMode == .tag ? dataset.activeTagID : nil
        )
    }

    // MARK: - X-03 Option+1..9 Quick Tagging

    public func toggleTag(atSlot index: Int) {
        guard let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }
        guard (0..<9).contains(index), dataset.tags.indices.contains(index) else {
            let message = dataset.tags.isEmpty
                ? "Create a tag first to use Option+1–9 quick tagging."
                : "Tag slot \(index + 1) is empty (dataset has \(dataset.tags.count) tag\(dataset.tags.count == 1 ? "" : "s"))."
            dataset.reportValidationRejection(
                title: "Tag slot \(index + 1) unavailable",
                message: message,
                severity: .information
            )
            return
        }
        let targetFiles = selection.selectedFiles
        guard !targetFiles.isEmpty else {
            dataset.reportValidationRejection(
                title: "No files selected",
                message: "Select one or more files to toggle “\(dataset.tags[index].name)”.",
                severity: .information
            )
            return
        }

        let tag = dataset.tags[index]
        let paths = targetFiles.compactMap { session.pathIndex.sxmPath(for: $0.id) }
        guard !paths.isEmpty else {
            dataset.reportValidationRejection(
                title: "File paths unavailable",
                message: "Selected files could not be resolved in the dataset index.",
                severity: .warning
            )
            return
        }

        let pathSet = Set(paths)
        let existingSet = Set(tag.sxmPaths)
        let shouldRemove = paths.allSatisfy { existingSet.contains($0) }
        let tagID = tag.id

        if shouldRemove {
            let successMessage = paths.count == 1
                ? "Removed \(targetFiles[0].filename) from \(tag.name)."
                : "Removed \(paths.count) files from \(tag.name)."
            performTagMutation(
                successMessage: successMessage,
                toastTitle: "Removed tag “\(tag.name)”"
            ) { record in
                guard let storedTag = record.tags.first(where: { $0.id == tagID }) else {
                    throw DatasetMetadataValidationError.tagNotFound(tagID)
                }
                try record.replaceTagMembers(
                    id: tagID,
                    with: storedTag.sxmPaths.filter { !pathSet.contains($0) }
                )
            }
        } else {
            let addedCount = pathSet.subtracting(existingSet).count
            let successMessage = addedCount == 1
                ? "Added 1 file to \(tag.name)."
                : "Added \(addedCount) files to \(tag.name)."
            performTagMutation(
                expandingTagID: tagID,
                successMessage: successMessage,
                toastTitle: "Added tag “\(tag.name)”"
            ) { record in
                guard let storedTag = record.tags.first(where: { $0.id == tagID }) else {
                    throw DatasetMetadataValidationError.tagNotFound(tagID)
                }
                try record.replaceTagMembers(
                    id: tagID,
                    with: storedTag.sxmPaths + paths
                )
            }
        }
    }

    // MARK: - Context File Operations & Deletion

    public func deleteSelectedFiles() {
        let targets = selection.selectedFiles
        guard !targets.isEmpty else {
            dataset.reportValidationRejection(
                title: "No files selected",
                message: "Select one or more files to move to Trash.",
                severity: .information
            )
            return
        }
        Task {
            await performDeleteFiles(targets)
        }
    }

    public func deleteFilesForContext(
        containing file: SXMMetadata,
        tagContext: UUID? = nil
    ) {
        let targets = selection.contextFiles(containing: file, tagContext: tagContext)
        Task {
            await performDeleteFiles(targets)
        }
    }

    public func canDeleteFilesForContext(
        containing file: SXMMetadata,
        tagContext: UUID? = nil
    ) -> Bool {
        !dataset.isMetadataBusy
            && !selection.contextFiles(containing: file, tagContext: tagContext).isEmpty
    }

    public func revealInFinderForContext(
        containing file: SXMMetadata,
        tagContext: UUID? = nil
    ) {
        let urls = selection.contextFiles(containing: file, tagContext: tagContext).map(\.path)
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    public func openFilesForContext(
        containing file: SXMMetadata,
        tagContext: UUID? = nil
    ) {
        selection.select(file, tagContext: tagContext, trigger: .programmatic)
        viewer.setMode(.single)
    }

    public func addTag(
        _ tagID: UUID,
        toContextContaining file: SXMMetadata,
        tagContext: UUID? = nil
    ) {
        guard dataset.activeDatasetSession != nil else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let targetFiles = selection.contextFiles(containing: file, tagContext: tagContext)
        guard !targetFiles.isEmpty else {
            dataset.reportValidationRejection(
                title: "Tag context unavailable",
                message: "The tag context is no longer available.",
                severity: .warning
            )
            return
        }
        addTag(tagID, to: targetFiles)
    }

    public func removableTagsForContext(
        containing file: SXMMetadata,
        tagContext: UUID? = nil
    ) -> [DatasetTagV1] {
        guard let session = dataset.activeDatasetSession else { return [] }
        let targetPaths = Set(
            selection.contextFiles(containing: file, tagContext: tagContext)
                .compactMap { session.pathIndex.sxmPath(for: $0.id) }
        )
        guard !targetPaths.isEmpty else { return [] }
        return dataset.tags.filter { tag in
            !Set(tag.sxmPaths).intersection(targetPaths).isEmpty
        }
    }

    public func removeTag(
        _ tagID: UUID,
        fromContextContaining file: SXMMetadata,
        tagContext: UUID? = nil
    ) {
        guard dataset.activeDatasetSession != nil else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let targetFiles = selection.contextFiles(containing: file, tagContext: tagContext)
        guard !targetFiles.isEmpty else {
            dataset.reportValidationRejection(
                title: "Tag context unavailable",
                message: "The tag context is no longer available.",
                severity: .warning
            )
            return
        }
        removeTag(tagID, from: targetFiles)
    }

    public func promptForNewTag(
        toContextContaining file: SXMMetadata? = nil,
        tagContext: UUID? = nil
    ) {
        guard dataset.canModifyTags else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let expectedSessionID = dataset.currentSessionID
        let alert = NSAlert()
        alert.messageText = file == nil ? "Create Tag" : "Create and Add Tag"
        alert.informativeText = "Enter a tag name."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Tag name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        Self.presentAlert(alert, for: dataset.hostWindow) { [weak self] response in
            guard let self,
                  response == .alertFirstButtonReturn,
                  self.dataset.currentSessionID == expectedSessionID else {
                return
            }
            guard self.dataset.canModifyTags else {
                self.dataset.reportValidationRejection(
                    title: "Tag metadata unavailable",
                    message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                    severity: .warning
                )
                return
            }
            let name = self.normalizedTagName(field.stringValue)
            guard !name.isEmpty else {
                self.dataset.reportValidationRejection(
                    title: "Invalid tag name",
                    message: "Enter a non-empty tag name.",
                    severity: .warning
                )
                return
            }

            if let file {
                let targetFiles = self.selection.contextFiles(containing: file, tagContext: tagContext)
                guard !targetFiles.isEmpty else {
                    self.dataset.reportValidationRejection(
                        title: "Tag context unavailable",
                        message: "The tag context is no longer available.",
                        severity: .warning
                    )
                    return
                }
                self.createTag(named: name, adding: targetFiles)
            } else {
                self.createTag(named: name, adding: [])
            }
        }
    }

    public func promptToRenameTag(_ tagID: UUID) {
        guard dataset.canModifyTags,
              let tag = dataset.tags.first(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }

        let expectedSessionID = dataset.currentSessionID
        let alert = NSAlert()
        alert.messageText = "Rename Tag"
        alert.informativeText = "Enter a new name for \(tag.name)."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = tag.name
        field.placeholderString = "Tag name"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        Self.presentAlert(alert, for: dataset.hostWindow) { [weak self] response in
            guard let self,
                  response == .alertFirstButtonReturn,
                  self.dataset.currentSessionID == expectedSessionID else {
                return
            }
            guard self.dataset.canModifyTags else {
                self.dataset.reportValidationRejection(
                    title: "Tag metadata unavailable",
                    message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                    severity: .warning
                )
                return
            }
            self.renameTag(id: tagID, to: field.stringValue)
        }
    }

    public func renameTag(id tagID: UUID, to name: String) {
        guard dataset.activeDatasetSession != nil,
              dataset.tags.contains(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        performTagMutation(successMessage: "Tag renamed.") { record in
            try record.renameTag(id: tagID, to: name)
        }
    }

    public func deleteTag(id tagID: UUID) {
        guard dataset.canModifyTags,
              let tag = dataset.tags.first(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }

        let expectedSessionID = dataset.currentSessionID
        let alert = NSAlert()
        alert.messageText = "Delete Tag “\(tag.name)”?"
        alert.informativeText = "This only deletes the tag. No files will be deleted."
        alert.alertStyle = .warning
        let deleteButton = alert.addButton(withTitle: "Delete")
        deleteButton.hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")

        Self.presentAlert(alert, for: dataset.hostWindow) { [weak self] response in
            guard let self,
                  response == .alertFirstButtonReturn,
                  self.dataset.currentSessionID == expectedSessionID else {
                return
            }
            guard self.dataset.canModifyTags,
                  let currentTag = self.dataset.tags.first(where: { $0.id == tagID }) else {
                self.dataset.reportValidationRejection(
                    title: "Tag metadata unavailable",
                    message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                    severity: .warning
                )
                return
            }
            let activeTagResolution: MissingActiveTagResolution =
                self.dataset.activeTagID == tagID
                ? .preferred(
                    TagPresentationProjection.successorTagID(
                        afterDeleting: tagID,
                        from: self.dataset.tags
                    )
                )
                : .firstAvailable
            self.performTagMutation(
                activeTagResolution: activeTagResolution,
                successMessage: "Deleted tag \(currentTag.name)."
            ) { record in
                guard record.deleteTag(id: tagID) != nil else {
                    throw DatasetMetadataValidationError.tagNotFound(tagID)
                }
            }
        }
    }

    public func sortTagsByName() {
        guard dataset.activeDatasetSession != nil else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }
        performTagMutation(successMessage: "Sorted tags A–Z.") { record in
            record.sortTagsByName()
        }
    }

    public func moveTag(sourceID: UUID, toTargetID targetID: UUID) {
        guard dataset.activeDatasetSession != nil else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }

        let currentPlan: TagReorderPlan
        do {
            currentPlan = try TagReorderPlan.make(
                sourceID: sourceID,
                targetID: targetID,
                tags: dataset.tags
            )
        } catch {
            dataset.reportValidationRejection(
                title: "Tag reorder failed",
                message: error.localizedDescription,
                severity: .warning
            )
            return
        }
        guard currentPlan != .noChange else {
            dataset.reportValidationRejection(
                title: "Tag order unchanged",
                message: "Tag order unchanged.",
                severity: .information
            )
            return
        }

        performTagMutation(successMessage: "Reordered tags.") { record in
            switch try TagReorderPlan.make(
                sourceID: sourceID,
                targetID: targetID,
                tags: record.tags
            ) {
            case .noChange:
                return
            case .move(let verifiedSourceID, let destinationIndex):
                try record.moveTag(id: verifiedSourceID, to: destinationIndex)
            }
        }
    }

    public func moveTag(
        fromDropData data: Data,
        typeIdentifier: String,
        toTargetID targetID: UUID
    ) {
        do {
            let payload = try TagDropPayload(
                data: data,
                typeIdentifier: typeIdentifier
            )
            moveTag(sourceID: payload.tagID, toTargetID: targetID)
        } catch {
            dataset.reportValidationRejection(
                title: "Tag drop rejected",
                message: error.localizedDescription,
                severity: .warning
            )
        }
    }

    public func toggleTagExpansion(_ tagID: UUID) {
        guard let session = dataset.activeDatasetSession,
              dataset.tags.contains(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        if dataset.expandedTagIDs.contains(tagID) {
            dataset.expandedTagIDs.remove(tagID)
        } else {
            dataset.expandedTagIDs.insert(tagID)
        }
        dataset.saveExpandedTagIDs(for: session.datasetID)
    }

    public func selectTag(_ tagID: UUID) {
        guard let tag = dataset.tags.first(where: { $0.id == tagID }),
              let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        dataset.sidebarMode = .tag
        dataset.activeTagID = tagID
        dataset.expandedTagIDs.insert(tagID)
        dataset.saveExpandedTagIDs(for: session.datasetID)

        let tagFiles = dataset.files(forTagID: tagID)
        selection.ensureSelectionIsVisible(fallbackToFirst: true, trigger: .programmatic)
        dataset.status = "Showing \(tagFiles.count) files in \(tag.name)."
    }

    public func performDeleteFiles(_ targets: [SXMMetadata]) async {
        guard !targets.isEmpty else { return }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Operation in progress",
                message: "Wait for the current metadata operation before deleting files.",
                severity: .warning
            )
            return
        }

        let expectedSessionID = dataset.currentSessionID
        guard await confirmDeletion(targets) else { return }
        guard dataset.currentSessionID == expectedSessionID else { return }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Operation in progress",
                message: "Wait for the current metadata operation before deleting files.",
                severity: .warning
            )
            return
        }

        let operationID = UUID()
        activeDeleteOperationID = operationID
        dataset.isDeletingFiles = true
        let suppressionTokens = dataset.beginSuppressingWatcher(for: targets.map(\.path))
        await trashFilesAndReconcile(
            targets: targets,
            expectedSessionID: expectedSessionID,
            operationID: operationID,
            suppressionTokens: suppressionTokens,
            existingBatch: nil,
            undoManager: activeUndoManager
        )
    }

    private struct PreDeleteMetadataSnapshot {
        let file: SXMMetadata
        let originalURL: URL
        let relativePath: DatasetRelativePath?
        let memberTagIDs: [UUID]
        let manualAssociations: [DatasetManualAssociationV1]
        let spectrumAxisPreferences: [SpectrumAxisPreferenceV1]
    }

    private struct TrashExecutionOutcome: Sendable {
        let trashedItems: [(id: SXMMetadata.ID, path: URL, filename: String, trashedURL: URL?)]
        let failedNames: [String]
    }

    private func capturePreDeleteSnapshots(for targets: [SXMMetadata]) -> [SXMMetadata.ID: PreDeleteMetadataSnapshot] {
        let session = dataset.activeDatasetSession
        let record = session?.verifiedRecord
        var map: [SXMMetadata.ID: PreDeleteMetadataSnapshot] = Dictionary(minimumCapacity: targets.count)
        for file in targets {
            let relPath = session?.pathIndex.sxmPath(for: file.id)
            let memberTagIDs: [UUID]
            let manualAssociations: [DatasetManualAssociationV1]
            let axisPreferences: [SpectrumAxisPreferenceV1]
            if let relPath, let record {
                memberTagIDs = record.tags.filter { $0.sxmPaths.contains(relPath) }.map(\.id)
                manualAssociations = record.manualAssociations.filter { $0.sxmPath == relPath }
                axisPreferences = record.spectrumAxisPreferences.filter { $0.key.sxmPath == relPath }
            } else {
                memberTagIDs = []
                manualAssociations = []
                axisPreferences = []
            }
            map[file.id] = PreDeleteMetadataSnapshot(
                file: file,
                originalURL: file.path,
                relativePath: relPath,
                memberTagIDs: memberTagIDs,
                manualAssociations: manualAssociations,
                spectrumAxisPreferences: axisPreferences
            )
        }
        return map
    }

    private func finishDeleteOperation(
        id operationID: UUID,
        suppressionTokens: [String: UUID]
    ) {
        if activeDeleteOperationID == operationID {
            activeDeleteOperationID = nil
            dataset.isDeletingFiles = false
        }
        dataset.endSuppressingWatcher(tokens: suppressionTokens)
    }

    private func trashFilesAndReconcile(
        targets: [SXMMetadata],
        expectedSessionID: UUID?,
        operationID: UUID,
        suppressionTokens: [String: UUID],
        existingBatch: DeletionHistoryBatch?,
        undoManager: UndoManager?
    ) async {
        defer {
            finishDeleteOperation(id: operationID, suppressionTokens: suppressionTokens)
        }

        let preSnapshots = capturePreDeleteSnapshots(for: targets)
        dataset.status = targets.count == 1
            ? "Moving 1 file to Trash..."
            : "Moving \(targets.count) files to Trash..."

        let workItems = targets.map { (id: $0.id, path: $0.path, filename: $0.filename) }
        let trash = trashFile
        let outcome = await Task.detached(priority: .userInitiated) {
            var trashedItems: [(id: SXMMetadata.ID, path: URL, filename: String, trashedURL: URL?)] = []
            var failedNames: [String] = []
            for item in workItems {
                do {
                    let trashedURL = try trash(item.path)
                    trashedItems.append((id: item.id, path: item.path, filename: item.filename, trashedURL: trashedURL))
                } catch {
                    failedNames.append(item.filename)
                }
            }
            return TrashExecutionOutcome(trashedItems: trashedItems, failedNames: failedNames)
        }.value

        guard dataset.currentSessionID == expectedSessionID else {
            if let existingBatch {
                existingBatch.snapshots = []
                removeUndoRegistration(for: existingBatch, from: undoManager)
            }
            return
        }

        let trashedIDs = Set(outcome.trashedItems.map(\.id))
        let trashedPaths = outcome.trashedItems.map(\.path)
        let trashedNames = outcome.trashedItems.map(\.filename)

        for path in trashedPaths {
            removeCachedData(for: path, clearThumbnails: false)
        }
        if !trashedPaths.isEmpty {
            dataset.removeKnownFileSizes(for: trashedPaths)
            thumbnails.invalidate(
                standardizedPaths: trashedPaths.map {
                    $0.standardizedFileURL.path
                }
            )
        }

        guard !trashedIDs.isEmpty else {
            if let existingBatch {
                existingBatch.snapshots = []
                removeUndoRegistration(for: existingBatch, from: undoManager)
            }
            dataset.status = outcome.failedNames.isEmpty
                ? "No files deleted."
                : "Could not delete \(outcome.failedNames.count) files."
            if !outcome.failedNames.isEmpty {
                _ = dataset.presentBanner(
                    title: "Files could not be moved to Trash",
                    message:
                        "\(outcome.failedNames.count) file"
                        + (outcome.failedNames.count == 1 ? "" : "s")
                        + " could not be deleted.",
                    severity: .error
                )
                presentDeletionResultAlert([], outcome.failedNames)
            }
            return
        }

        let undoSnapshots: [DeletedFileUndoSnapshot] = outcome.trashedItems.compactMap { item in
            guard let trashedURL = item.trashedURL,
                  let preSnapshot = preSnapshots[item.id] else {
                return nil
            }
            return DeletedFileUndoSnapshot(
                file: preSnapshot.file,
                originalURL: preSnapshot.originalURL,
                trashedURL: trashedURL,
                relativePath: preSnapshot.relativePath,
                memberTagIDs: preSnapshot.memberTagIDs,
                manualAssociations: preSnapshot.manualAssociations,
                spectrumAxisPreferences: preSnapshot.spectrumAxisPreferences
            )
        }

        let oldVisibleIDs = selection.visibleIDs
        let deletedFiles = targets.filter { trashedIDs.contains($0.id) }
        dataset.files.removeAll { trashedIDs.contains($0.id) }
        dataset.datasetInventoryRevisionID = UUID()

        await cleanupMetadataAfterDeletion(
            deletedFiles: deletedFiles,
            expectedSessionID: expectedSessionID
        )
        guard dataset.currentSessionID == expectedSessionID else {
            if let existingBatch {
                existingBatch.snapshots = []
                removeUndoRegistration(for: existingBatch, from: undoManager)
            }
            return
        }

        spectroscopy.restoreManualSpectrumAssociations()
        spectroscopy.rebuildSpectrumGroups()

        var updatedSelection = selection.selection
        updatedSelection.reconcileAfterRemoval(
            removedIDs: trashedIDs,
            oldVisibleIDs: oldVisibleIDs,
            newVisibleIDs: selection.visibleIDs
        )
        selection.commitSelection(
            updatedSelection,
            resetScale: true,
            trigger: .programmatic
        )

        let undoable: Bool
        if let existingBatch {
            existingBatch.snapshots = undoSnapshots
            if undoSnapshots.isEmpty {
                removeUndoRegistration(for: existingBatch, from: undoManager)
                undoable = false
            } else {
                undoable = undoManager != nil
            }
        } else if !undoSnapshots.isEmpty, let undoManager {
            let batch = DeletionHistoryBatch(
                expectedSessionID: expectedSessionID,
                historyGeneration: undoHistoryGeneration,
                snapshots: undoSnapshots
            )
            registerUndo(for: batch, on: undoManager)
            undoable = true
        } else {
            undoable = false
        }

        if undoable, dataset.hostWindow == nil, dataset.onUndoLastDeletionRequested == nil {
            dataset.onUndoLastDeletionRequested = { [weak self] in
                self?.activeUndoManager?.undo()
            }
            installedHeadlessUndoHook = true
        }

        let deletedText = trashedIDs.count == 1
            ? "Moved 1 file to Trash."
            : "Moved \(trashedIDs.count) files to Trash."
        dataset.status = outcome.failedNames.isEmpty
            ? deletedText
            : "\(deletedText) Could not delete \(outcome.failedNames.count)."
        if outcome.failedNames.isEmpty {
            dataset.presentToast(
                title: "Moved to Trash",
                message:
                    "\(trashedIDs.count) file"
                    + (trashedIDs.count == 1 ? "" : "s"),
                actions: undoable ? [.undoLastDeletion] : []
            )
        } else {
            _ = dataset.presentBanner(
                title: "Some files could not be moved to Trash",
                message:
                    "\(trashedIDs.count) succeeded; "
                    + "\(outcome.failedNames.count) failed.",
                severity: .warning
            )
            presentDeletionResultAlert(trashedNames, outcome.failedNames)
        }
    }

    private func retainUndoBatch(_ batch: DeletionHistoryBatch) {
        if !retainedUndoBatches.contains(where: { $0 === batch }) {
            retainedUndoBatches.append(batch)
        }
    }

    private func removeUndoRegistration(
        for batch: DeletionHistoryBatch,
        from undoManager: UndoManager?
    ) {
        undoManager?.removeAllActions(withTarget: batch)
        retainedUndoBatches.removeAll { $0 === batch }
    }

    private func registerUndo(
        for batch: DeletionHistoryBatch,
        on undoManager: UndoManager
    ) {
        retainUndoBatch(batch)
        undoManager.registerUndo(withTarget: batch) { [weak self] registeredBatch in
            MainActor.assumeIsolated {
                self?.handleUndo(batch: registeredBatch, on: undoManager)
            }
        }
        undoManager.setActionName(
            batch.snapshots.count == 1
                ? "Move “\(batch.snapshots[0].file.filename)” to Trash"
                : "Move \(batch.snapshots.count) Files to Trash"
        )
    }

    private func registerRedo(
        for batch: DeletionHistoryBatch,
        on undoManager: UndoManager
    ) {
        retainUndoBatch(batch)
        undoManager.registerUndo(withTarget: batch) { [weak self] registeredBatch in
            MainActor.assumeIsolated {
                self?.handleRedo(batch: registeredBatch, on: undoManager)
            }
        }
        undoManager.setActionName(
            batch.snapshots.count == 1
                ? "Move “\(batch.snapshots[0].file.filename)” to Trash"
                : "Move \(batch.snapshots.count) Files to Trash"
        )
    }

    private func handleUndo(
        batch: DeletionHistoryBatch,
        on undoManager: UndoManager
    ) {
        guard undoHistoryGeneration == batch.historyGeneration,
              dataset.currentSessionID == batch.expectedSessionID,
              !batch.snapshots.isEmpty else {
            return
        }
        guard !dataset.isMetadataBusy else {
            registerUndo(for: batch, on: undoManager)
            dataset.reportValidationRejection(
                title: "Operation in progress",
                message: "Wait for the current metadata operation before undoing deletion.",
                severity: .warning
            )
            return
        }

        registerRedo(for: batch, on: undoManager)

        let operationID = UUID()
        activeDeleteOperationID = operationID
        dataset.isDeletingFiles = true
        let suppressionTokens = dataset.beginSuppressingWatcher(
            for: batch.snapshots.map(\.originalURL)
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeUndo(
                batch: batch,
                operationID: operationID,
                suppressionTokens: suppressionTokens,
                undoManager: undoManager
            )
        }
    }

    private func handleRedo(
        batch: DeletionHistoryBatch,
        on undoManager: UndoManager
    ) {
        guard undoHistoryGeneration == batch.historyGeneration,
              dataset.currentSessionID == batch.expectedSessionID,
              !batch.snapshots.isEmpty else {
            return
        }
        guard !dataset.isMetadataBusy else {
            registerRedo(for: batch, on: undoManager)
            dataset.reportValidationRejection(
                title: "Operation in progress",
                message: "Wait for the current metadata operation before redoing deletion.",
                severity: .warning
            )
            return
        }

        registerUndo(for: batch, on: undoManager)

        let operationID = UUID()
        activeDeleteOperationID = operationID
        dataset.isDeletingFiles = true
        let targets = batch.snapshots.map(\.file)
        let suppressionTokens = dataset.beginSuppressingWatcher(
            for: targets.map(\.path)
        )
        Task { @MainActor [weak self] in
            guard let self else { return }
            await self.trashFilesAndReconcile(
                targets: targets,
                expectedSessionID: batch.expectedSessionID,
                operationID: operationID,
                suppressionTokens: suppressionTokens,
                existingBatch: batch,
                undoManager: undoManager
            )
        }
    }

    private func executeUndo(
        batch: DeletionHistoryBatch,
        operationID: UUID,
        suppressionTokens: [String: UUID],
        undoManager: UndoManager
    ) async {
        defer {
            finishDeleteOperation(id: operationID, suppressionTokens: suppressionTokens)
        }

        let snapshots = batch.snapshots
        dataset.status = snapshots.count == 1
            ? "Restoring 1 file from Trash..."
            : "Restoring \(snapshots.count) files from Trash..."

        let moveOutcome = await Task.detached(priority: .userInitiated) {
            var restored: [DeletedFileUndoSnapshot] = []
            var failedDetails: [String] = []
            for snapshot in snapshots {
                if FileManager.default.fileExists(atPath: snapshot.originalURL.path) {
                    failedDetails.append("\(snapshot.file.filename) (a file with this name already exists)")
                    continue
                }
                do {
                    try FileManager.default.moveItem(at: snapshot.trashedURL, to: snapshot.originalURL)
                    restored.append(snapshot)
                } catch {
                    failedDetails.append("\(snapshot.file.filename) (\(error.localizedDescription))")
                }
            }
            return (restored: restored, failedDetails: failedDetails)
        }.value

        guard undoHistoryGeneration == batch.historyGeneration,
              dataset.currentSessionID == batch.expectedSessionID else {
            batch.snapshots = []
            removeUndoRegistration(for: batch, from: undoManager)
            return
        }

        let restoredSnapshots = moveOutcome.restored
        guard !restoredSnapshots.isEmpty else {
            batch.snapshots = []
            removeUndoRegistration(for: batch, from: undoManager)
            let message = moveOutcome.failedDetails.joined(separator: "; ")
            dataset.status = "Could not restore deleted files."
            _ = dataset.presentBanner(
                title: "Could not undo deletion",
                message: message.isEmpty ? "The trashed files are no longer available." : message,
                severity: .error
            )
            return
        }

        batch.snapshots = restoredSnapshots
        let restoredURLs = restoredSnapshots.map(\.originalURL)
        dataset.recordKnownFileSizes(for: restoredURLs)

        let existingKeys = Set(dataset.files.map { DatasetFolderWatcher.canonicalPathKey($0.path) })
        let filesToInsert = restoredSnapshots.map(\.file).filter {
            !existingKeys.contains(DatasetFolderWatcher.canonicalPathKey($0.path))
        }
        if !filesToInsert.isEmpty {
            dataset.files.append(contentsOf: filesToInsert)
        }
        dataset.datasetInventoryRevisionID = UUID()

        await restoreMetadataAfterUndo(
            restoredSnapshots: restoredSnapshots,
            expectedSessionID: batch.expectedSessionID,
            expectedHistoryGeneration: batch.historyGeneration
        )
        guard undoHistoryGeneration == batch.historyGeneration,
              dataset.currentSessionID == batch.expectedSessionID else {
            return
        }

        spectroscopy.restoreManualSpectrumAssociations()
        spectroscopy.rebuildSpectrumGroups()

        let restoredPaths = restoredURLs.map { $0.standardizedFileURL.path }
        for url in restoredURLs {
            removeCachedData(for: url, clearThumbnails: false)
        }
        thumbnails.invalidate(standardizedPaths: restoredPaths)

        if let primaryFile = restoredSnapshots.first?.file {
            selection.updateSelection(
                trigger: .programmatic,
                requestRevealIfUnchanged: true
            ) { state, visibleIDs in
                state.selectOnly(primaryFile.id, in: visibleIDs)
            }
        }

        if moveOutcome.failedDetails.isEmpty {
            let text = restoredSnapshots.count == 1
                ? "Restored \(restoredSnapshots[0].file.filename) from Trash."
                : "Restored \(restoredSnapshots.count) files from Trash."
            dataset.status = text
            dataset.presentToast(
                title: "Restored from Trash",
                message:
                    "\(restoredSnapshots.count) file"
                    + (restoredSnapshots.count == 1 ? "" : "s")
            )
        } else {
            dataset.status = "Restored \(restoredSnapshots.count) file(s); \(moveOutcome.failedDetails.count) failed."
            _ = dataset.presentBanner(
                title: "Some files could not be restored",
                message: moveOutcome.failedDetails.joined(separator: "; "),
                severity: .warning
            )
        }
    }

    private func cleanupMetadataAfterDeletion(
        deletedFiles: [SXMMetadata],
        expectedSessionID: UUID?
    ) async {
        guard !deletedFiles.isEmpty,
              let session = dataset.activeDatasetSession,
              let folderURL = dataset.folder else {
            return
        }
        let deletedPaths = Set(deletedFiles.compactMap {
            session.pathIndex.sxmPath(for: $0.id)
        })

        var updatedRecord = session.verifiedRecord
        if !deletedPaths.isEmpty {
            let updatedAt = Date()
            do {
                updatedRecord = try await dataset.metadataStore.updateDataset(
                    id: session.datasetID
                ) { record in
                    for tag in record.tags {
                        try record.replaceTagMembers(
                            id: tag.id,
                            with: tag.sxmPaths.filter { !deletedPaths.contains($0) }
                        )
                    }
                    let remainingAssociations = record.manualAssociations.filter {
                        !deletedPaths.contains($0.sxmPath)
                    }
                    if remainingAssociations != record.manualAssociations {
                        try record.replaceManualAssociations(
                            with: remainingAssociations,
                            updatedAt: updatedAt
                        )
                    }
                    let remainingAxisPreferences = record.spectrumAxisPreferences.filter {
                        !deletedPaths.contains($0.key.sxmPath)
                    }
                    if remainingAxisPreferences != record.spectrumAxisPreferences {
                        try record.replaceSpectrumAxisPreferences(
                            with: remainingAxisPreferences,
                            updatedAt: updatedAt
                        )
                    }
                }
            } catch {
                guard dataset.currentSessionID == expectedSessionID else { return }
                _ = dataset.presentBanner(
                    title: "Files were deleted, but tag metadata cleanup failed",
                    message: error.localizedDescription,
                    severity: .error,
                    actions: dataset.shouldPresentMetadataWarning ? [.showMetadataDetails] : []
                )
            }
        }

        guard dataset.currentSessionID == expectedSessionID else { return }
        activateRebuiltSession(
            baseSession: session,
            folderURL: folderURL,
            verifiedRecord: updatedRecord,
            indexFailureTitle: "Files were deleted, but dataset index update failed"
        )
    }

    private func restoreMetadataAfterUndo(
        restoredSnapshots: [DeletedFileUndoSnapshot],
        expectedSessionID: UUID?,
        expectedHistoryGeneration: UInt64
    ) async {
        guard let session = dataset.activeDatasetSession,
              let folderURL = dataset.folder else {
            return
        }

        let hasAnyMetadataToRestore = restoredSnapshots.contains {
            $0.relativePath != nil
                && (!$0.memberTagIDs.isEmpty
                    || !$0.manualAssociations.isEmpty
                    || !$0.spectrumAxisPreferences.isEmpty)
        }

        var updatedRecord = session.verifiedRecord
        if hasAnyMetadataToRestore {
            let updatedAt = Date()
            do {
                updatedRecord = try await dataset.metadataStore.updateDataset(
                    id: session.datasetID
                ) { record in
                    for snapshot in restoredSnapshots {
                        guard let relPath = snapshot.relativePath else { continue }
                        for tagID in snapshot.memberTagIDs {
                            guard let existingTag = record.tags.first(where: { $0.id == tagID }) else {
                                continue
                            }
                            if !existingTag.sxmPaths.contains(relPath) {
                                try record.replaceTagMembers(
                                    id: tagID,
                                    with: existingTag.sxmPaths + [relPath]
                                )
                            }
                        }
                    }

                    let restoredAssociations = restoredSnapshots.flatMap(\.manualAssociations)
                    if !restoredAssociations.isEmpty {
                        let existingDATPaths = Set(record.manualAssociations.map(\.datPath))
                        let additions = restoredAssociations.filter { !existingDATPaths.contains($0.datPath) }
                        if !additions.isEmpty {
                            try record.replaceManualAssociations(
                                with: record.manualAssociations + additions,
                                updatedAt: updatedAt
                            )
                        }
                    }

                    let restoredPreferences = restoredSnapshots.flatMap(\.spectrumAxisPreferences)
                    if !restoredPreferences.isEmpty {
                        let existingKeys = Set(record.spectrumAxisPreferences.map(\.key))
                        let additions = restoredPreferences.filter { !existingKeys.contains($0.key) }
                        if !additions.isEmpty {
                            try record.replaceSpectrumAxisPreferences(
                                with: record.spectrumAxisPreferences + additions,
                                updatedAt: updatedAt
                            )
                        }
                    }
                }
            } catch {
                guard undoHistoryGeneration == expectedHistoryGeneration,
                      dataset.currentSessionID == expectedSessionID else {
                    return
                }
                _ = dataset.presentBanner(
                    title: "Files were restored, but metadata restoration failed",
                    message: error.localizedDescription,
                    severity: .warning
                )
            }
        }

        guard undoHistoryGeneration == expectedHistoryGeneration,
              dataset.currentSessionID == expectedSessionID else {
            return
        }
        activateRebuiltSession(
            baseSession: session,
            folderURL: folderURL,
            verifiedRecord: updatedRecord,
            indexFailureTitle: "Files were restored, but dataset index update failed"
        )
    }

    private func activateRebuiltSession(
        baseSession: ActiveDatasetSession,
        folderURL: URL,
        verifiedRecord: DatasetRecordV1,
        indexFailureTitle: String
    ) {
        do {
            let pathIndex = try DatasetPathIndex(
                folderURL: folderURL,
                sxmFiles: dataset.files,
                spectroscopyFiles: dataset.spectra
            )
            let updatedSession = try ActiveDatasetSession(
                sessionID: baseSession.sessionID,
                datasetID: baseSession.datasetID,
                folderURL: baseSession.folderURL,
                verifiedRecord: verifiedRecord,
                pathIndex: pathIndex
            )
            if dataset.datasetSessionGate.activate(updatedSession) {
                dataset.activeDatasetSession = updatedSession
                dataset.publishUpdatedTagPresentation(
                    tags: updatedSession.verifiedRecord.tags,
                    expandingTagID: nil,
                    activeTagResolution: .firstAvailable,
                    datasetID: updatedSession.datasetID
                )
            }
        } catch {
            _ = dataset.presentBanner(
                title: indexFailureTitle,
                message: error.localizedDescription,
                severity: .warning
            )
        }
    }

    internal func removeCachedData(for url: URL, clearThumbnails: Bool = true) {
        let path = url.standardizedFileURL.path
        viewer.renderCoordinator.removeMatrixEntries(forStandardizedPath: path)
        viewer.removeFrequencyShiftBoundsEntries(forStandardizedPath: path)
        curvePipeline.invalidate(standardizedPaths: [path])
        if selection.selectedFile?.path.standardizedFileURL.path == path {
            viewer.renderCoordinator.discardProcessedData()
        }
        if clearThumbnails {
            thumbnails.invalidate(standardizedPath: path)
        }
    }

    // MARK: - Internal Tag Mutations

    internal func createTag(
        named rawName: String,
        adding targetFiles: [SXMMetadata]
    ) {
        let name = normalizedTagName(rawName)
        guard !name.isEmpty else {
            dataset.reportValidationRejection(
                title: "Invalid tag name",
                message: "Enter a non-empty tag name.",
                severity: .warning
            )
            return
        }
        guard let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let paths = targetFiles.compactMap {
            session.pathIndex.sxmPath(for: $0.id)
        }
        let tagID = UUID()
        let successMessage: String
        if paths.isEmpty {
            successMessage = "Created tag \(name)."
        } else {
            successMessage =
                "Created \(name) and added \(paths.count) file"
                + (paths.count == 1 ? "." : "s.")
        }
        performTagMutation(
            expandingTagID: tagID,
            successMessage: successMessage
        ) { record in
            _ = try record.createTag(
                id: tagID,
                name: name,
                sxmPaths: paths
            )
        }
    }

    internal func addTag(_ tagID: UUID, to targetFiles: [SXMMetadata]) {
        guard let session = dataset.activeDatasetSession,
              let tag = dataset.tags.first(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let paths = targetFiles.compactMap {
            session.pathIndex.sxmPath(for: $0.id)
        }
        guard !paths.isEmpty else {
            dataset.reportValidationRejection(
                title: "No files selected",
                message: "Select one or more files to add the tag.",
                severity: .information
            )
            return
        }
        let additions = Set(paths).subtracting(tag.sxmPaths)
        let addedCount = additions.count
        guard addedCount > 0 else {
            dataset.expandedTagIDs.insert(tagID)
            dataset.saveExpandedTagIDs(for: session.datasetID)
            dataset.reportValidationRejection(
                title: "Already tagged",
                message: "The selected files are already in \(tag.name).",
                severity: .information
            )
            return
        }
        let successMessage = addedCount == 1
            ? "Added 1 file to \(tag.name)."
            : "Added \(addedCount) files to \(tag.name)."
        performTagMutation(
            expandingTagID: tagID,
            successMessage: successMessage
        ) { record in
            guard let storedTag = record.tags.first(where: { $0.id == tagID }) else {
                throw DatasetMetadataValidationError.tagNotFound(tagID)
            }
            try record.replaceTagMembers(
                id: tagID,
                with: storedTag.sxmPaths + paths
            )
        }
    }

    internal func removeTag(_ tagID: UUID, from targetFiles: [SXMMetadata]) {
        guard let session = dataset.activeDatasetSession,
              let tag = dataset.tags.first(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let pathsToRemove = Set(targetFiles.compactMap {
            session.pathIndex.sxmPath(for: $0.id)
        })
        guard !pathsToRemove.isEmpty else {
            dataset.reportValidationRejection(
                title: "No files selected",
                message: "Select one or more files to remove the tag.",
                severity: .information
            )
            return
        }
        let removedCount = Set(tag.sxmPaths).intersection(pathsToRemove).count
        guard removedCount > 0 else {
            dataset.reportValidationRejection(
                title: "Not in tag",
                message: "The selected files are not in \(tag.name).",
                severity: .information
            )
            return
        }
        let successMessage = removedCount == 1
            ? "Removed 1 file from \(tag.name)."
            : "Removed \(removedCount) files from \(tag.name)."
        performTagMutation(successMessage: successMessage) { record in
            guard let storedTag = record.tags.first(where: { $0.id == tagID }) else {
                throw DatasetMetadataValidationError.tagNotFound(tagID)
            }
            try record.replaceTagMembers(
                id: tagID,
                with: storedTag.sxmPaths.filter { !pathsToRemove.contains($0) }
            )
        }
    }

    internal func performTagMutation(
        expandingTagID: UUID? = nil,
        activeTagResolution: MissingActiveTagResolution = .firstAvailable,
        successMessage: String? = nil,
        toastTitle: String = "Metadata updated",
        failurePrefix: String = "Tag metadata could not be updated",
        mutation: @escaping @Sendable (
            inout DatasetRecordV1
        ) throws -> Void
    ) {
        dataset.performMetadataMutation(
            unavailableMessage: DatasetSessionController.metadataUnavailableForTagChangesMessage,
            successMessage: successMessage,
            toastTitle: toastTitle,
            failurePrefix: failurePrefix,
            mutation: mutation,
            onVerified: { [weak self] updatedSession in
                guard let self else { return }
                dataset.publishUpdatedTagPresentation(
                    tags: updatedSession.verifiedRecord.tags,
                    expandingTagID: expandingTagID,
                    activeTagResolution: activeTagResolution,
                    datasetID: updatedSession.datasetID
                )
            }
        )
    }

    // MARK: - Alerts

    internal static func presentAlert(
        _ alert: NSAlert,
        for hostWindow: NSWindow?,
        completion: @escaping @MainActor (NSApplication.ModalResponse) -> Void
    ) {
        if let hostWindow {
            alert.beginSheetModal(for: hostWindow) { response in
                Task { @MainActor in
                    completion(response)
                }
            }
        } else {
            completion(alert.runModal())
        }
    }

    internal static func presentAlert(
        _ alert: NSAlert,
        for hostWindow: NSWindow?
    ) async -> NSApplication.ModalResponse {
        if let hostWindow {
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: hostWindow) { response in
                    continuation.resume(returning: response)
                }
            }
        }
        return alert.runModal()
    }

    internal static func makeDeletionConfirmationAlert(for targets: [SXMMetadata]) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = targets.count == 1
            ? "Move “\(targets[0].filename)” to Trash?"
            : "Move \(targets.count) SXM files to Trash?"
        alert.informativeText =
            "The original file\(targets.count == 1 ? "" : "s") will be moved to the system Trash."
        alert.alertStyle = .warning
        alert.accessoryView = DatasetSessionController.fileListAccessoryView(
            targets.map(\.filename).joined(separator: "\n"),
            lineCount: targets.count
        )
        let cancelButton = alert.addButton(withTitle: "Cancel")
        cancelButton.keyEquivalent = "\r"
        let moveButton = alert.addButton(withTitle: "Move to Trash")
        moveButton.hasDestructiveAction = true
        return alert
    }

    internal static func runDeletionConfirmationAlert(
        for targets: [SXMMetadata],
        hostWindow: NSWindow? = nil
    ) async -> Bool {
        let alert = makeDeletionConfirmationAlert(for: targets)
        let response = await presentAlert(alert, for: hostWindow)
        return response == .alertSecondButtonReturn
    }

    internal static func runDeletionResultAlert(
        trashedNames: [String],
        failedNames: [String],
        hostWindow: NSWindow? = nil
    ) {
        let resultAlert = NSAlert()
        resultAlert.alertStyle = failedNames.isEmpty ? .informational : .warning
        resultAlert.messageText = trashedNames.isEmpty
            ? "Files could not be deleted"
            : "Some files could not be deleted"
        resultAlert.informativeText = "Successful and failed files are listed separately."

        var sections: [String] = []
        if !trashedNames.isEmpty {
            sections.append(
                "Moved to Trash (\(trashedNames.count))\n"
                    + trashedNames.joined(separator: "\n")
            )
        }
        if !failedNames.isEmpty {
            sections.append(
                "Could not delete (\(failedNames.count))\n"
                    + failedNames.joined(separator: "\n")
            )
        }
        let lineCount = trashedNames.count + failedNames.count + sections.count
        resultAlert.accessoryView = DatasetSessionController.fileListAccessoryView(
            sections.joined(separator: "\n\n"),
            lineCount: lineCount
        )
        resultAlert.addButton(withTitle: "OK")
        presentAlert(resultAlert, for: hostWindow) { _ in }
    }

    private func normalizedTagName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
