import AppKit
import Foundation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import Testing
@testable import SXMBrowserNativeUI

private struct StaticM3bWatcherBookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? { nil }
    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? { nil }
}

private final class EmptyM3bWatcherLegacyTagDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    func migrationCompleted(forKey key: String) throws -> Bool { true }
    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        LegacyTagDefaultsSnapshot(entries: [])
    }
    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {}
}

private func makeWatcherTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM3bWatcherUndo-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeIsolatedDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM3bWatcherUndo-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

@MainActor
private func waitUntil(
    maxIterations: Int = 300,
    step: Duration = .milliseconds(15),
    condition: @MainActor () -> Bool
) async {
    for _ in 0..<maxIterations {
        if condition() {
            return
        }
        try? await Task.sleep(for: step)
    }
}

private func makeValidSXMBytes(sampleValues: [Float] = [1.0, 2.0, 3.0, 4.0]) -> Data {
    let header = """
    :NANONIS_VERSION:
    2
    :SCANIT_TYPE:
    FLOAT MSBFIRST
    :SCAN_DIR:
    up
    :SCAN_PIXELS:
    2 2
    :SCAN_RANGE:
    1.0E-8 1.0E-8
    :SCAN_OFFSET:
    0.0 0.0
    :SCAN_ANGLE:
    0.0
    :DATA_INFO:
    Channel\tName\tUnit\tDirection
    0\tZ\tm\tforward
    :SCANIT_END:

    """
    var data = Data(header.utf8)
    data.append(contentsOf: [0x1a, 0x04])
    for sample in sampleValues {
        let bits = sample.bitPattern
        data.append(UInt8((bits >> 24) & 0xff))
        data.append(UInt8((bits >> 16) & 0xff))
        data.append(UInt8((bits >> 8) & 0xff))
        data.append(UInt8(bits & 0xff))
    }
    return data
}

private func writeValidSXM(to url: URL, modifiedDate: Date? = nil, sampleValues: [Float] = [1.0, 2.0, 3.0, 4.0]) throws {
    try makeValidSXMBytes(sampleValues: sampleValues).write(to: url)
    if let modifiedDate {
        try FileManager.default.setAttributes([.modificationDate: modifiedDate], ofItemAtPath: url.path)
    }
}

private func writeValidDAT(
    to url: URL,
    modifiedDate: Date? = nil,
    extraColumns: [String] = ["Bias (V)", "Current (A)", "dI/dV (S)"]
) throws {
    let headerRow = extraColumns.joined(separator: "\t")
    let row1 = extraColumns.enumerated().map { idx, _ in String(format: "%.3f", Double(idx) - 1.0) }.joined(separator: "\t")
    let row2 = extraColumns.enumerated().map { idx, _ in String(format: "%.3f", Double(idx) + 1.0) }.joined(separator: "\t")
    let datText = """
    Experiment\tBias Spectroscopy
    [DATA]
    \(headerRow)
    \(row1)
    \(row2)
    """
    try Data(datText.utf8).write(to: url)
    if let modifiedDate {
        try FileManager.default.setAttributes([.modificationDate: modifiedDate], ofItemAtPath: url.path)
    }
}

@MainActor
private func makeTestModel(
    metadataStore: DatasetMetadataStore,
    defaults: UserDefaults
) -> AppModel {
    AppModel(
        services: SharedAppServices(metadataStore: metadataStore),
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: metadataStore,
            defaults: EmptyM3bWatcherLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bWatcherBookmarker(),
        persistsLastFolder: false,
        userDefaults: defaults
    )
}

// MARK: - X-01 Live Folder Watcher, Half-Write Guard & Incremental Reconciliation

@MainActor
@Test
func liveWatcherHoldsOffHalfWrittenSXMUntilCompleteAndPreservesSelectionAndScroll() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    try writeValidSXM(to: tempDir.appendingPathComponent("scan_01.sxm"), modifiedDate: baseDate)
    try writeValidSXM(
        to: tempDir.appendingPathComponent("scan_02.sxm"),
        modifiedDate: baseDate.addingTimeInterval(10)
    )
    try writeValidDAT(
        to: tempDir.appendingPathComponent("scan_01_bias.dat"),
        modifiedDate: baseDate.addingTimeInterval(2)
    )

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }

    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    model.dataset.folderWatcher.probeInterval = .milliseconds(30)
    model.dataset.folderWatcher.requiredStableProbes = 2
    defer { model.tearDownWindowResources() }

    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }
    #expect(model.watchState == .watching)

    let scan02 = try #require(model.files.first { $0.filename == "scan_02.sxm" })
    model.select(scan02, trigger: .programmatic)
    let initialScrollRevealID = model.scrollRevealRequestID
    let initialSelection = model.selection
    let initialSessionID = model.dataset.currentSessionID

    // Write half of scan_03_live.sxm (valid header + marker + half of the 16 payload bytes).
    let fullBytes = makeValidSXMBytes(sampleValues: [5.0, 6.0, 7.0, 8.0])
    let partialCutoff = fullBytes.count - 8
    let scan03URL = tempDir.appendingPathComponent("scan_03_live.sxm")
    try fullBytes.prefix(partialCutoff).write(to: scan03URL)

    // Allow FSEvents (0.2s latency) + multiple 30ms stability probe rounds to fire.
    try await Task.sleep(for: .milliseconds(450))
    #expect(model.files.map(\.filename).sorted() == ["scan_01.sxm", "scan_02.sxm"])
    #expect(model.scanIssues.isEmpty)
    #expect(model.noticePresentation.banner == nil)
    #expect(model.selection == initialSelection)
    #expect(model.scrollRevealRequestID == initialScrollRevealID)

    // Append 4 more bytes (still short by 4 bytes) — must still hold off cleanly.
    let handle = try FileHandle(forUpdating: scan03URL)
    try handle.seekToEnd()
    try handle.write(contentsOf: fullBytes[partialCutoff..<(fullBytes.count - 4)])
    try handle.close()

    try await Task.sleep(for: .milliseconds(300))
    #expect(model.files.map(\.filename).sorted() == ["scan_01.sxm", "scan_02.sxm"])
    #expect(model.scanIssues.isEmpty)

    // Finish writing remaining 4 bytes — watcher should validate completeness and admit incrementally.
    let finishHandle = try FileHandle(forUpdating: scan03URL)
    try finishHandle.seekToEnd()
    try finishHandle.write(contentsOf: fullBytes[(fullBytes.count - 4)...])
    try finishHandle.close()

    await waitUntil(maxIterations: 300) {
        model.files.contains { $0.filename == "scan_03_live.sxm" }
    }

    #expect(model.files.map(\.filename).sorted() == ["scan_01.sxm", "scan_02.sxm", "scan_03_live.sxm"])
    #expect(model.dataset.currentSessionID == initialSessionID)
    #expect(model.selection == initialSelection)
    #expect(model.scrollRevealRequestID == initialScrollRevealID)

    // Also verify a live .dat arrival triggers incremental association without losing selection or scroll.
    let liveDATURL = tempDir.appendingPathComponent("scan_03_live_bias.dat")
    try writeValidDAT(to: liveDATURL, modifiedDate: Date())
    await waitUntil(maxIterations: 300) {
        model.spectra.contains { $0.filename == "scan_03_live_bias.dat" }
    }
    let scan03 = try #require(model.files.first { $0.filename == "scan_03_live.sxm" })
    #expect(model.spectra(for: scan03).map(\.filename) == ["scan_03_live_bias.dat"])
    #expect(model.selection == initialSelection)
    #expect(model.scrollRevealRequestID == initialScrollRevealID)
}

@MainActor
@Test
func stabilityGuardWaitsWhileDATFileIsGrowingAndDegradesCleanlyOnStreamFailure() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let watcher = DatasetFolderWatcher(
        probeInterval: .milliseconds(50),
        requiredStableProbes: 2,
        fsEventLatency: 0.05
    )
    var states: [DatasetWatchState] = []
    watcher.onStateChanged = { states.append($0) }
    var reconcileCount = 0
    watcher.onReconciliationNeeded = { _ in reconcileCount += 1 }

    // Stream start failure falls back to .degraded cleanly.
    watcher.customStreamStart = { _, _, _, _ in nil }
    #expect(!watcher.start(watching: tempDir))
    #expect(watcher.state == .degraded)
    #expect(states.last == .degraded)

    // Start real watcher and verify stability guard resets while a valid .dat file keeps growing.
    watcher.customStreamStart = nil
    #expect(watcher.start(watching: tempDir))
    #expect(watcher.state == .watching)

    let growingDAT = tempDir.appendingPathComponent("growing.dat")
    try Data("Experiment\tBias Spectroscopy\n[DATA]\nBias (V)\tCurrent (A)\n0.0\t0.0\n".utf8).write(to: growingDAT)
    watcher.enqueueCandidateURLs([growingDAT])

    // Append rows every 20ms for 4 iterations (each before the 50ms probe finishes) — must NOT approve yet.
    for step in 1...4 {
        try await Task.sleep(for: .milliseconds(20))
        let h = try FileHandle(forUpdating: growingDAT)
        try h.seekToEnd()
        try h.write(contentsOf: Data("\(step).0\t\(step).0e-12\n".utf8))
        try h.close()
        #expect(watcher.approvedCandidateKeys.isEmpty)
        #expect(reconcileCount == 0)
    }

    // Once writing stops, 2 consecutive probes match and approve the file.
    await waitUntil { !watcher.approvedCandidateKeys.isEmpty && reconcileCount >= 1 }
    #expect(watcher.approvedCandidateKeys.contains(DatasetFolderWatcher.canonicalPathKey(growingDAT)))

    watcher.stop()
    #expect(watcher.state == .idle)
}

@MainActor
@Test
func refreshCurrentFolderReconcilesIncrementallyAndPreservesSessionSelectionAndScroll() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    let s1URL = tempDir.appendingPathComponent("a_01.sxm")
    let s2URL = tempDir.appendingPathComponent("b_02.sxm")
    try writeValidSXM(to: s1URL, modifiedDate: baseDate)
    try writeValidSXM(to: s2URL, modifiedDate: baseDate.addingTimeInterval(10))

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }

    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }
    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }

    // Stop watcher so changes on disk are tested strictly through ⌘R refreshCurrentFolder().
    model.dataset.folderWatcher.stop()

    let originalS1 = try #require(model.files.first { $0.filename == "a_01.sxm" })
    let originalS2 = try #require(model.files.first { $0.filename == "b_02.sxm" })
    model.select(originalS2, trigger: .programmatic)
    let scrollBeforeRefresh = model.scrollRevealRequestID
    let sessionBeforeRefresh = model.dataset.currentSessionID

    // Add a_03.sxm + b_02_bias.dat, modify a_01.sxm timestamp in-place.
    try writeValidSXM(
        to: tempDir.appendingPathComponent("a_03.sxm"),
        modifiedDate: baseDate.addingTimeInterval(20)
    )
    try writeValidDAT(
        to: tempDir.appendingPathComponent("b_02_bias.dat"),
        modifiedDate: baseDate.addingTimeInterval(12)
    )
    try writeValidSXM(
        to: s1URL,
        modifiedDate: baseDate.addingTimeInterval(50),
        sampleValues: [9.0, 8.0, 7.0, 6.0]
    )

    model.refreshCurrentFolder()
    #expect(model.datasetLoadState == .ready)
    await waitUntil {
        model.files.contains { $0.filename == "a_03.sxm" }
            && model.spectra.contains { $0.filename == "b_02_bias.dat" }
    }

    let reloadedS1 = try #require(model.files.first { $0.filename == "a_01.sxm" })
    #expect(reloadedS1.id == originalS1.id)
    #expect(reloadedS1.modifiedTime > originalS1.modifiedTime)
    #expect(model.dataset.currentSessionID == sessionBeforeRefresh)
    #expect(model.selectedID == originalS2.id)
    #expect(model.scrollRevealRequestID == scrollBeforeRefresh)
    #expect(model.spectra(for: originalS2).map(\.filename) == ["b_02_bias.dat"])
}

@MainActor
@Test
func watcherDefersReconciliationDuringMetadataMutationAndFlushesAfterward() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    try writeValidSXM(to: tempDir.appendingPathComponent("base.sxm"))
    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }

    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }
    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }
    model.dataset.folderWatcher.stop()

    try writeValidSXM(to: tempDir.appendingPathComponent("deferred_new.sxm"))
    model.dataset.isMetadataMutationInFlight = true
    model.dataset.reconcileFolderChanges(fromWatcher: false)

    #expect(model.dataset.hasDeferredReconciliation)
    #expect(!model.files.contains { $0.filename == "deferred_new.sxm" })

    model.dataset.isMetadataMutationInFlight = false
    await waitUntil { model.files.contains { $0.filename == "deferred_new.sxm" } }
    #expect(model.files.contains { $0.filename == "deferred_new.sxm" })
    #expect(!model.dataset.hasDeferredReconciliation)
}

// MARK: - S-07 Cancel-First NSAlert, Window-Scoped Sheets, Undo/Redo & Folder-Switch Clear

@MainActor
@Test
func deletionConfirmationAlertPlacesCancelFirstAndMoveToTrashDestructiveSecond() async throws {
    let file = makeTestSXM(filename: "confirm_order.sxm")
    let alert = TagAndDeletionController.makeDeletionConfirmationAlert(for: [file])

    #expect(alert.buttons.count == 2)
    #expect(alert.buttons[0].title == "Cancel")
    #expect(alert.buttons[0].keyEquivalent == "\r")
    #expect(alert.buttons[1].title == "Move to Trash")
    #expect(alert.buttons[1].hasDestructiveAction)

    // Verify window-scoped beginSheetModal targets only the owning window.
    let windowA = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    let windowB = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 240, height: 180),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )

    let sheetTask = Task { @MainActor in
        await TagAndDeletionController.runDeletionConfirmationAlert(
            for: [file],
            hostWindow: windowA
        )
    }
    await waitUntil { windowA.attachedSheet != nil }
    #expect(windowA.attachedSheet != nil)
    #expect(windowB.attachedSheet == nil)

    if let sheet = windowA.attachedSheet {
        windowA.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }
    let confirmed = await sheetTask.value
    #expect(!confirmed)
}

@MainActor
@Test
func undoableDeletionRestoresFileFromTrashTagsManualAssociationsAxisPreferencesAndSupportsRedo() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let simulatedTrashDir = tempDir.appendingPathComponent(".SimulatedTrash", isDirectory: true)
    try FileManager.default.createDirectory(at: simulatedTrashDir, withIntermediateDirectories: true)

    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    let sxmAURL = tempDir.appendingPathComponent("a_scan.sxm")
    let sxmBURL = tempDir.appendingPathComponent("b_scan.sxm")
    let datForAURL = tempDir.appendingPathComponent("b_scan_manual_for_a.dat")
    try writeValidSXM(to: sxmAURL, modifiedDate: baseDate)
    try writeValidSXM(to: sxmBURL, modifiedDate: baseDate.addingTimeInterval(20))
    try writeValidDAT(
        to: datForAURL,
        modifiedDate: baseDate.addingTimeInterval(25),
        extraColumns: ["Bias (V)", "Current (A)", "Aux (V)"]
    )

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }

    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }
    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }

    let fileA = try #require(model.files.first { $0.filename == "a_scan.sxm" })
    let spectrum = try #require(model.spectra.first { $0.filename == "b_scan_manual_for_a.dat" })

    // 1. Add tag membership to fileA.
    model.tagAndDeletion.createTag(named: "Favorites", adding: [fileA])
    await waitUntil { !model.isMetadataBusy && model.tags.count == 1 }
    let favoritesTagID = try #require(model.tags.first?.id)

    // 2. Add manual spectrum association to fileA.
    let dragToken = model.dragToken(for: spectrum)
    #expect(model.associateSpectra(fromDragToken: dragToken, to: fileA))
    await waitUntil {
        !model.isMetadataBusy
            && model.manualAssociationResolution(for: spectrum) == .manual(sxmID: fileA.id)
    }

    // 3. Set custom spectrum axis preference on fileA's group.
    let groupOnA = try #require(model.spectrumGroups(for: fileA).first)
    model.setSpectrumYAxis("Aux (V)", for: groupOnA)
    await waitUntil {
        !model.isMetadataBusy
            && model.spectrumYAxis(for: groupOnA) == "Aux (V)"
    }

    // Inject isolated UndoManager and confirm + trash hooks capturing resultingItemURL.
    let customUndoManager = UndoManager()
    model.tagAndDeletion.fallbackUndoManager = customUndoManager
    model.confirmDeletion = { _ in true }
    model.tagAndDeletion.trashFile = { url in
        let trashed = simulatedTrashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: trashed)
        return trashed
    }

    // Execute async deletion.
    model.select(fileA, trigger: .programmatic)
    await model.performDeleteFiles([fileA])

    #expect(!FileManager.default.fileExists(atPath: sxmAURL.path))
    #expect(!model.files.contains { $0.id == fileA.id })
    #expect(model.noticePresentation.toast?.title == "Moved to Trash")
    #expect(model.noticePresentation.toast?.actions == [.undoLastDeletion])
    #expect(customUndoManager.canUndo)
    #expect(model.dataset.onUndoLastDeletionRequested != nil)

    let docAfterDelete = try await store.load()
    let recordAfterDelete = try #require(docAfterDelete.datasets.first)
    #expect(recordAfterDelete.tags.first?.sxmPaths.isEmpty == true)
    #expect(recordAfterDelete.manualAssociations.isEmpty)
    #expect(recordAfterDelete.spectrumAxisPreferences.isEmpty)

    // Undo via Toast action -> restores file, tag, manual association, axis preference, and selects primary.
    model.performNoticeAction(.undoLastDeletion)
    await waitUntil {
        !model.isMetadataBusy && model.files.contains { $0.filename == "a_scan.sxm" }
    }

    #expect(FileManager.default.fileExists(atPath: sxmAURL.path))
    #expect(model.selectedID == fileA.id)
    #expect(model.tags.first { $0.id == favoritesTagID }?.sxmPaths.map(\.rawValue) == ["a_scan.sxm"])
    #expect(model.manualAssociationResolution(for: spectrum) == .manual(sxmID: fileA.id))
    let restoredGroup = try #require(model.spectrumGroups(for: fileA).first)
    #expect(model.spectrumYAxis(for: restoredGroup) == "Aux (V)")
    #expect(customUndoManager.canRedo)

    // Redo -> moves file back to trash and clears metadata again.
    customUndoManager.redo()
    await waitUntil {
        !model.isMetadataBusy && !model.files.contains { $0.filename == "a_scan.sxm" }
    }
    #expect(!FileManager.default.fileExists(atPath: sxmAURL.path))
    #expect(customUndoManager.canUndo)

    // Second Undo -> works with the new trashedURL from Redo!
    customUndoManager.undo()
    await waitUntil {
        !model.isMetadataBusy && model.files.contains { $0.filename == "a_scan.sxm" }
    }
    #expect(FileManager.default.fileExists(atPath: sxmAURL.path))
    #expect(model.tags.first { $0.id == favoritesTagID }?.sxmPaths.map(\.rawValue) == ["a_scan.sxm"])
}

@MainActor
@Test
func realTrashItemCapturesResultingItemURLAndRestoresCleanly() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let targetURL = tempDir.appendingPathComponent("real_trash_\(UUID().uuidString).sxm")
    try writeValidSXM(to: targetURL)

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }
    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }

    let file = try #require(model.files.first)
    let undoManager = UndoManager()
    model.tagAndDeletion.fallbackUndoManager = undoManager
    model.confirmDeletion = { _ in true }

    // Uses default TagAndDeletionController.trashFile backed by FileManager.default.trashItem.
    await model.performDeleteFiles([file])
    #expect(!FileManager.default.fileExists(atPath: targetURL.path))
    #expect(undoManager.canUndo)

    // Undo restores directly from system Trash back to tempDir (leaving ~/.Trash clean).
    undoManager.undo()
    await waitUntil { !model.isMetadataBusy && model.files.contains { $0.id == file.id } }
    #expect(FileManager.default.fileExists(atPath: targetURL.path))
}

@MainActor
@Test
func folderSwitchAndTeardownClearUndoManagerAndDestinationCollisionIsGuarded() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let dirA = tempDir.appendingPathComponent("folderA", isDirectory: true)
    let dirB = tempDir.appendingPathComponent("folderB", isDirectory: true)
    let trashDir = tempDir.appendingPathComponent(".TrashSim", isDirectory: true)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)

    let aFileURL = dirA.appendingPathComponent("a_01.sxm")
    try writeValidSXM(to: aFileURL)
    try writeValidSXM(to: dirB.appendingPathComponent("b_01.sxm"))

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    model.bindHostWindow(window)
    let windowUndo = try #require(window.undoManager)

    model.openFolder(dirA)
    await waitUntil { model.datasetLoadState == .ready }
    let fileA = try #require(model.files.first)

    model.confirmDeletion = { _ in true }
    model.tagAndDeletion.trashFile = { url in
        let trashed = trashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: trashed)
        return trashed
    }

    // 1. Delete in dirA -> verify collision guard prevents overwriting new file at destination.
    await model.performDeleteFiles([fileA])
    #expect(windowUndo.canUndo)
    let sentinelBytes = Data("DO_NOT_OVERWRITE".utf8)
    try sentinelBytes.write(to: aFileURL)

    windowUndo.undo()
    await waitUntil { !model.isMetadataBusy && model.noticePresentation.banner != nil }
    #expect(try Data(contentsOf: aFileURL) == sentinelBytes)
    #expect(model.noticePresentation.banner?.title == "Could not undo deletion")

    // 2. Delete again after removing sentinel, then switch to dirB -> Undo history MUST clear!
    try FileManager.default.removeItem(at: aFileURL)
    try writeValidSXM(to: aFileURL)
    model.openFolder(dirA)
    await waitUntil { model.datasetLoadState == .ready }
    let freshA = try #require(model.files.first)
    await model.performDeleteFiles([freshA])
    #expect(windowUndo.canUndo)

    model.openFolder(dirB)
    await waitUntil { model.datasetLoadState == .ready }
    #expect(!windowUndo.canUndo)
    #expect(!windowUndo.canRedo)

    // 3. Teardown also clears window undo history and resets watchState to .idle.
    let fileB = try #require(model.files.first)
    await model.performDeleteFiles([fileB])
    #expect(windowUndo.canUndo)
    model.tearDownWindowResources()
    #expect(!windowUndo.canUndo)
    #expect(model.watchState == .idle)
}

// MARK: - H-03 .dat Open Targeting Verification

@MainActor
@Test
func openFolderSelectingDATSelectsParentSXMAndFocusesSpectrumInSingleMode() async throws {
    let tempDir = try makeWatcherTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    try writeValidSXM(to: tempDir.appendingPathComponent("alpha.sxm"), modifiedDate: baseDate)
    try writeValidSXM(
        to: tempDir.appendingPathComponent("beta.sxm"),
        modifiedDate: baseDate.addingTimeInterval(20)
    )
    let datURL = tempDir.appendingPathComponent("beta_bias.dat")
    try writeValidDAT(to: datURL, modifiedDate: baseDate.addingTimeInterval(25))

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = makeTestModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.openFolder(tempDir, selecting: datURL)
    await waitUntil { model.datasetLoadState == .ready }

    let targetSpectrum = try #require(model.spectra.first { $0.filename == "beta_bias.dat" })
    #expect(model.selectedFile?.filename == "beta.sxm")
    #expect(model.mode == .single)
    #expect(model.singleSpectroscopyState.isExpanded)
    #expect(model.singleSpectroscopyState.focusedSpectrumID == targetSpectrum.id)
}
