import AppKit
import CoreGraphics
import Foundation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private struct StaticM3bBookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? { nil }
    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? { nil }
}

private final class EmptyM3bLegacyTagDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    func migrationCompleted(forKey key: String) throws -> Bool { true }
    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        LegacyTagDefaultsSnapshot(entries: [])
    }
    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {}
}

private struct StaticM3bMatrixReader: SXMMatrixReading {
    let matrix: Matrix

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        matrix
    }
}

private struct FastM3bRenderBackend: RenderBackend {
    func process(_ matrix: Matrix, mode: ProcessingMode) async throws -> Matrix {
        matrix
    }

    func statistics(_ matrix: Matrix) async throws -> MatrixStatistics? {
        try SXMRenderer.statistics(matrix, cancellation: .task)
    }

    func histogram(
        _ matrix: Matrix,
        statistics: MatrixStatistics,
        bins: Int
    ) async throws -> HistogramDistribution {
        try SXMRenderer.histogram(matrix, statistics: statistics, bins: bins, cancellation: .task)
    }

    func image(_ matrix: Matrix, options: RenderOptions) async throws -> CGImage {
        makeTestImage(width: matrix.width, height: matrix.height)
    }
}

private func makeM3bTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM3bTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeIsolatedM3bDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM3bTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

private func waitUntil(
    maxIterations: Int = 300,
    condition: @MainActor () -> Bool
) async {
    for _ in 0..<maxIterations {
        if await condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func writeM3bValidSXM(
    to url: URL,
    modifiedDate: Date? = nil
) throws {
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
    for sample: Float in [1.0, 2.0, 3.0, 4.0] {
        let bits = sample.bitPattern
        data.append(UInt8((bits >> 24) & 0xff))
        data.append(UInt8((bits >> 16) & 0xff))
        data.append(UInt8((bits >> 8) & 0xff))
        data.append(UInt8(bits & 0xff))
    }
    try data.write(to: url)
    if let modifiedDate {
        try FileManager.default.setAttributes(
            [.modificationDate: modifiedDate],
            ofItemAtPath: url.path
        )
    }
}

private func writeM3bValidDAT(
    to url: URL,
    modifiedDate: Date? = nil
) throws {
    let datText = """
    Experiment\tBias Spectroscopy
    [DATA]
    Bias (V)\tCurrent (A)
    -1.0\t-1.0e-12
    1.0\t1.0e-12
    """
    try Data(datText.utf8).write(to: url)
    if let modifiedDate {
        try FileManager.default.setAttributes(
            [.modificationDate: modifiedDate],
            ofItemAtPath: url.path
        )
    }
}

private func repoRootFromTestFile(_ filePath: String = #filePath) -> URL {
    // .../sxm-browser-macos/native/SXMBrowserNative/Tests/SXMBrowserNativeUITests/WaveM3bSystemIntegrationTests.swift
    URL(fileURLWithPath: filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

// MARK: - S-05 Multi-Window Independent Isolation & SharedAppServices

@MainActor
@Test
func dualWindowAppModelsStayIndependentWhileSharingSharedAppServices() async throws {
    let tempDir = try makeM3bTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let dirA = tempDir.appendingPathComponent("windowA", isDirectory: true)
    let dirB = tempDir.appendingPathComponent("windowB", isDirectory: true)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

    try writeM3bValidSXM(to: dirA.appendingPathComponent("alpha_1.sxm"))
    try writeM3bValidSXM(to: dirA.appendingPathComponent("alpha_2.sxm"))
    try writeM3bValidSXM(to: dirB.appendingPathComponent("beta_1.sxm"))

    let metadataStore = DatasetMetadataStore(
        fileURL: tempDir.appendingPathComponent("metadata-v1.json")
    )
    let services = SharedAppServices(
        matrixCacheByteLimit: MatrixCacheBudget.defaultByteLimit,
        metadataStore: metadataStore
    )
    #expect(services.matrixCacheByteLimit <= MatrixCacheBudget.maximumBytes)

    let isoA = makeIsolatedM3bDefaults()
    let isoB = makeIsolatedM3bDefaults()
    defer {
        isoA.cleanup()
        isoB.cleanup()
    }

    let modelA = AppModel(
        services: services,
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: metadataStore,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: false,
        userDefaults: isoA.defaults
    )
    let modelB = AppModel(
        services: services,
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: metadataStore,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: false,
        userDefaults: isoB.defaults
    )

    // Both windows share the same metadata store & matrix cache service container,
    // while keeping zero-arg AppModel() compatibility intact.
    #expect(modelA.services === services)
    #expect(modelB.services === services)
    #expect(modelA.dataset.metadataStore === services.metadataStore)
    #expect(modelB.dataset.metadataStore === services.metadataStore)
    let defaultZeroArg = AppModel()
    #expect(defaultZeroArg.services === SharedAppServices.shared)

    modelA.openFolder(dirA)
    modelB.openFolder(dirB)
    await waitUntil {
        modelA.datasetLoadState == .ready && modelB.datasetLoadState == .ready
    }

    #expect(modelA.folder == dirA.standardizedFileURL)
    #expect(modelB.folder == dirB.standardizedFileURL)
    #expect(modelA.files.map(\.filename).sorted() == ["alpha_1.sxm", "alpha_2.sxm"])
    #expect(modelB.files.map(\.filename) == ["beta_1.sxm"])

    // Mutating mode, selection, scale, and notices in Window A never leaks to Window B.
    if let initialToastID = modelA.noticePresentation.toast?.id {
        modelA.dismissNoticeToast(id: initialToastID)
    }
    if let initialToastID = modelB.noticePresentation.toast?.id {
        modelB.dismissNoticeToast(id: initialToastID)
    }
    modelA.setMode(.single)
    modelA.dataset.presentToast(title: "Window A", message: "Only A")
    #expect(modelA.mode == .single)
    #expect(modelB.mode == .grid)
    #expect(modelA.noticePresentation.toast?.title == "Window A")
    #expect(modelB.noticePresentation.toast == nil)

    await waitUntil { modelA.selectedImage != nil }
    #expect(modelB.selectedImage == nil)

    // Tearing down Window A leaves Window B completely intact.
    modelA.tearDownWindowResources()
    #expect(modelA.hostWindow == nil)
    #expect(modelB.datasetLoadState == .ready)
    #expect(modelB.files.count == 1)
}

// MARK: - S-06 Cold-Start pendingOpenURLs, Startup Priority & H-03 (.dat Open)

@MainActor
@Test
func coldStartPendingOpenURLsBypassLastFolderAndResolveDATParentAndSpectrum() async throws {
    let tempDir = try makeM3bTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fallbackDir = tempDir.appendingPathComponent("fallback", isDirectory: true)
    let targetDir = tempDir.appendingPathComponent("target", isDirectory: true)
    try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
    try writeM3bValidSXM(
        to: fallbackDir.appendingPathComponent("fallback_01.sxm"),
        modifiedDate: baseTime
    )
    let sxmURL = targetDir.appendingPathComponent("scan_01.sxm")
    let secondSXMURL = targetDir.appendingPathComponent("scan_02.sxm")
    let datURL = targetDir.appendingPathComponent("scan_01_bias.dat")
    try writeM3bValidSXM(to: sxmURL, modifiedDate: baseTime)
    try writeM3bValidSXM(to: secondSXMURL, modifiedDate: baseTime.addingTimeInterval(30))
    try writeM3bValidDAT(to: datURL, modifiedDate: baseTime.addingTimeInterval(5))

    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }
    iso.defaults.set(fallbackDir.path, forKey: BrowserDefaults.lastFolder)

    let delegate = AppTerminationDelegate()
    delegate.application(NSApplication.shared, open: [datURL])
    #expect(delegate.pendingOpenURLs == [datURL.standardizedFileURL])

    let store = DatasetMetadataStore(
        fileURL: tempDir.appendingPathComponent("metadata-v1.json")
    )
    let services = SharedAppServices(metadataStore: store)
    let model = AppModel(
        services: services,
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: store,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )

    delegate.attach(model: model)
    #expect(delegate.pendingOpenURLs.isEmpty)
    #expect(model.dataset.didReceiveExplicitOpenURL)
    #expect(model.dataset.didReceiveExplicitFileOpen)

    // Simulates ContentView.onAppear calling openStartupFolder() right after attach:
    // explicit Finder/Dock open must NOT be overwritten by lastFolder.
    model.openStartupFolder()

    await waitUntil { model.datasetLoadState == .ready }
    #expect(model.folder == targetDir.standardizedFileURL)
    #expect(model.selectedFile?.filename == "scan_01.sxm")
    #expect(model.mode == .single)
    #expect(model.singleSpectroscopyState.focusedSpectrumID != nil)
    let focusedSpectrum = model.spectra.first {
        $0.id == model.singleSpectroscopyState.focusedSpectrumID
    }
    #expect(focusedSpectrum?.filename == "scan_01_bias.dat")
}

// MARK: - U-09 Copy Image (PNG + TIFF) & S-12 Quick Look Temp PNG + Cleanup

@MainActor
@Test
func copySelectedImageWritesPNGAndTIFFPayloadsAndQuickLookCleansUpTempFiles() async throws {
    let tempDir = try makeM3bTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let sxmURL = tempDir.appendingPathComponent("ql_copy_01.sxm")
    try writeM3bValidSXM(to: sxmURL)

    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let coordinator = RenderCoordinator(
        matrixReader: StaticM3bMatrixReader(matrix: matrix),
        backend: FastM3bRenderBackend()
    )
    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )

    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    // Without a rendered image, Copy Image refuses with an informational Toast.
    #expect(!model.copySelectedImageToPasteboard(pasteboard: pasteboard))
    #expect(model.noticePresentation.toast?.title == "No rendered image")

    let sxm = try SXMParser().loadMetadata(sxmURL)
    model.dataset.files = [sxm]
    model.select(sxm, trigger: .programmatic)

    // Quick Look temp PNG generation works from Grid mode (on-demand off-MainActor render).
    let gridQuickLookURL = try await model.viewer.prepareQuickLookPNGURL(for: sxm)
    #expect(FileManager.default.fileExists(atPath: gridQuickLookURL.path))
    let gridPNGData = try Data(contentsOf: gridQuickLookURL)
    #expect(gridPNGData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    #expect(model.viewer.trackedQuickLookTempFileCount == 1)

    model.viewer.cleanupQuickLookTempFiles()
    #expect(!FileManager.default.fileExists(atPath: gridQuickLookURL.path))
    #expect(model.viewer.trackedQuickLookTempFileCount == 0)

    // Switch to Single mode and render frame -> Copy Image writes BOTH PNG & TIFF.
    model.setMode(.single)
    await waitUntil { model.selectedImage != nil }

    #expect(model.copySelectedImageToPasteboard(pasteboard: pasteboard))
    #expect(model.noticePresentation.toast?.title == "Image copied")

    let copiedPNG = try #require(pasteboard.data(forType: .png))
    let copiedTIFF = try #require(pasteboard.data(forType: .tiff))
    #expect(copiedPNG.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    let isLittleEndianTIFF = copiedTIFF.starts(with: [0x49, 0x49, 0x2A, 0x00])
    let isBigEndianTIFF = copiedTIFF.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
    #expect(isLittleEndianTIFF || isBigEndianTIFF)

    // Quick Look from active renderedFrame also creates a lossless PNG and cleans up on endControl.
    let singleQuickLookURL = try #require(
        try model.viewer.writeQuickLookPNGFromRenderedFrame(for: sxm)
    )
    #expect(FileManager.default.fileExists(atPath: singleQuickLookURL.path))
    model.tearDownWindowResources()
    #expect(!FileManager.default.fileExists(atPath: singleQuickLookURL.path))
    #expect(model.viewer.trackedQuickLookTempFileCount == 0)
}

// MARK: - U-09 Open Recent Persistence, Dedup, Limit & Clear

@MainActor
@Test
func openRecentPersistsDeduplicatesCapsAtTenAndClearsCleanly() async throws {
    let tempDir = try makeM3bTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }
    let store = DatasetMetadataStore(
        fileURL: tempDir.appendingPathComponent("metadata-v1.json")
    )
    let services = SharedAppServices(metadataStore: store)
    let model = AppModel(
        services: services,
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: store,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: true,
        userDefaults: iso.defaults
    )

    var dirs: [URL] = []
    for index in 1...12 {
        let dir = tempDir.appendingPathComponent(String(format: "dir_%02d", index), isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir.standardizedFileURL)
        model.dataset.recordRecentFolder(dir)
    }

    // Capped at 10, newest first.
    #expect(model.dataset.recentFolderURLs.count == 10)
    #expect(model.dataset.recentFolderURLs.first == dirs[11])
    #expect(model.dataset.recentFolderURLs.last == dirs[2])

    // Deduplicates and promotes an existing entry to index 0.
    model.dataset.recordRecentFolder(dirs[4])
    #expect(model.dataset.recentFolderURLs.count == 10)
    #expect(model.dataset.recentFolderURLs.first == dirs[4])
    #expect(model.dataset.recentFolderURLs.count { $0 == dirs[4] } == 1)

    // Opening a valid folder on disk records it; failing folder does NOT pollute recents.
    let realFolder = tempDir.appendingPathComponent("real_opened", isDirectory: true)
    try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)
    try writeM3bValidSXM(to: realFolder.appendingPathComponent("sample.sxm"))
    model.openFolder(realFolder)
    await waitUntil { model.datasetLoadState == .ready }
    #expect(model.dataset.recentFolderURLs.first == realFolder.standardizedFileURL)

    let missingFolder = tempDir.appendingPathComponent("does_not_exist", isDirectory: true)
    model.openFolder(missingFolder)
    await waitUntil {
        if case .failed = model.datasetLoadState { return true }
        return false
    }
    #expect(!model.dataset.recentFolderURLs.contains(missingFolder.standardizedFileURL))

    // Persists across a fresh controller reading the same UserDefaults.
    let restored = DatasetSessionController(
        metadataStore: store,
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: store,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: true,
        userDefaults: iso.defaults
    )
    #expect(restored.recentFolderURLs == model.dataset.recentFolderURLs)

    restored.clearRecentFolders()
    #expect(restored.recentFolderURLs.isEmpty)
    let afterClear = DatasetSessionController(
        metadataStore: store,
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: true,
        userDefaults: iso.defaults
    )
    #expect(afterClear.recentFolderURLs.isEmpty)
}

// MARK: - X-04 @SceneStorage Mode Precedence & Refresh Mode Preservation

@MainActor
@Test
func sceneStorageModePrecedenceAndRefreshPreserveExpectedBrowserMode() async throws {
    #expect(
        ContentView.initialBrowserMode(
            storedSceneModeRawValue: BrowserMode.single.rawValue,
            hasExplicitFileURL: false
        ) == .single
    )
    #expect(
        ContentView.initialBrowserMode(
            storedSceneModeRawValue: BrowserMode.grid.rawValue,
            hasExplicitFileURL: false
        ) == .grid
    )
    #expect(
        ContentView.initialBrowserMode(
            storedSceneModeRawValue: BrowserMode.grid.rawValue,
            hasExplicitFileURL: true
        ) == nil
    )

    let tempDir = try makeM3bTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    try writeM3bValidSXM(to: tempDir.appendingPathComponent("refresh_01.sxm"))

    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }
    let store = DatasetMetadataStore(
        fileURL: tempDir.appendingPathComponent("metadata-v1.json")
    )
    let model = AppModel(
        services: SharedAppServices(metadataStore: store),
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: store,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }

    #expect(model.mode == .grid)
    model.refreshCurrentFolder()
    await waitUntil { model.datasetLoadState == .ready }
    #expect(model.mode == .grid)
    #expect(model.selectedFile?.filename == "refresh_01.sxm")
}

// MARK: - S-12 & U-09 Focus Routing (NSTableView/NSOutlineView vs NSTextView)

@MainActor
@Test
func focusRoutingWhitelistsTableAndOutlineViewsAndProtectsTextInputShortcuts() throws {
    let tableView = NSTableView()
    let outlineView = NSOutlineView()
    let rowContainer = NSView()
    outlineView.addSubview(rowContainer)

    #expect(!KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(tableView))
    #expect(!KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(outlineView))
    #expect(!KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(rowContainer))

    let textView = NSTextView()
    let embeddedTextView = NSTextView()
    tableView.addSubview(embeddedTextView)
    let textField = NSTextField()
    let button = NSButton()
    tableView.addSubview(button)

    #expect(KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(textView))
    #expect(KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(embeddedTextView))
    #expect(KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(textField))
    #expect(KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(button))
    #expect(!KeyboardCommandCatcherView.shouldTreatFirstResponderAsInteractiveControl(nil))

    // Verify AppModel shortcut guards block ⌘C, Space, ⌘⌫, and ⌥1..9 while NSTextView has focus.
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.contentView?.addSubview(textView)
    window.contentView?.addSubview(outlineView)
    #expect(window.makeFirstResponder(textView))

    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let coordinator = RenderCoordinator(
        matrixReader: StaticM3bMatrixReader(matrix: matrix),
        backend: FastM3bRenderBackend()
    )
    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    let file = makeTestSXM(filename: "focus_guard.sxm")
    model.dataset.files = [file]
    model.select(file, trigger: .programmatic)
    model.bindHostWindow(window)

    #expect(model.hasActiveTextInputFocus)
    #expect(!model.copySelectedImageFromCommand())
    #expect(!model.toggleQuickLookPreview())
    model.deleteSelectedFilesFromCommand()
    model.toggleTagFromCommand(atSlot: 0)
    #expect(model.noticePresentation.toast == nil)
    #expect(model.files.count == 1)

    // Moving focus to NSOutlineView clears text-input guard.
    #expect(window.makeFirstResponder(outlineView))
    model.updateFirstResponder(window.firstResponder)
    #expect(!model.hasActiveTextInputFocus)
}

// MARK: - S-07 NoticeAction.undoLastDeletion & S-01 Transition Placeholder

@MainActor
@Test
func undoLastDeletionActionDispatchesToCallbackOrWindowUndoManager() {
    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)

    var callbackCount = 0
    model.dataset.onUndoLastDeletionRequested = {
        callbackCount += 1
    }
    model.performNoticeAction(.undoLastDeletion)
    #expect(callbackCount == 1)

    // When no callback is registered, dispatches to hostWindow.undoManager.undo().
    model.dataset.onUndoLastDeletionRequested = nil
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    model.bindHostWindow(window)

    var didUndo = false
    let target = NSObject()
    window.undoManager?.registerUndo(withTarget: target) { _ in
        didUndo = true
    }
    model.performNoticeAction(.undoLastDeletion)
    #expect(didUndo)

    // Verify S-01 browserContentState passes hasTransitionPlaceholder into BrowserContentProjection.
    let f1 = makeTestSXM(filename: "placeholder_01.sxm")
    model.dataset.files = [f1]
    model.dataset.datasetLoadState = .ready
    model.select(f1, trigger: .programmatic)
    model.viewer.mode = .single
    model.viewer.selectedRenderState = .loading(fileID: f1.id)
    model.viewer.transitionPlaceholderImage = nil
    model.viewer.renderedFrame = nil
    #expect(model.browserContentState == .renderLoading(fileID: f1.id))

    let placeholder = NSImage(cgImage: makeTestImage(), size: NSSize(width: 16, height: 16))
    model.viewer.transitionPlaceholderImage = placeholder
    #expect(model.browserContentState == .renderReady(fileID: f1.id))
}

// MARK: - Info.plist UTI Declarations, AppModel < 600 LOC & Shortcut Source Guards

@Test
func infoPlistDeclarationsAppModelLOCCapAndShortcutContractsHold() throws {
    let root = repoRootFromTestFile()
    let plistURL = root.appendingPathComponent(
        "sxm-browser-macos/native/SXMBrowserNative/Bundle/Info.plist"
    )
    let plistData = try Data(contentsOf: plistURL)
    let rawPlist = try PropertyListSerialization.propertyList(
        from: plistData,
        options: [],
        format: nil
    )
    let plist = try #require(rawPlist as? [String: Any])
    let shortVersion = try #require(plist["CFBundleShortVersionString"] as? String)
    #expect(shortVersion.range(of: #"^\d+\.\d+\.\d+$"#, options: .regularExpression) != nil)
    let bundleVersionString = try #require(plist["CFBundleVersion"] as? String)
    let bundleVersion = try #require(Int(bundleVersionString))
    #expect(bundleVersion >= 98)

    let utis = try #require(plist["UTImportedTypeDeclarations"] as? [[String: Any]])
    let utiIDs = Set(utis.compactMap { $0["UTTypeIdentifier"] as? String })
    #expect(utiIDs.contains("local.sxm-browser.nanonis-sxm"))
    #expect(utiIDs.contains("local.sxm-browser.nanonis-dat"))
    for uti in utis {
        let conforms = uti["UTTypeConformsTo"] as? [String] ?? []
        #expect(conforms.contains("public.data"))
    }

    let docTypes = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
    let docContentTypes = docTypes.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }
    #expect(docContentTypes.contains("local.sxm-browser.nanonis-sxm"))
    #expect(docContentTypes.contains("local.sxm-browser.nanonis-dat"))
    #expect(docContentTypes.contains("public.folder"))
    for docType in docTypes {
        #expect(docType["CFBundleTypeRole"] as? String == "Viewer")
    }

    // Check total AppModel*.swift LOC strictly < 600.
    let controllersDir = root.appendingPathComponent(
        "sxm-browser-macos/native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Controllers",
        isDirectory: true
    )
    let controllerFiles = try FileManager.default.contentsOfDirectory(
        at: controllersDir,
        includingPropertiesForKeys: nil
    )
    let appModelFiles = controllerFiles.filter {
        $0.lastPathComponent.hasPrefix("AppModel") && $0.pathExtension == "swift"
    }
    #expect(!appModelFiles.isEmpty)
    let totalAppModelLOC = try appModelFiles.reduce(0) { count, url in
        let text = try String(contentsOf: url, encoding: .utf8)
        return count + text.split(separator: "\n", omittingEmptySubsequences: false).count - 1
    }
    #expect(totalAppModelLOC < 600)

    // Verify shortcut cleanup & required commands in SXMBrowserNativeApp.swift & SidebarView.swift.
    let appSource = try String(
        contentsOf: root.appendingPathComponent(
            "sxm-browser-macos/native/SXMBrowserNative/Sources/SXMBrowserNative/SXMBrowserNativeApp.swift"
        ),
        encoding: .utf8
    )
    #expect(!appSource.contains("Button(\"Select All\")"))
    #expect(appSource.contains(".keyboardShortcut(\"=\", modifiers: [.command])"))
    #expect(!appSource.contains(".keyboardShortcut(\"+\", modifiers: [.command])"))
    #expect(appSource.contains("Button(\"Copy Image\")"))
    #expect(appSource.contains("Menu(\"Open Recent\")"))

    let sidebarSource = try String(
        contentsOf: root.appendingPathComponent(
            "sxm-browser-macos/native/SXMBrowserNative/Sources/SXMBrowserNativeUI/Views/Sidebar/SidebarView.swift"
        ),
        encoding: .utf8
    )
    #expect(!sidebarSource.contains(".keyboardShortcut(\"o\")"))
}

// MARK: - D10 ManualAssociationRemovalPlan & Missing Manual Target Resolution

@MainActor
@Test
func manualAssociationResetHandlesMissingManualTargetAndRestoresAutomaticFallback() async throws {
    let tempDir = try makeM3bTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
    let sxmURL = tempDir.appendingPathComponent("scan_a.sxm")
    let datURL = tempDir.appendingPathComponent("scan_a_bias.dat")
    try writeM3bValidSXM(to: sxmURL, modifiedDate: baseTime)
    try writeM3bValidDAT(to: datURL, modifiedDate: baseTime.addingTimeInterval(5))

    let metadataURL = tempDir.appendingPathComponent("metadata-v1.json")
    let store = DatasetMetadataStore(fileURL: metadataURL)
    let iso = makeIsolatedM3bDefaults()
    defer { iso.cleanup() }

    // Seed a manual association pointing to a deleted/missing .sxm target.
    _ = try await store.findOrCreateDataset(forFolderURL: tempDir, folderBookmark: nil)
    let initialDoc = try await store.load()
    let datasetID = try #require(initialDoc.datasets.first?.id)
    _ = try await store.updateDataset(id: datasetID) { record in
        try record.replaceManualAssociations(
            with: [
                try DatasetManualAssociationV1(
                    datPath: "scan_a_bias.dat",
                    sxmPath: "deleted_scan.sxm"
                ),
            ],
            updatedAt: Date()
        )
    }

    let model = AppModel(
        services: SharedAppServices(metadataStore: store),
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: store,
            defaults: EmptyM3bLegacyTagDefaults()
        ),
        folderBookmarker: StaticM3bBookmarker(),
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    model.openFolder(tempDir)
    await waitUntil { model.datasetLoadState == .ready }

    let spectrum = try #require(model.spectra.first { $0.filename == "scan_a_bias.dat" })
    let sxm = try #require(model.files.first { $0.filename == "scan_a.sxm" })
    let expectedMissingPath = try DatasetRelativePath.sxm("deleted_scan.sxm")
    #expect(
        model.manualAssociationResolution(for: spectrum)
            == .missingManualTarget(sxmPath: expectedMissingPath)
    )
    #expect(model.unassociatedSpectrumIDs.contains(spectrum.id))

    model.resetManualSpectrumAssociations(for: [spectrum])
    await waitUntil {
        !model.dataset.isMetadataBusy
            && model.manualAssociationResolution(for: spectrum) == .automaticAllowed
    }

    #expect(model.manualAssociationResolution(for: spectrum) == .automaticAllowed)
    #expect(!model.unassociatedSpectrumIDs.contains(spectrum.id))
    #expect(model.spectra(for: sxm).map(\.id) == [spectrum.id])
}
