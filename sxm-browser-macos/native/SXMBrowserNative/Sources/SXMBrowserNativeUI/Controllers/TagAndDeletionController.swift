import AppKit
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

@Observable
@MainActor
public final class TagAndDeletionController {
    @ObservationIgnored internal var activeDeleteOperationID: UUID?
    @ObservationIgnored public var confirmDeletion: @MainActor ([SXMMetadata]) -> Bool = { targets in
        TagAndDeletionController.runDeletionConfirmationAlert(for: targets)
    }
    @ObservationIgnored public var trashFile: @Sendable (URL) throws -> Void = { url in
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
    }
    @ObservationIgnored public var presentDeletionResultAlert: @MainActor ([String], [String]) -> Void = { trashedNames, failedNames in
        TagAndDeletionController.runDeletionResultAlert(
            trashedNames: trashedNames,
            failedNames: failedNames
        )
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
        let alert = NSAlert()
        alert.messageText = file == nil ? "Create Tag" : "Create and Add Tag"
        alert.informativeText = "Enter a tag name."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "Tag name"
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = normalizedTagName(field.stringValue)
        guard !name.isEmpty else {
            dataset.reportValidationRejection(
                title: "Invalid tag name",
                message: "Enter a non-empty tag name.",
                severity: .warning
            )
            return
        }

        if let file {
            let targetFiles = selection.contextFiles(containing: file, tagContext: tagContext)
            guard !targetFiles.isEmpty else {
                dataset.reportValidationRejection(
                    title: "Tag context unavailable",
                    message: "The tag context is no longer available.",
                    severity: .warning
                )
                return
            }
            createTag(named: name, adding: targetFiles)
        } else {
            createTag(named: name, adding: [])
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

        let alert = NSAlert()
        alert.messageText = "Rename Tag"
        alert.informativeText = "Enter a new name for \(tag.name)."
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.stringValue = tag.name
        field.placeholderString = "Tag name"
        alert.accessoryView = field

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        renameTag(id: tagID, to: field.stringValue)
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

        let alert = NSAlert()
        alert.messageText = "Delete Tag “\(tag.name)”?"
        alert.informativeText = "This only deletes the tag. No files will be deleted."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard dataset.canModifyTags,
              let currentTag = dataset.tags.first(where: { $0.id == tagID }) else {
            dataset.reportValidationRejection(
                title: "Tag metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForTagChangesMessage,
                severity: .warning
            )
            return
        }
        let activeTagResolution: MissingActiveTagResolution =
            dataset.activeTagID == tagID
            ? .preferred(
                TagPresentationProjection.successorTagID(
                    afterDeleting: tagID,
                    from: dataset.tags
                )
            )
            : .firstAvailable
        performTagMutation(
            activeTagResolution: activeTagResolution,
            successMessage: "Deleted tag \(currentTag.name)."
        ) { record in
            guard record.deleteTag(id: tagID) != nil else {
                throw DatasetMetadataValidationError.tagNotFound(tagID)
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

        guard confirmDeletion(targets) else { return }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Operation in progress",
                message: "Wait for the current metadata operation before deleting files.",
                severity: .warning
            )
            return
        }

        let expectedSessionID = dataset.currentSessionID
        let operationID = UUID()
        activeDeleteOperationID = operationID
        dataset.isDeletingFiles = true
        dataset.status = targets.count == 1
            ? "Moving 1 file to Trash..."
            : "Moving \(targets.count) files to Trash..."

        let workItems = targets.map { (id: $0.id, path: $0.path, filename: $0.filename) }
        let trash = trashFile
        let outcome = await Task.detached(priority: .userInitiated) {
            var trashedIDs: Set<SXMMetadata.ID> = []
            var trashedPaths: [URL] = []
            var trashedNames: [String] = []
            var failedNames: [String] = []
            for item in workItems {
                do {
                    try trash(item.path)
                    trashedIDs.insert(item.id)
                    trashedPaths.append(item.path)
                    trashedNames.append(item.filename)
                } catch {
                    failedNames.append(item.filename)
                }
            }
            return (
                trashedIDs: trashedIDs,
                trashedPaths: trashedPaths,
                trashedNames: trashedNames,
                failedNames: failedNames
            )
        }.value

        if activeDeleteOperationID == operationID {
            activeDeleteOperationID = nil
            dataset.isDeletingFiles = false
        }
        guard dataset.currentSessionID == expectedSessionID else {
            return
        }

        for path in outcome.trashedPaths {
            removeCachedData(for: path, clearThumbnails: false)
        }
        if !outcome.trashedPaths.isEmpty {
            thumbnails.invalidate(
                standardizedPaths: outcome.trashedPaths.map {
                    $0.standardizedFileURL.path
                }
            )
        }

        guard !outcome.trashedIDs.isEmpty else {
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

        let oldVisibleIDs = selection.visibleIDs
        dataset.files.removeAll { outcome.trashedIDs.contains($0.id) }
        dataset.datasetInventoryRevisionID = UUID()
        removeTags(forDeletedFiles: targets.filter { outcome.trashedIDs.contains($0.id) })
        spectroscopy.restoreManualSpectrumAssociations()
        spectroscopy.rebuildSpectrumGroups()
        var updatedSelection = selection.selection
        updatedSelection.reconcileAfterRemoval(
            removedIDs: outcome.trashedIDs,
            oldVisibleIDs: oldVisibleIDs,
            newVisibleIDs: selection.visibleIDs
        )
        selection.commitSelection(
            updatedSelection,
            resetScale: true,
            trigger: .programmatic
        )

        let deletedText = outcome.trashedIDs.count == 1
            ? "Moved 1 file to Trash."
            : "Moved \(outcome.trashedIDs.count) files to Trash."
        dataset.status = outcome.failedNames.isEmpty
            ? deletedText
            : "\(deletedText) Could not delete \(outcome.failedNames.count)."
        if outcome.failedNames.isEmpty {
            dataset.presentToast(
                title: "Moved to Trash",
                message:
                    "\(outcome.trashedIDs.count) file"
                    + (outcome.trashedIDs.count == 1 ? "" : "s")
            )
        } else {
            _ = dataset.presentBanner(
                title: "Some files could not be moved to Trash",
                message:
                    "\(outcome.trashedIDs.count) succeeded; "
                    + "\(outcome.failedNames.count) failed.",
                severity: .warning
            )
            presentDeletionResultAlert(outcome.trashedNames, outcome.failedNames)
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

    internal func removeTags(forDeletedFiles deletedFiles: [SXMMetadata]) {
        guard !deletedFiles.isEmpty,
              let session = dataset.activeDatasetSession else {
            return
        }
        let deletedPaths = Set(deletedFiles.compactMap {
            session.pathIndex.sxmPath(for: $0.id)
        })
        guard !deletedPaths.isEmpty else { return }
        let updatedAt = Date()
        dataset.performMetadataMutation(
            unavailableMessage: DatasetSessionController.metadataUnavailableForTagChangesMessage,
            failurePrefix: "Files were deleted, but tag metadata cleanup failed",
            mutation: { record in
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
            },
            onVerified: { [weak self] updatedSession in
                guard let self else { return }
                dataset.publishUpdatedTagPresentation(
                    tags: updatedSession.verifiedRecord.tags,
                    expandingTagID: nil,
                    activeTagResolution: .firstAvailable,
                    datasetID: updatedSession.datasetID
                )
                spectroscopy.restoreManualSpectrumAssociations()
                spectroscopy.rebuildSpectrumGroups()
            }
        )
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

    internal static func runDeletionConfirmationAlert(for targets: [SXMMetadata]) -> Bool {
        let alert = NSAlert()
        alert.messageText = targets.count == 1
            ? "Delete this SXM file?"
            : "Delete \(targets.count) SXM files?"
        alert.informativeText =
            "The original file\(targets.count == 1 ? "" : "s") will be moved to the system Trash."
        alert.alertStyle = .warning
        alert.accessoryView = DatasetSessionController.fileListAccessoryView(
            targets.map(\.filename).joined(separator: "\n"),
            lineCount: targets.count
        )
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    internal static func runDeletionResultAlert(
        trashedNames: [String],
        failedNames: [String]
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
        resultAlert.runModal()
    }

    private func normalizedTagName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
