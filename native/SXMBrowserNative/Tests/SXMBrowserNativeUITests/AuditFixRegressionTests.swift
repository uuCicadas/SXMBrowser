import AppKit
import CoreGraphics
import Foundation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private struct AuditStaticBookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? { nil }
    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? { nil }
}

private final class AuditEmptyLegacyDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    func migrationCompleted(forKey key: String) throws -> Bool { true }
    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        LegacyTagDefaultsSnapshot(entries: [])
    }
    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {}
}

private func makeAuditTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("AuditFixRegression-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeAuditIsolatedDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "AuditFixRegression-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

@MainActor
private func waitUntilAudit(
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

private func writeAuditSXM(
    to url: URL,
    modifiedDate: Date? = nil,
    sampleValues: [Float] = [1.0, 2.0, 3.0, 4.0],
    extraComment: String? = nil
) throws {
    let commentSection = extraComment.map { ":COMMENT:\n\($0)\n" } ?? ""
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
    \(commentSection):DATA_INFO:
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
    try data.write(to: url)
    if let modifiedDate {
        try FileManager.default.setAttributes([.modificationDate: modifiedDate], ofItemAtPath: url.path)
    }
}

@MainActor
private func makeAuditModel(
    metadataStore: DatasetMetadataStore,
    defaults: UserDefaults
) -> AppModel {
    AppModel(
        services: SharedAppServices(metadataStore: metadataStore),
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: metadataStore,
            defaults: AuditEmptyLegacyDefaults()
        ),
        folderBookmarker: AuditStaticBookmarker(),
        persistsLastFolder: false,
        userDefaults: defaults
    )
}

private func makeAuditSpectrum(
    filename: String,
    position: (x: Double, y: Double),
    colorIndex: Int
) -> SpectroscopyFile {
    let curve = SpectroscopyCurve(
        filename: filename,
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        columns: ["Bias (V)", "Current (A)"],
        valuesByColumn: [
            "Bias (V)": [-1.0, 1.0],
            "Current (A)": [-1e-11, 1e-11],
        ],
        x: [-1.0, 1.0],
        y: [-1e-11, 1e-11]
    )
    return SpectroscopyFile(
        path: URL(fileURLWithPath: "/tmp/audit-spec/\(filename)"),
        filename: filename,
        kind: .bias,
        experiment: "Bias Spectroscopy",
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        savedTime: nil,
        position: position,
        xLabel: "Bias (V)",
        yLabel: "Current (A)",
        colorIndex: colorIndex,
        curve: curve
    )
}

private func pngPixelRedByte(at url: URL, x: Int, y: Int) throws -> UInt8 {
    let data = try Data(contentsOf: url)
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let width = cgImage.width
    let height = cgImage.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
        guard let ctx = CGContext(
            data: raw.baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    #expect(drawn)
    return bytes[(y * width + x) * 4]
}

// MARK: - P1 #2: In-place .sxm overwrite updates Single viewer stats, pixels & hover sample

@MainActor
@Test
func overwritingSelectedSXMRevalidatesProcessedCacheForBothNewAndSameModifiedTimes() async throws {
    let tempDir = try makeAuditTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let sxmURL = tempDir.appendingPathComponent("live_overwrite.sxm")
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    try writeAuditSXM(to: sxmURL, modifiedDate: baseDate, sampleValues: [1, 2, 3, 4])

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeAuditIsolatedDefaults()
    defer { iso.cleanup() }

    let model = makeAuditModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.openFolder(tempDir)
    await waitUntilAudit { model.datasetLoadState == .ready }
    model.dataset.folderWatcher.stop()

    let initialFile = try #require(model.files.first)
    model.select(initialFile, trigger: .programmatic)
    model.selectedProcessing = .raw
    model.setMode(.single)
    await waitUntilAudit { model.selectedRenderState == .ready(fileID: initialFile.id) && model.selectedStats != nil }
    #expect(model.selectedStats?.max == 4)

    // 1. Overwrite with updated modifiedTime -> ProcessedRenderKey misses and refreshes stats/hover sample.
    let updatedDate = baseDate.addingTimeInterval(20)
    try writeAuditSXM(to: sxmURL, modifiedDate: updatedDate, sampleValues: [100, 200, 300, 400])
    model.refreshCurrentFolder()
    await waitUntilAudit {
        !model.isMetadataBusy
            && model.files.first?.modifiedTime == updatedDate
            && model.selectedStats?.max == 400
    }
    #expect(model.selectedStats?.max == 400)
    let keyAfterTimeUpdate = try #require(model.renderedFrame?.request.processedKey)
    #expect(model.renderCoordinator.processedSample(atPixelX: 0, y: 0, for: keyAfterTimeUpdate) == 300)
    #expect(model.renderCoordinator.processedSample(atPixelX: 0, y: 1, for: keyAfterTimeUpdate) == 100)

    // 2. Overwrite with IDENTICAL modifiedTime and changed file size -> invalidates processed cache too.
    try writeAuditSXM(
        to: sxmURL,
        modifiedDate: updatedDate,
        sampleValues: [500, 600, 700, 800],
        extraComment: "size-changed-same-mtime"
    )
    model.refreshCurrentFolder()
    await waitUntilAudit {
        !model.isMetadataBusy && model.selectedStats?.max == 800
    }
    #expect(model.selectedStats?.max == 800)
    let keyAfterSameTime = try #require(model.renderedFrame?.request.processedKey)
    #expect(model.renderCoordinator.processedSample(atPixelX: 0, y: 0, for: keyAfterSameTime) == 700)
    #expect(model.renderCoordinator.processedSample(atPixelX: 0, y: 1, for: keyAfterSameTime) == 500)
}

// MARK: - P1 #3: Grid vs Single/Legend marker numbering parity when spectra are hidden

@MainActor
@Test
func gridMarkersPreserveCanonicalDisplayIndexWhenEarlierSpectraAreHidden() throws {
    let iso = makeAuditIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    let file = makeTestSXM(filename: "grid_markers.sxm")
    let spec1 = makeAuditSpectrum(filename: "spec_01.dat", position: (2e-9, 2e-9), colorIndex: 0)
    let spec2 = makeAuditSpectrum(filename: "spec_02.dat", position: (5e-9, 5e-9), colorIndex: 1)
    let spec3 = makeAuditSpectrum(filename: "spec_03.dat", position: (8e-9, 8e-9), colorIndex: 2)
    let group = try #require(
        SpectroscopyGroup.compatibleGroups(sxm: file, spectra: [spec1, spec2, spec3]).first
    )

    model.dataset.files = [file]
    model.dataset.spectra = [spec1, spec2, spec3]
    model.spectroscopy.spectrumGroupsByFileID[file.id] = [group]

    // Hide the first spectrum -> remaining markers in Grid MUST keep canonical indices [2, 3], matching Single/Legend.
    model.spectroscopy.hiddenSpectrumIDs = [spec1.id]

    let expectedIndexMap = SpectroscopyMarkerIndexing.indexMap(for: file, model: model)
    #expect(expectedIndexMap[spec1.id] == 1)
    #expect(expectedIndexMap[spec2.id] == 2)
    #expect(expectedIndexMap[spec3.id] == 3)

    let gridMarkers = GridBrowserView.markers(for: file, model: model)
    #expect(gridMarkers.map(\.id) == [spec2.id, spec3.id])
    #expect(gridMarkers.map(\.displayIndex) == [2, 3])
}

// MARK: - P1 #4 & P2 #2: exportPNG/QuickLook scaleLocked, .grid stale bounds/frame, Copy Image, .sxm suffix

@MainActor
@Test
func exportPNGAndQuickLookRespectScaleLockedAndGridClearsStaleFrameAndBounds() async throws {
    let tempDir = try makeAuditTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let matrix = Matrix(width: 4, height: 1, values: [0, 10, 20, 1_000])
    let staticReader = AuditStaticMatrixReader(matrix: matrix)
    let coordinator = RenderCoordinator(matrixReader: staticReader)
    let iso = makeAuditIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    defer { model.tearDownWindowResources() }

    let file = SXMMetadata(
        path: tempDir.appendingPathComponent("sxm_sample.SXM"),
        filename: "sxm_sample.SXM",
        header: [:],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        pixels: (width: 4, height: 1),
        scanRange: (x: 10e-9, y: 10e-9),
        scanOffset: (x: 0, y: 0),
        scanAngle: 0,
        scanDir: "up",
        zControllerOn: true,
        channels: [
            SXMChannel(name: "Z", unit: "m", directions: [.fwd, .bwd], kind: .topography),
            SXMChannel(name: "Current", unit: "A", directions: [.fwd], kind: .conductanceOrCurrent),
        ],
        defaultChannel: "Z"
    )

    model.dataset.files = [file]
    model.select(file, trigger: .programmatic)
    model.selectedProcessing = .raw
    model.selectedPalette = .gray

    // Verify P2 #2 filename suffix stripping removes ONLY trailing .sxm (case-insensitive).
    #expect(model.viewer.exportFilename(for: file) == "sxm_sample__Z__fwd__raw.png")
    let leadingDotFile = makeTestSXM(filename: "a.sxm.backup.sxm")
    model.selectedChannel = "Z"
    #expect(model.viewer.exportFilename(for: leadingDotFile) == "a.sxm.backup__Z__fwd__raw.png")

    // Render in Single mode so renderedFrame & automatic scaleMin/scaleMax populate.
    model.setMode(.single)
    await waitUntilAudit { model.selectedRenderState == .ready(fileID: file.id) && model.selectedImage != nil }
    #expect(model.menuCommandState.hasSelectedImage)

    // Returning to Grid clears renderedFrame and disables Copy Image.
    model.setMode(.grid)
    #expect(model.renderedFrame == nil)
    #expect(model.selectedImage == nil)
    #expect(!model.menuCommandState.hasSelectedImage)
    #expect(!model.copySelectedImageToPasteboard(pasteboard: .withUniqueName()))
    #expect(try model.viewer.writeQuickLookPNGFromRenderedFrame(for: file) == nil)

    // Even if scaleMin/scaleMax hold stale bounds [0, 10] with scaleLocked == false,
    // quickLookRenderOptions & exportPNG must NOT clamp to stale bounds.
    model.viewer.scaleLocked = false
    model.viewer.scaleMin = 0
    model.viewer.scaleMax = 10
    model.viewer.selectedProcessing = .raw
    model.viewer.selectedPalette = .gray

    let autoOptions = model.viewer.quickLookRenderOptions(for: file)
    #expect(autoOptions.vmin == nil)
    #expect(autoOptions.vmax == nil)

    let autoExportURL = tempDir.appendingPathComponent("auto.png")
    model.viewer.exportPNG(file: file, to: autoExportURL)
    await waitUntilAudit { FileManager.default.fileExists(atPath: autoExportURL.path) }
    // Value 10 in [0, 1000] auto scale -> ~1% brightness (~2..3), NOT clamped to 255.
    let autoPixel = try pngPixelRedByte(at: autoExportURL, x: 1, y: 0)
    #expect(autoPixel < 20)

    let quickLookAutoURL = try await model.viewer.prepareQuickLookPNGURL(for: file)
    #expect(!quickLookAutoURL.lastPathComponent.contains(".SXM"))
    #expect(try pngPixelRedByte(at: quickLookAutoURL, x: 1, y: 0) < 20)

    // When scaleLocked == true, exportPNG & quickLookRenderOptions DO clamp to [0, 10].
    model.viewer.scaleLocked = true
    let lockedOptions = model.viewer.quickLookRenderOptions(for: file)
    #expect(lockedOptions.vmin == 0)
    #expect(lockedOptions.vmax == 10)

    let lockedExportURL = tempDir.appendingPathComponent("locked.png")
    model.viewer.exportPNG(file: file, to: lockedExportURL)
    await waitUntilAudit { FileManager.default.fileExists(atPath: lockedExportURL.path) }
    let lockedPixel = try pngPixelRedByte(at: lockedExportURL, x: 1, y: 0)
    #expect(lockedPixel == 255)

    // controlsChanged(resetScale: true) & channelChanged() in .grid clear scaleMin/scaleMax when not cross-file locked.
    model.controlsChanged(resetScale: true)
    #expect(!model.scaleLocked)
    #expect(model.scaleMin == nil)
    #expect(model.scaleMax == nil)

    model.viewer.scaleLocked = true
    model.viewer.scaleMin = 1
    model.viewer.scaleMax = 5
    model.selectedChannel = "Current"
    model.channelChanged()
    #expect(!model.scaleLocked)
    #expect(model.scaleMin == nil)
    #expect(model.scaleMax == nil)

    // Changing palette in .grid leaves renderedFrame nil.
    model.applyPalette(.ember, scope: .currentImage)
    #expect(model.renderedFrame == nil)
}

private struct AuditStaticMatrixReader: SXMMatrixReading {
    let matrix: Matrix

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        matrix
    }
}

// MARK: - P1 #5: reconcileFolderChanges deferral guard & isMetadataBusy includes reconcileTask

@MainActor
@Test
func reconcileFolderChangesMarksBusyAndPreservesWatcherAndSizeStateWhenDeferred() async throws {
    let tempDir = try makeAuditTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    try writeAuditSXM(to: tempDir.appendingPathComponent("base.sxm"), modifiedDate: baseDate)

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeAuditIsolatedDefaults()
    defer { iso.cleanup() }
    let model = makeAuditModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.dataset.folderWatcher.probeInterval = .milliseconds(25)
    model.dataset.folderWatcher.requiredStableProbes = 1
    model.openFolder(tempDir)
    await waitUntilAudit { model.datasetLoadState == .ready }

    // Pause watcher auto-reconciliation callback so we control reconcile timing deterministically.
    model.dataset.folderWatcher.onReconciliationNeeded = nil
    let incomingURL = tempDir.appendingPathComponent("approved_incoming.sxm")
    try writeAuditSXM(to: incomingURL, modifiedDate: baseDate.addingTimeInterval(15))
    model.dataset.folderWatcher.enqueueCandidateURLs([incomingURL])
    let incomingKey = DatasetFolderWatcher.canonicalPathKey(incomingURL)
    await waitUntilAudit { model.dataset.folderWatcher.isApproved(canonicalKey: incomingKey) }

    // Reconcile starts -> isMetadataBusy becomes true immediately while reconcileTask is active,
    // and flipping isMetadataMutationInFlight mid-reconcile defers WITHOUT consuming watcher approvals!
    model.dataset.reconcileFolderChanges(fromWatcher: true)
    #expect(model.dataset.reconcileTask != nil)
    #expect(model.isMetadataBusy)

    model.dataset.isMetadataMutationInFlight = true
    await waitUntilAudit { model.dataset.reconcileTask == nil }
    #expect(model.dataset.hasDeferredReconciliation)
    #expect(model.dataset.folderWatcher.isApproved(canonicalKey: incomingKey))
    #expect(!model.files.contains { $0.filename == "approved_incoming.sxm" })

    // Re-attach watcher reconciliation flush: clearing mutation flag runs deferred reconcile and admits file.
    model.dataset.isMetadataMutationInFlight = false
    await waitUntilAudit {
        !model.isMetadataBusy && model.files.contains { $0.filename == "approved_incoming.sxm" }
    }
    #expect(!model.dataset.folderWatcher.isApproved(canonicalKey: incomingKey))
    #expect(model.files.contains { $0.filename == "approved_incoming.sxm" })
}

// MARK: - P2 #3: TagAndDeletionController does not leave dead Undo/Redo entries on failure

@MainActor
@Test
func undoAndRedoRemoveDeadHistoryEntriesWhenRestoreOrTrashFails() async throws {
    let tempDir = try makeAuditTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let trashDir = tempDir.appendingPathComponent(".TrashSim", isDirectory: true)
    try FileManager.default.createDirectory(at: trashDir, withIntermediateDirectories: true)

    let firstURL = tempDir.appendingPathComponent("first.sxm")
    let secondURL = tempDir.appendingPathComponent("second.sxm")
    try writeAuditSXM(to: firstURL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000))
    try writeAuditSXM(to: secondURL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_010))

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeAuditIsolatedDefaults()
    defer { iso.cleanup() }
    let model = makeAuditModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.openFolder(tempDir)
    await waitUntilAudit { model.datasetLoadState == .ready }
    model.dataset.folderWatcher.stop()

    let undoManager = UndoManager()
    model.tagAndDeletion.fallbackUndoManager = undoManager
    model.confirmDeletion = { _ in true }
    var failedTrashAlerts: [[String]] = []
    model.presentDeletionResultAlert = { _, failed in
        failedTrashAlerts.append(failed)
    }
    let failTrashFlag = LockedFlag()
    model.tagAndDeletion.trashFile = { url in
        if failTrashFlag.isTriggered {
            throw NSError(domain: "AuditFixTest", code: 42, userInfo: [NSLocalizedDescriptionKey: "Simulated trash failure"])
        }
        let dest = trashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: dest)
        return dest
    }

    let firstFile = try #require(model.files.first { $0.filename == "first.sxm" })
    let secondFile = try #require(model.files.first { $0.filename == "second.sxm" })

    await model.performDeleteFiles([firstFile])
    await waitUntilAudit { !model.isMetadataBusy }
    // Ensure separate RunLoop undo groups between consecutive deletions.
    try? await Task.sleep(for: .milliseconds(20))
    await model.performDeleteFiles([secondFile])
    await waitUntilAudit { !model.isMetadataBusy }
    #expect(undoManager.canUndo)

    // 1. Undo secondFile fails because a blocking file occupies secondURL -> Redo must NOT remain registered,
    //    and earlier undo entry for firstFile must stay intact.
    try Data("collision".utf8).write(to: secondURL)
    undoManager.undo()
    await waitUntilAudit { !model.isMetadataBusy && model.noticePresentation.banner != nil }
    #expect(model.noticePresentation.banner?.title == "Could not undo deletion")
    if let bannerID = model.noticePresentation.banner?.id {
        model.dismissNoticeBanner(id: bannerID)
    }
    #expect(!undoManager.canRedo)
    #expect(undoManager.canUndo)

    // 2. Undo firstFile succeeds -> Redo is available.
    try? await Task.sleep(for: .milliseconds(20))
    undoManager.undo()
    await waitUntilAudit { !model.isMetadataBusy && model.files.contains { $0.id == firstFile.id } }
    #expect(undoManager.canRedo)

    // 3. Redo firstFile fails because trashFile throws -> Undo must NOT remain registered for the failed redo.
    failTrashFlag.trigger()
    try? await Task.sleep(for: .milliseconds(20))
    undoManager.redo()
    await waitUntilAudit { !model.isMetadataBusy && model.noticePresentation.banner?.title == "Files could not be moved to Trash" }
    #expect(!undoManager.canUndo)
    #expect(model.files.contains { $0.id == firstFile.id })
    #expect(failedTrashAlerts == [[firstFile.filename]])
}

// MARK: - P2 #4: GridThumbnailMarkerOverlay respects colorScheme and WCAG contrast

@MainActor
@Test
func gridThumbnailMarkerOverlayUsesColorSchemePaletteAndContrastingForeground() {
    for index in 0..<8 {
        let style = SpectrumVisualStyle.resolve(index: index)
        let lightBadge = GridThumbnailMarkerOverlay.badgeColors(for: style, colorScheme: .light)
        let darkBadge = GridThumbnailMarkerOverlay.badgeColors(for: style, colorScheme: .dark)

        #expect(lightBadge.fill == spectrumColor(style, for: .light))
        #expect(lightBadge.foreground == spectrumContrastForeground(style, for: .light))
        #expect(darkBadge.fill == spectrumColor(style, for: .dark))
        #expect(darkBadge.foreground == spectrumContrastForeground(style, for: .dark))
        #expect(darkBadge.fill != lightBadge.fill)

        let darkRGB = style.color(forDarkCanvas: true)
        let contrastTarget = darkBadge.foreground == .white
            ? SpectrumRGBColor(red: 0xFF, green: 0xFF, blue: 0xFF)
            : SpectrumRGBColor(red: 0x00, green: 0x00, blue: 0x00)
        #expect(darkRGB.contrastRatio(against: contrastTarget) >= 4.5)
    }
}

// MARK: - P2 #5: MetadataImportPreviewSheet suppresses Try Again on stale-plan failures

@MainActor
@Test
func metadataImportPreviewSheetReplacesTryAgainWithReprepareOnStalePlanErrors() async throws {
    let tempDir = try makeAuditTempDir()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let sxmURL = tempDir.appendingPathComponent("import_target.sxm")
    try writeAuditSXM(to: sxmURL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_000))

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let iso = makeAuditIsolatedDefaults()
    defer { iso.cleanup() }
    let model = makeAuditModel(metadataStore: store, defaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.openFolder(tempDir)
    await waitUntilAudit { model.datasetLoadState == .ready }

    let session = try #require(model.activeDatasetSession)
    let inventoryRevisionID = try #require(model.dataset.datasetInventoryRevisionID)
    let inventory = try DatasetMetadataImportInventory(
        revisionID: inventoryRevisionID,
        sessionID: session.sessionID,
        datasetID: session.datasetID,
        sxmPaths: [try DatasetRelativePath.sxm("import_target.sxm")],
        datFiles: []
    )
    let transfer = try DatasetMetadataTransferV1(
        tags: [try DatasetTagV1(id: UUID(), name: "Imported", sxmPathStrings: ["import_target.sxm"])],
        manualAssociations: [],
        hiddenDATPaths: [],
        spectrumAxisPreferences: []
    )
    let plan = try DatasetMetadataImportPlanner().plan(
        transfer: transfer,
        into: session.verifiedRecord,
        inventory: inventory,
        policy: .safeDefault
    )
    #expect(plan.hasChanges)
    #expect(plan.canApply)

    let workflowBase = MetadataImportWorkflow(
        id: UUID(),
        sourceURL: tempDir.appendingPathComponent("import.json"),
        sessionIdentity: session.identity,
        inventory: inventory,
        fileSignature: nil,
        plan: plan,
        phase: .failed("Metadata import failed: Disk full")
    )

    // Non-stale I/O error still allows Try Again.
    #expect(
        !MetadataImportPreviewSheet.isStalePlanFailure(
            workflow: workflowBase,
            message: "Metadata import failed: Disk full",
            model: model
        )
    )
    #expect(
        MetadataImportPreviewSheet.failureRecoveryAction(
            for: workflowBase,
            message: "Metadata import failed: Disk full",
            model: model
        ) == .retry
    )

    // Stale-plan error messages switch recovery to reprepare (never retry).
    let staleMessages = [
        "Metadata import failed: \(MetadataTransferWorkflowError.inventoryChanged.localizedDescription)",
        MetadataTransferWorkflowError.sessionChanged.localizedDescription,
        "Metadata import failed: \(DatasetMetadataImportApplyError.recordStale.localizedDescription)",
        "Metadata import failed: Dataset files changed after the import preview was made (revision A -> B).",
    ]
    for message in staleMessages {
        var staleWorkflow = workflowBase
        staleWorkflow.phase = .failed(message)
        #expect(
            MetadataImportPreviewSheet.isStalePlanFailure(
                workflow: staleWorkflow,
                message: message,
                model: model
            )
        )
        #expect(
            MetadataImportPreviewSheet.failureRecoveryAction(
                for: staleWorkflow,
                message: message,
                model: model
            ) == .reprepare
        )
    }

    // Inventory revision change also flags the workflow as stale even with a generic message.
    model.dataset.datasetInventoryRevisionID = UUID()
    #expect(
        MetadataImportPreviewSheet.failureRecoveryAction(
            for: workflowBase,
            message: "Metadata import failed: Disk full",
            model: model
        ) == .reprepare
    )

    // Hosted SwiftUI sheet renders cleanly for stale failure.
    model.metadataImportWorkflow = workflowBase
    let hostingView = NSHostingView(rootView: MetadataImportPreviewSheet(model: model))
    hostingView.frame = NSRect(x: 0, y: 0, width: 640, height: 480)
    hostingView.layoutSubtreeIfNeeded()

    // With no active dataset session, stale failure falls back to dismissOnly.
    model.dataset.activeDatasetSession = nil
    #expect(
        MetadataImportPreviewSheet.failureRecoveryAction(
            for: workflowBase,
            message: MetadataTransferWorkflowError.sessionChanged.localizedDescription,
            model: model
        ) == .dismissOnly
    )
}
