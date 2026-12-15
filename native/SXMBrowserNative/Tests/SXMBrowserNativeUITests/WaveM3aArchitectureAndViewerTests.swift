import AppKit
import CoreGraphics
import Foundation
import Observation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import Testing
@testable import SXMBrowserNativeUI

private struct StaticM3aBookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? { nil }
    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? { nil }
}

private final class EmptyM3aLegacyTagDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    func migrationCompleted(forKey key: String) throws -> Bool { true }
    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        LegacyTagDefaultsSnapshot(entries: [])
    }
    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {}
}

private func makeM3aTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM3aTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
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

private func waitUntilAsync(
    maxIterations: Int = 300,
    condition: @MainActor () async -> Bool
) async {
    for _ in 0..<maxIterations {
        if await condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func writeM3aValidSXM(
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

private func makeMultiChannelSXM(
    filename: String,
    modifiedOffset: TimeInterval = 0,
    channels: [SXMChannel],
    defaultChannel: String? = nil
) -> SXMMetadata {
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    return SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-m3a-test/\(filename)"),
        filename: filename,
        header: [:],
        recordedTime: nil,
        modifiedTime: baseDate.addingTimeInterval(modifiedOffset),
        pixels: (width: 16, height: 16),
        scanRange: (x: 10e-9, y: 10e-9),
        scanOffset: (x: 0, y: 0),
        scanAngle: 0,
        scanDir: "up",
        zControllerOn: true,
        channels: channels,
        defaultChannel: defaultChannel ?? channels.first?.name
    )
}

private actor ControllableM3aMatrixProbe {
    struct LoadEvent: Equatable, Sendable {
        let filename: String
        let channel: String
    }

    private var pausedFilenames: Set<String> = []
    private var pausedContinuations: [String: [CheckedContinuation<Void, Never>]] = [:]
    private(set) var events: [LoadEvent] = []
    private var eventWaiters: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func setPaused(_ paused: Bool, forFilename filename: String) {
        if paused {
            pausedFilenames.insert(filename)
        } else {
            pausedFilenames.remove(filename)
            resume(filename: filename)
        }
    }

    func enterLoad(filename: String, channel: String) async {
        events.append(LoadEvent(filename: filename, channel: channel))
        let count = events.count
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in eventWaiters {
            if count >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        eventWaiters = remaining

        if pausedFilenames.contains(filename) {
            await withCheckedContinuation { continuation in
                pausedContinuations[filename, default: []].append(continuation)
            }
        }
    }

    func resume(filename: String) {
        let list = pausedContinuations.removeValue(forKey: filename) ?? []
        for continuation in list {
            continuation.resume()
        }
    }

    func waitUntilEventCount(_ target: Int) async {
        if events.count >= target { return }
        await withCheckedContinuation { continuation in
            eventWaiters.append((target: target, continuation: continuation))
        }
    }

    func loadCount(forFilename filename: String) -> Int {
        events.count { $0.filename == filename }
    }
}

private struct ProbeM3aMatrixReader: SXMMatrixReading {
    let matrix: Matrix
    let probe: ControllableM3aMatrixProbe

    func loadMatrix(
        _ metadata: SXMMetadata,
        key: MatrixKey
    ) async throws -> Matrix {
        try Task.checkCancellation()
        await probe.enterLoad(filename: metadata.filename, channel: key.channel)
        try Task.checkCancellation()
        return matrix
    }
}

private struct FastM3aRenderBackend: RenderBackend {
    let imageProbe: ControllableM3aMatrixProbe?

    init(imageProbe: ControllableM3aMatrixProbe? = nil) {
        self.imageProbe = imageProbe
    }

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
        if let imageProbe {
            await imageProbe.enterLoad(filename: "__image__", channel: options.channel)
        }
        return makeTestImage(width: matrix.width, height: matrix.height)
    }
}

private func makeIsolatedDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM3aTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

// MARK: - S-04 SelectionController, Single Up/Down & MenuCommandState Isolation

@MainActor
@Test
func selectionControllerMaintainsO1IndicesRevealTriggerRulesAndSingleArrowStepping() {
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    let f1 = makeTestSXM(filename: "01_alpha.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "02_beta.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "03_gamma.sxm", modifiedOffset: 30)
    let f4 = makeTestSXM(filename: "04_delta.sxm", modifiedOffset: 40)
    model.dataset.files = [f1, f2, f3, f4]

    #expect(model.selectionController.visibleIDs == [f1.id, f2.id, f3.id, f4.id])
    #expect(model.selectionController.fileByID.count == 4)
    #expect(model.selectionController.visibleIndexByID[f3.id] == 2)

    // Pointer clicks update selection & trigger without requesting scroll reveal.
    let initialRevealID = model.selectionController.scrollRevealRequestID
    model.select(f2, modifiers: [], trigger: .pointer)
    #expect(model.selectedFile?.id == f2.id)
    #expect(model.selectionController.lastSelectionTrigger == .pointer)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)
    #expect(model.selectionController.selectedPositionText == "2 / 4")

    // Programmatic and keyboard selections DO request scroll reveal.
    model.select(f3, trigger: .programmatic)
    let afterProgrammaticRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterProgrammaticRevealID != initialRevealID)

    // Single mode supports both .up/.down and .left/.right arrow stepping.
    model.mode = .single
    model.moveSelectionForArrow(.down)
    #expect(model.selectedID == f4.id)
    #expect(model.selectionController.lastSelectionTrigger == .keyboard(isRepeat: false))
    let afterDownRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterDownRevealID != afterProgrammaticRevealID)

    model.moveSelectionForArrow(.up, isRepeat: true)
    #expect(model.selectedID == f3.id)
    #expect(model.selectionController.lastSelectionTrigger == .keyboard(isRepeat: true))
    #expect(model.selectionController.scrollRevealRequestID != afterDownRevealID)

    // Home / End boundary jumps and page stepping work accurately.
    model.jumpToBoundary(start: true)
    #expect(model.selectedID == f1.id)
    model.jumpToBoundary(start: false)
    #expect(model.selectedID == f4.id)

    model.mode = .grid
    model.setGridNavigationColumnCount(2)
    model.select(f1, trigger: .programmatic)
    model.stepPage(forward: true)
    #expect(model.selectedID == f4.id)
    model.stepPage(forward: false)
    #expect(model.selectedID == f1.id)

    // Filtered visibleFiles updates O(1) index map cleanly.
    model.dataset.appliedFilenameSearch = "beta"
    #expect(model.selectionController.visibleIDs == [f2.id])
    #expect(model.selectionController.visibleIndexByID[f2.id] == 0)
    #expect(model.selectionController.visibleIndexByID[f1.id] == nil)
}

@MainActor
@Test
func menuCommandStateIgnoresIntermediateViewerPanAndZoomMutations() async {
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let probe = ControllableM3aMatrixProbe()
    let coordinator = RenderCoordinator(
        matrixReader: ProbeM3aMatrixReader(matrix: matrix, probe: probe),
        backend: FastM3aRenderBackend()
    )
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    let f1 = makeTestSXM(filename: "zoom_01.sxm")
    model.dataset.files = [f1]
    model.select(f1, trigger: .programmatic)
    model.setMode(.single)
    await waitUntil { model.selectedImage != nil }

    model.reconcileViewerGeometry(
        imageSize: CGSize(width: 100, height: 100),
        viewportSize: CGSize(width: 200, height: 200)
    )
    model.setViewerScale(2.0)

    let menuStateChanged = LockedFlag()
    withObservationTracking {
        _ = model.menuCommandState
    } onChange: {
        menuStateChanged.trigger()
    }

    // Pan & intermediate scale stay strictly inside (minScale..<maxScale), so MenuCommandState is unchanged.
    model.setViewerScale(3.0)
    var panned = model.viewer.viewerTransform
    panned.pan(by: ViewerPoint(x: 12, y: -8))
    model.commitViewerTransform(panned)

    #expect(model.viewer.viewerTransform.scale == 3.0)
    #expect(!menuStateChanged.isTriggered)
}

// MARK: - S-01 No-Flash Placeholder, >80ms Spinner, Key-Repeat Debounce & ±1 Prefetch

@MainActor
@Test
func singleViewerUsesTransitionPlaceholderAndDelayedSpinnerAcrossSwitches() async {
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let loadProbe = ControllableM3aMatrixProbe()
    let imageProbe = ControllableM3aMatrixProbe()
    let coordinator = RenderCoordinator(
        matrixReader: ProbeM3aMatrixReader(matrix: matrix, probe: loadProbe),
        backend: FastM3aRenderBackend(imageProbe: imageProbe)
    )
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    let f1 = makeTestSXM(filename: "s01_first.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "s01_second.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "s01_third.sxm", modifiedOffset: 30)
    model.dataset.files = [f1, f2, f3]

    // Seed cached thumbnail ONLY for f2 (leave f3 uncached to verify prior-frame fallback).
    let thumbF2 = await model.thumbnail(for: f2)
    #expect(thumbF2 != nil)

    model.mode = .single
    model.select(f1, trigger: .programmatic)
    await waitUntil { model.selectedRenderState == .ready(fileID: f1.id) }
    #expect(!model.viewer.showsDelayedLoadingIndicator)
    #expect(!model.viewer.isRendering)

    // Pause RenderBackend image generation to inspect cached-thumbnail placeholder + >80 ms spinner.
    await imageProbe.setPaused(true, forFilename: "__image__")
    model.select(f2, trigger: .pointer)

    #expect(model.viewer.transitionPlaceholderImage != nil)
    #expect(!model.viewer.transitionPlaceholderIsPriorFrame)
    #expect(model.viewer.hasTransitionPlaceholder)
    #expect(model.selectedRenderState == .loading(fileID: f2.id))
    #expect(model.viewer.isRendering)
    #expect(!model.viewer.showsDelayedLoadingIndicator)

    // Wait >80 ms while f2 is still loading -> delayed loading indicator flips true.
    await waitUntil { model.viewer.showsDelayedLoadingIndicator }
    #expect(model.viewer.showsDelayedLoadingIndicator)
    #expect(model.viewer.transitionPlaceholderImage != nil)

    await imageProbe.setPaused(false, forFilename: "__image__")
    await waitUntil { model.selectedRenderState == .ready(fileID: f2.id) }
    #expect(!model.viewer.showsDelayedLoadingIndicator)
    #expect(model.viewer.transitionPlaceholderImage == nil)
    #expect(!model.viewer.isRendering)

    // Switch to uncached f3 -> falls back to prior frame from f2 (no blank flash!).
    await imageProbe.setPaused(true, forFilename: "__image__")
    model.select(f3, trigger: .pointer)
    #expect(model.viewer.transitionPlaceholderImage != nil)
    #expect(model.viewer.transitionPlaceholderIsPriorFrame)
    #expect(model.viewer.hasTransitionPlaceholder)

    await imageProbe.setPaused(false, forFilename: "__image__")
    await waitUntil { model.selectedRenderState == .ready(fileID: f3.id) }
    #expect(!model.viewer.transitionPlaceholderIsPriorFrame)
    #expect(model.viewer.transitionPlaceholderImage == nil)
}

@MainActor
@Test
func keyRepeatDebouncesRendersWhileUpdatingSelectionImmediatelyAndPrefetchesNeighbors() async {
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let probe = ControllableM3aMatrixProbe()
    let coordinator = RenderCoordinator(
        matrixReader: ProbeM3aMatrixReader(matrix: matrix, probe: probe),
        backend: FastM3aRenderBackend()
    )
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    let f0 = makeTestSXM(filename: "seq_0.sxm", modifiedOffset: 10)
    let f1 = makeTestSXM(filename: "seq_1.sxm", modifiedOffset: 20)
    let f2 = makeTestSXM(filename: "seq_2.sxm", modifiedOffset: 30)
    let f3 = makeTestSXM(filename: "seq_3.sxm", modifiedOffset: 40)
    let f4 = makeTestSXM(filename: "seq_4.sxm", modifiedOffset: 50)
    model.dataset.files = [f0, f1, f2, f3, f4]

    model.mode = .single
    model.select(f0, trigger: .programmatic)
    await waitUntil { model.selectedRenderState == .ready(fileID: f0.id) }
    // Wait briefly so neighbor prefetch around f0 (f1) settles before key-repeat phase.
    await waitUntilAsync { await probe.loadCount(forFilename: f1.filename) >= 1 }

    // Rapid key-repeat burst: f1 -> f2 -> f3 within <15 ms.
    model.moveSelectionForArrow(.right, isRepeat: true)
    model.moveSelectionForArrow(.right, isRepeat: true)
    model.moveSelectionForArrow(.right, isRepeat: true)

    // Selection moves at 0 ms while trailing 40 ms debounce suppresses intermediate f2 load.
    #expect(model.selectedID == f3.id)
    #expect(model.viewer.selectionRenderDebounceTask != nil)

    // After debounce + render completion, f3 renders and ±1 neighbors (f4, f2) are prefetched.
    await waitUntil { model.selectedRenderState == .ready(fileID: f3.id) }
    await waitUntilAsync {
        let count4 = await probe.loadCount(forFilename: f4.filename)
        let count2 = await probe.loadCount(forFilename: f2.filename)
        return count4 >= 1 && count2 >= 1
    }

    #expect(await probe.loadCount(forFilename: f2.filename) == 1)
    #expect(await probe.loadCount(forFilename: f3.filename) == 1)
    #expect(await probe.loadCount(forFilename: f4.filename) == 1)

    // Accessing f4 again with .primary hits RenderCoordinator cache without a second disk read.
    _ = try? await coordinator.matrix(
        for: f4,
        key: MatrixKey(channel: "Z", direction: .fwd),
        priority: .userInitiated,
        cachePolicy: .primary
    )
    #expect(await probe.loadCount(forFilename: f4.filename) == 1)
}

// MARK: - S-09 Status Deduplication & S-11 Off-Main PNG Export + Bounded Drag Payloads

@MainActor
@Test
func statusDeduplicatesEqualWritesExportWritesPNGOffMainAndDragPayloadsStayBounded() async throws {
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let coordinator = RenderCoordinator(
        matrixReader: ProbeM3aMatrixReader(
            matrix: matrix,
            probe: ControllableM3aMatrixProbe()
        ),
        backend: FastM3aRenderBackend()
    )
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    let file = makeTestSXM(filename: "export_sample.sxm")
    model.dataset.files = [file]
    model.select(file, trigger: .programmatic)

    // Status deduplication: repeated identical assignment does not fire @Observable.
    model.dataset.status = "Steady state"
    let statusChangedOnDuplicate = LockedFlag()
    withObservationTracking {
        _ = model.dataset.status
    } onChange: {
        statusChangedOnDuplicate.trigger()
    }
    model.dataset.status = "Steady state"
    #expect(!statusChangedOnDuplicate.isTriggered)

    // Off-MainActor PNG export writes valid PNG signature and posts Toast.
    let tempDir = try makeM3aTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let pngURL = tempDir.appendingPathComponent("out.png")
    model.viewer.exportPNG(file: file, to: pngURL)

    await waitUntil {
        FileManager.default.fileExists(atPath: pngURL.path)
            && model.noticePresentation.toast?.title == "PNG exported"
    }
    let exportedData = try Data(contentsOf: pngURL)
    #expect(exportedData.starts(with: [0x89, 0x50, 0x4E, 0x47]))

    // Drag payloads are capped at 16 entries (FIFO eviction) and support explicit cleanup.
    let spectrum = SpectroscopyFile(
        id: UUID(),
        path: tempDir.appendingPathComponent("spec_01.dat"),
        filename: "spec_01.dat",
        kind: .bias,
        experiment: "Bias Spectroscopy",
        modifiedTime: Date(),
        savedTime: nil,
        position: nil,
        xLabel: "Bias (V)",
        yLabel: "Current (A)",
        colorIndex: 0,
        curve: SpectroscopyCurve(
            id: UUID(),
            filename: "spec_01.dat",
            modifiedTime: Date(),
            columns: ["Bias (V)", "Current (A)"],
            valuesByColumn: [:],
            x: [],
            y: [],
            isDataLoaded: false
        )
    )
    var tokens: [String] = []
    for _ in 0..<20 {
        tokens.append(model.dragToken(for: spectrum))
    }
    #expect(model.spectroscopy.spectrumDragPayloads.count == 16)
    #expect(model.spectroscopy.spectrumDragPayloads[tokens[0]] == nil)
    #expect(model.spectroscopy.spectrumDragPayloads[tokens[19]] != nil)

    model.spectroscopy.clearDragPayload(forToken: tokens[19])
    #expect(model.spectroscopy.spectrumDragPayloads.count == 15)
    model.spectroscopy.clearAllDragPayloads()
    #expect(model.spectroscopy.spectrumDragPayloads.isEmpty)
}

// MARK: - S-08 Toast Feedback on Validation Rejections

@MainActor
@Test
func validationRejectionsEmitLightToastFeedbackAcrossControllers() {
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)

    model.viewer.setScaleLockedAcrossFiles(true)
    #expect(model.noticePresentation.toast?.title == "Color scale unavailable")
    #expect(model.noticePresentation.toast?.severity == .information)

    model.viewer.setChannelLockedAcrossFiles(true)
    #expect(model.noticePresentation.toast?.title == "No channel selected")

    model.toggleTag(atSlot: 3)
    #expect(model.noticePresentation.toast?.title == "Tag metadata unavailable")
    #expect(model.noticePresentation.toast?.severity == .warning)

    model.resetManualSpectrumAssociations(for: [])
    #expect(model.noticePresentation.toast?.title == "No spectra selected")
    #expect(model.noticePresentation.toast?.severity == .information)
}

// MARK: - X-02 Cross-File Scale Lock, Unit Auto-Unlock & Channel Lock

@MainActor
@Test
func crossFileScaleLockPreservesMatchingUnitAndAutoUnlocksOnUnitChange() async {
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let probe = ControllableM3aMatrixProbe()
    let coordinator = RenderCoordinator(
        matrixReader: ProbeM3aMatrixReader(matrix: matrix, probe: probe),
        backend: FastM3aRenderBackend()
    )
    let iso = makeIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )

    let zMeters = SXMChannel(name: "Z", unit: "m", directions: [.fwd, .bwd], kind: .topography)
    let currentAmps = SXMChannel(name: "Current", unit: "A", directions: [.fwd], kind: .conductanceOrCurrent)
    let dfHz = SXMChannel(name: "Frequency Shift", unit: "Hz", directions: [.fwd], kind: .afm)

    let f1 = makeMultiChannelSXM(
        filename: "lock_1.sxm",
        modifiedOffset: 10,
        channels: [zMeters, currentAmps],
        defaultChannel: "Z"
    )
    let f2 = makeMultiChannelSXM(
        filename: "lock_2.sxm",
        modifiedOffset: 20,
        channels: [zMeters, dfHz],
        defaultChannel: "Z"
    )
    let f3 = makeMultiChannelSXM(
        filename: "lock_3.sxm",
        modifiedOffset: 30,
        channels: [currentAmps],
        defaultChannel: "Current"
    )
    model.dataset.files = [f1, f2, f3]

    model.mode = .single
    model.select(f1, trigger: .programmatic)
    await waitUntil { model.selectedRenderState == .ready(fileID: f1.id) }

    // Set manual scale and enable both cross-file channel + scale locks.
    model.updateScale(min: 2.0, max: 11.0)
    await waitUntil { model.renderedFrame?.request.fileID == f1.id && model.scaleMin == 2.0 }

    model.toggleScaleLockAcrossFiles()
    model.toggleChannelLockAcrossFiles()
    #expect(model.isScaleLockedAcrossFiles)
    #expect(model.viewer.lockedScaleUnit == "m")
    #expect(model.scaleLocked)
    #expect(model.isChannelLockedAcrossFiles)
    #expect(model.viewer.lockedChannelKind == .topography)
    #expect(model.menuCommandState.isScaleLockedAcrossFiles)
    #expect(model.menuCommandState.isChannelLockedAcrossFiles)

    // Switch to f2 which has "Z" in "m" -> scale range + lock stay intact!
    model.select(f2, trigger: .programmatic)
    await waitUntil { model.selectedRenderState == .ready(fileID: f2.id) }
    #expect(model.selectedChannel == "Z")
    #expect(model.isScaleLockedAcrossFiles)
    #expect(model.scaleMin == 2.0)
    #expect(model.scaleMax == 11.0)

    // Switch to f3 whose only channel is "Current" ("A" != "m") -> scale lock clears with Toast!
    model.select(f3, trigger: .programmatic)
    await waitUntil { model.selectedRenderState == .ready(fileID: f3.id) }
    #expect(model.selectedChannel == "Current")
    #expect(!model.isScaleLockedAcrossFiles)
    #expect(model.viewer.lockedScaleUnit == nil)
    #expect(!model.scaleLocked)
    #expect(model.noticePresentation.toast?.title == "Scale lock cleared")
    #expect(model.noticePresentation.toast?.severity == .warning)
}

// MARK: - X-03 Option+1..9 Slot Tagging & X-04 Session State Restoration & D10 Reset

@MainActor
@Test
func optionSlotTaggingTogglesTagsOnSelectedFiles() async throws {
    let tempDir = try makeM3aTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let f1URL = tempDir.appendingPathComponent("tag_01.sxm")
    let f2URL = tempDir.appendingPathComponent("tag_02.sxm")
    try writeM3aValidSXM(to: f1URL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_010))
    try writeM3aValidSXM(to: f2URL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_020))

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let suiteName = "WaveM3aTests-X03-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
        metadataStore: store,
        legacyTagMigrator: LegacyTagMigrator(metadataStore: store, defaults: EmptyM3aLegacyTagDefaults()),
        folderBookmarker: StaticM3aBookmarker(),
        persistsLastFolder: false,
        userDefaults: defaults
    )
    model.openFolder(tempDir)
    await waitUntil { !model.isLoading && model.datasetLoadState == .ready }

    model.tagAndDeletion.createTag(named: "Good Scan", adding: [])
    await waitUntil { model.tags.count == 1 && !model.dataset.isMetadataBusy }

    // Empty slot emits Toast instead of silently failing.
    model.toggleTag(atSlot: 1)
    #expect(model.noticePresentation.toast?.title == "Tag slot 2 unavailable")

    // Slot 0 adds tag to both selected files, then toggles back off.
    model.selectAll()
    #expect(model.selectedCount == 2)

    model.toggleTag(atSlot: 0)
    await waitUntil { model.tags.first?.sxmPaths.count == 2 && !model.dataset.isMetadataBusy }
    #expect(model.tags.first?.sxmPaths.count == 2)

    model.toggleTag(atSlot: 0)
    await waitUntil { model.tags.first?.sxmPaths.isEmpty == true && !model.dataset.isMetadataBusy }
    #expect(model.tags.first?.sxmPaths.isEmpty == true)
}

@MainActor
@Test
func sessionStateRestoresLastSelectionAndDisplayPreferencesFromUserDefaultsOnly() async throws {
    let tempDir = try makeM3aTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let alphaURL = tempDir.appendingPathComponent("01_alpha.sxm")
    let betaURL = tempDir.appendingPathComponent("02_beta.sxm")
    try writeM3aValidSXM(to: alphaURL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_010))
    try writeM3aValidSXM(to: betaURL, modifiedDate: Date(timeIntervalSince1970: 1_700_000_020))

    let metadataURL = tempDir.appendingPathComponent("metadata-v1.json")
    let suiteName = "WaveM3aTests-X04-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    func makeIsolatedModel() -> AppModel {
        let store = DatasetMetadataStore(fileURL: metadataURL)
        return AppModel(
            metadataStore: store,
            legacyTagMigrator: LegacyTagMigrator(metadataStore: store, defaults: EmptyM3aLegacyTagDefaults()),
            folderBookmarker: StaticM3aBookmarker(),
            persistsLastFolder: false,
            userDefaults: defaults
        )
    }

    let firstModel = makeIsolatedModel()
    firstModel.openFolder(tempDir)
    await waitUntil { !firstModel.isLoading && firstModel.datasetLoadState == .ready }

    let beta = try #require(firstModel.dataset.files.first { $0.filename == "02_beta.sxm" })
    firstModel.select(beta, trigger: .pointer)
    firstModel.selectedProcessing = .lineLinear
    firstModel.invertPalette = true
    firstModel.selectedPalette = .gwyddion
    firstModel.controlsChanged()

    // Ensure session preferences stay in UserDefaults and NEVER pollute metadata-v1.json.
    if FileManager.default.fileExists(atPath: metadataURL.path) {
        let rawMetadata = try String(contentsOf: metadataURL, encoding: .utf8)
        #expect(!rawMetadata.contains("lineLinear"))
        #expect(!rawMetadata.contains("gwyddion"))
    }

    // Reopening the folder restores beta selection + per-channel processing/invert/palette.
    let secondModel = makeIsolatedModel()
    secondModel.openFolder(tempDir)
    await waitUntil { !secondModel.isLoading && secondModel.datasetLoadState == .ready }
    #expect(secondModel.selectedFile?.filename == "02_beta.sxm")
    #expect(secondModel.selectedChannel == "Z")
    #expect(secondModel.selectedProcessing == .lineLinear)
    #expect(secondModel.invertPalette)
    #expect(secondModel.selectedPalette == .gwyddion)

    // Opening with an explicit file URL overrides the restored selection.
    let thirdModel = makeIsolatedModel()
    thirdModel.openFolder(tempDir, selecting: alphaURL)
    await waitUntil { !thirdModel.isLoading && thirdModel.datasetLoadState == .ready }
    #expect(thirdModel.selectedFile?.filename == "01_alpha.sxm")
}

@MainActor
@Test
func manualAssociationResetRemovesDatEntriesAndRestoresAutomaticGrouping() async throws {
    let tempDir = try makeM3aTempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let aURL = tempDir.appendingPathComponent("a_001.sxm")
    let bURL = tempDir.appendingPathComponent("b_002.sxm")
    let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
    try writeM3aValidSXM(to: aURL, modifiedDate: baseTime)
    try writeM3aValidSXM(to: bURL, modifiedDate: baseTime.addingTimeInterval(30))

    let datText = """
    Experiment\tBias Spectroscopy
    [DATA]
    Bias (V)\tCurrent (A)
    -1.0\t-1.0e-12
    1.0\t1.0e-12
    """
    let datURL = tempDir.appendingPathComponent("a_001_bias.dat")
    try Data(datText.utf8).write(to: datURL)
    try FileManager.default.setAttributes(
        [.modificationDate: baseTime.addingTimeInterval(5)],
        ofItemAtPath: datURL.path
    )

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let suiteName = "WaveM3aTests-D10-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
        metadataStore: store,
        legacyTagMigrator: LegacyTagMigrator(metadataStore: store, defaults: EmptyM3aLegacyTagDefaults()),
        folderBookmarker: StaticM3aBookmarker(),
        persistsLastFolder: false,
        userDefaults: defaults
    )
    model.openFolder(tempDir)
    await waitUntil { !model.isLoading && model.datasetLoadState == .ready }

    let fileA = try #require(model.dataset.files.first { $0.filename == "a_001.sxm" })
    let fileB = try #require(model.dataset.files.first { $0.filename == "b_002.sxm" })
    let spectrum = try #require(model.dataset.spectra.first { $0.filename == "a_001_bias.dat" })

    #expect(model.manualAssociationResolution(for: spectrum) == .automaticAllowed)
    #expect(model.spectra(for: fileA).map(\.id) == [spectrum.id])

    let dragToken = model.dragToken(for: spectrum)
    #expect(model.associateSpectra(fromDragToken: dragToken, to: fileB))
    await waitUntil { !model.dataset.isMetadataBusy && model.manualAssociationResolution(for: spectrum) == .manual(sxmID: fileB.id) }

    #expect(model.spectra(for: fileB).map(\.id) == [spectrum.id])
    #expect(model.spectra(for: fileA).isEmpty)

    model.resetManualSpectrumAssociations(for: [spectrum])
    await waitUntil { !model.dataset.isMetadataBusy && model.manualAssociationResolution(for: spectrum) == .automaticAllowed }

    #expect(model.manualAssociationResolution(for: spectrum) == .automaticAllowed)
    #expect(model.spectra(for: fileA).map(\.id) == [spectrum.id])
    #expect(model.spectra(for: fileB).isEmpty)
    #expect(model.dataset.activeDatasetSession?.verifiedRecord.manualAssociations.isEmpty == true)
}
