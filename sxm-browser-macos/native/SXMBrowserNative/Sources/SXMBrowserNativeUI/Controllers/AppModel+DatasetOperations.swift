import AppKit
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore

extension AppModel {
    public func openStartupFolder() {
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
            status =
                "Wait for the metadata import to finish before "
                + "opening another folder."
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
        openFolder(folder, selecting: selectedFile?.path)
    }

    public func retrySelectedRender() {
        guard mode == .single, selectedFile != nil else {
            return
        }
        refreshSelectedImage(resetScale: false)
    }

    public func revealSelectedFileInFinder() {
        guard let path = selectedFile?.path else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([path])
    }

    public func revealSelectedFilesInFinder() {
        let paths = selectedFiles.map(\.path)
        guard !paths.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(paths)
    }

    public func revealCorruptMetadataBackupInFinder() {
        guard let backupURL = dataset.corruptMetadataBackupURL else {
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
    }

    public func addTagToSelection(_ tagID: UUID) {
        addTag(tagID, to: selectedFiles)
    }

    public func removeTagFromSelection(_ tagID: UUID) {
        removeTag(tagID, from: selectedFiles)
    }

    public func removableTagsForSelection() -> [DatasetTagV1] {
        guard let session = activeDatasetSession else { return [] }
        let selectedPaths = Set(
            selectedFiles.compactMap {
                session.pathIndex.sxmPath(for: $0.id)
            }
        )
        guard !selectedPaths.isEmpty else { return [] }
        return tags.filter {
            !Set($0.sxmPaths).intersection(selectedPaths).isEmpty
        }
    }

    public func promptForNewTagForSelection() {
        guard let first = selectedFiles.first else { return }
        promptForNewTag(
            toContextContaining: first,
            tagContext: sidebarMode == .tag ? activeTagID : nil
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
            retrySelectedRender()
        case .showInFinder:
            revealSelectedFileInFinder()
        case .showScanIssues:
            showScanIssues()
        case .showMetadataDetails:
            showMetadataWarningDetails()
        case .revealCorruptBackup:
            revealCorruptMetadataBackupInFinder()
        }
    }


    public func dismissMetadataWarning() {
        var next = metadataWarnings
        next.dismiss()
        metadataWarnings = next
    }

    public func retryMetadataWarning() {
        guard canRetryMetadataWarning,
              let folderURL = folder else {
            return
        }
        let selectedPath = selectedFile?.path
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
        alert.accessoryView = fileListAccessoryView(
            details.joined(separator: "\n\n"),
            lineCount: lineCount
        )
        alert.addButton(withTitle: "OK")
        alert.runModal()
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
        alert.accessoryView = fileListAccessoryView(
            details.joined(separator: "\n\n"),
            lineCount: details.count * 2
        )
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    public func openDroppedURL(_ url: URL) {
        guard canOpenFolder else {
            status =
                "Wait for the metadata import to finish before "
                + "opening another folder."
            return
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return
        }
        if isDirectory.boolValue {
            openFolder(url)
        } else if ["sxm", "dat"].contains(url.pathExtension.lowercased()) {
            openFolder(url.deletingLastPathComponent(), selecting: url)
        }
    }

    public func openFolder(_ url: URL, selecting selectedPath: URL? = nil) {
        guard canOpenFolder else {
            status =
                "Wait for the metadata import to finish before "
                + "opening another folder."
            return
        }
        cancelStartupLookup()
        beginOpeningFolder(url, selecting: selectedPath)
    }

    internal func beginOpeningFolder(
        _ url: URL,
        selecting selectedPath: URL? = nil,
        preferredDatasetID: UUID? = nil,
        existingBookmark: Data? = nil,
        initialMetadataWarnings: MetadataWarningCollection =
            MetadataWarningCollection(),
        initialCorruptBackupURL: URL? = nil,
        initialRecoveryBanner: UserNotice? = nil
    ) {
        scanTask?.cancel()
        cancelMetadataTransfer(clearImportWorkflow: true)
        cancelMetadataMutation()
        invalidateActiveRender(clearFrame: true)
        stopSecurityScopedFolderAccess()
        clearUserNotices()

        let sessionID = datasetSessionGate.begin()
        dataset.currentSessionID = sessionID
        activeDeleteOperationID = nil
        dataset.isDeletingFiles = false
        dataset.corruptMetadataBackupURL = initialCorruptBackupURL
        if let initialRecoveryBanner {
            var next = noticePresentation
            next.presentBanner(initialRecoveryBanner)
            noticePresentation = next
        }
        renderCoordinator.beginDataset(revision: sessionID)
        viewer.clearFrequencyShiftBoundsCache()
        let openedURL = url.standardizedFileURL
        if openedURL.startAccessingSecurityScopedResource() {
            securityScopedFolderURL = openedURL
        }

        folder = openedURL
        datasetLoadState = .loading
        selectedRenderState = .idle
        status = "Scanning folder..."
        resetMetadataWarnings(to: initialMetadataWarnings)
        activeDatasetSession = nil
        tags = []
        activeTagID = nil
        expandedTagIDs = []
        files.removeAll()
        spectra.removeAll()
        scanIssues.removeAll()
        spectroscopy.resetForNewFolder()
        selection.clear()
        viewerTransform = ViewerTransform()
        sidebarMode = .all
        clearFilenameSearch()
        reconcileSingleSpectroscopyState()
        datasetInventoryRevisionID = nil
        thumbnails.invalidateAll()
        curvePipeline.invalidateAll()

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
                      datasetSessionGate.acceptsOpeningResult(
                        sessionID: sessionID
                      ) else {
                    return
                }

                if persistsLastFolder {
                    UserDefaults.standard.set(
                        openedURL.path,
                        forKey: BrowserDefaults.lastFolder
                    )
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
                    guard datasetSessionGate.acceptsOpeningResult(
                        sessionID: sessionID
                    ) else {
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
                      datasetSessionGate.acceptsOpeningResult(
                        sessionID: sessionID
                      ) else {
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
                      datasetSessionGate.acceptsOpeningResult(
                        sessionID: sessionID
                      ) else {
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
                      datasetSessionGate.acceptsOpeningResult(
                        sessionID: sessionID
                      ) else {
                    return
                }
                files = sxmReport.items
                spectra = spectroscopyReport.items
                datasetInventoryRevisionID = UUID()
                scanIssues = sxmReport.issues + spectroscopyReport.issues
                manualAssociationProjection = manualProjection
                restoreHiddenSpectrumVisibility()
                applySpectrumAssociations(associations)
                var opensDroppedFileInSingleMode = false
                if let selectedPath,
                   let droppedFile = files.first(where: { $0.path.standardizedFileURL == selectedPath.standardizedFileURL }) {
                    selection.selectOnly(droppedFile.id, in: visibleFiles.map(\.id))
                    opensDroppedFileInSingleMode = true
                } else if let firstID = sortedFiles.first?.id {
                    selection.selectOnly(firstID, in: visibleFiles.map(\.id))
                }
                reconcileSingleSpectroscopyState()
                applyDefaultsFromSelection()
                datasetLoadState = .ready
                let groupCount = spectrumGroupsByFileID.values.reduce(0) { $0 + $1.count }
                let axisIssueText =
                    presentedSpectrumAxisRestoreIssues.isEmpty
                    ? ""
                    : " Axis preference issues: "
                        + "\(presentedSpectrumAxisRestoreIssues.count)."
                status = "Loaded \(sxmReport.items.count) SXM files and \(spectroscopyReport.items.count) spectra in \(groupCount) groups. Scan issues: \(scanIssues.count).\(axisIssueText)"
                let loadedSummary =
                    "\(sxmReport.items.count) SXM files, "
                    + "\(spectroscopyReport.items.count) spectra, "
                    + "\(groupCount) spectrum groups."
                if !scanIssues.isEmpty
                    || !presentedSpectrumAxisRestoreIssues.isEmpty {
                    var issueLabels: [String] = []
                    if !scanIssues.isEmpty {
                        issueLabels.append(
                            "\(scanIssues.count) scan issue"
                                + (scanIssues.count == 1 ? "" : "s")
                        )
                    }
                    if !presentedSpectrumAxisRestoreIssues.isEmpty {
                        issueLabels.append(
                            "\(presentedSpectrumAxisRestoreIssues.count) "
                                + "axis preference issue"
                                + (
                                    presentedSpectrumAxisRestoreIssues.count
                                        == 1
                                    ? ""
                                    : "s"
                                )
                        )
                    }
                    var actions: [NoticeAction] = []
                    if !scanIssues.isEmpty {
                        actions.append(.showScanIssues)
                    }
                    if shouldPresentMetadataWarning {
                        actions.append(.showMetadataDetails)
                    }
                    if dataset.corruptMetadataBackupURL != nil {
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
                if opensDroppedFileInSingleMode {
                    setMode(.single)
                } else if mode == .single {
                    refreshSelectedImage(resetScale: true)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      datasetSessionGate.acceptsOpeningResult(
                        sessionID: sessionID
                      ) else {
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
                dataset.corruptMetadataBackupURL = backupURL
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
                let backupURL =
                    try await metadataStore.backupCorruptDocumentAndReset()
                try Task.checkCancellation()
                dataset.corruptMetadataBackupURL = backupURL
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
                dataset.corruptMetadataBackupURL = backupURL
                let recovery = Self.salvageRecoveryNotice(
                    issueCount: outcome.salvagedIssues.count,
                    backupURL: backupURL
                )
                warnings.append(recovery.warning)
                recoveryBanner = recovery.banner
            }

            let lastOpenedRecord = outcome.document.lastOpenedDatasetID.flatMap {
                id in
                outcome.document.datasets.first { $0.id == id }
            }
            if let record = lastOpenedRecord {
                if let storedBookmark = record.folderBookmark {
                    do {
                        if let resolution = try await resolveFolderBookmark(
                            storedBookmark
                        ) {
                            guard startupRequestIsCurrent(requestID) else {
                                return
                            }
                            if let resolvedFolder =
                                existingSecurityScopedDirectory(
                                    at: resolution.folderURL
                                ) {
                                var bookmark = storedBookmark
                                if resolution.isStale {
                                    do {
                                        if let refreshed =
                                            try await createFolderBookmark(
                                                for: resolvedFolder
                                            ) {
                                            bookmark = refreshed
                                        } else {
                                            warnings.append(
                                                "The stored folder "
                                                    + "bookmark is stale "
                                                    + "and could not be "
                                                    + "refreshed."
                                            )
                                        }
                                    } catch is CancellationError {
                                        return
                                    } catch {
                                        warnings.append(
                                            "The stored folder bookmark "
                                                + "is stale and could not "
                                                + "be refreshed: "
                                                + error.localizedDescription
                                        )
                                    }
                                }
                                guard startupRequestIsCurrent(requestID) else {
                                    return
                                }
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
                                "The stored folder bookmark points to an "
                                    + "unavailable directory."
                            )
                        } else {
                            warnings.append(
                                "The stored folder bookmark could not be "
                                    + "resolved."
                            )
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        warnings.append(
                            "The stored folder bookmark could not be "
                                + "resolved: "
                                + error.localizedDescription
                        )
                    }
                }

                let lastKnownURL = URL(
                    fileURLWithPath: record.lastKnownPath,
                    isDirectory: true
                )
                if let existingFolder = existingDirectory(
                    at: lastKnownURL
                ) {
                    guard startupRequestIsCurrent(requestID) else {
                        return
                    }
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
                let backupURL =
                    try await metadataStore.backupCorruptDocumentAndReset()
                guard startupRequestIsCurrent(requestID) else { return }
                recoveryBackupURL = backupURL
                dataset.corruptMetadataBackupURL = backupURL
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
        if let savedPath = UserDefaults.standard.string(
            forKey: BrowserDefaults.lastFolder
        ), let savedFolder = existingDirectory(
            at: URL(
                fileURLWithPath: savedPath,
                isDirectory: true
            )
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
        dataset.corruptMetadataBackupURL = recoveryBackupURL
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
        !Task.isCancelled && startupRequestID == requestID
    }

    internal func cancelStartupLookup() {
        startupTask?.cancel()
        startupTask = nil
        startupRequestID = nil
    }

    internal func createFolderBookmark(
        for folderURL: URL
    ) async throws -> Data? {
        let bookmarker = folderBookmarker
        return try await runDetachedCancellable(priority: .utility) {
            try bookmarker.createBookmark(for: folderURL)
        }
    }

    internal func resolveFolderBookmark(
        _ bookmark: Data
    ) async throws -> FolderBookmarkResolution? {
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

    internal func existingSecurityScopedDirectory(
        at url: URL
    ) -> URL? {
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

    @discardableResult
    internal func presentBanner(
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

    internal func presentToast(
        title: String,
        message: String
    ) {
        toastDismissTask?.cancel()
        let notice = UserNotice(
            title: title,
            message: message,
            severity: .success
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
        to collection: MetadataWarningCollection =
            MetadataWarningCollection()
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

}
