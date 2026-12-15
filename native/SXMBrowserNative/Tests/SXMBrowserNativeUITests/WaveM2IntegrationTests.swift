import Foundation
import Observation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private struct StaticWaveM2Bookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? { nil }
    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? { nil }
}

private final class EmptyLegacyTagDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    func migrationCompleted(forKey key: String) throws -> Bool { true }
    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        LegacyTagDefaultsSnapshot(entries: [])
    }
    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {}
}

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM2IntegrationTests-\(UUID().uuidString)", isDirectory: true)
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

private func writeValidSXM(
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

private func makeHeaderOnlySpectrum(
    id: UUID = UUID(),
    filename: String,
    kind: SpectroscopyKind = .bias,
    experiment: String = "Bias Spectroscopy",
    modifiedOffset: TimeInterval = 0
) -> SpectroscopyFile {
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    let modifiedTime = baseDate.addingTimeInterval(modifiedOffset)
    let columns = ["Bias (V)", "Current (A)"]
    let curve = SpectroscopyCurve(
        id: id,
        filename: filename,
        modifiedTime: modifiedTime,
        columns: columns,
        valuesByColumn: [:],
        x: [],
        y: [],
        isDataLoaded: false
    )
    return SpectroscopyFile(
        id: id,
        path: URL(fileURLWithPath: "/tmp/sxm-test/\(filename)"),
        filename: filename,
        kind: kind,
        experiment: experiment,
        modifiedTime: modifiedTime,
        savedTime: nil,
        position: nil,
        xLabel: columns[0],
        yLabel: columns[1],
        colorIndex: 0,
        curve: curve
    )
}

private func makeEagerSpectrum(
    id: UUID = UUID(),
    filename: String,
    colorIndex: Int = 0
) -> SpectroscopyFile {
    let curve = SpectroscopyCurve(
        id: id,
        filename: filename,
        modifiedTime: .distantPast,
        columns: ["Bias (V)", "Current (A)"],
        valuesByColumn: [
            "Bias (V)": [-1.0, 0.0, 1.0],
            "Current (A)": [-2.0, 0.0, 2.0],
        ],
        x: [-1.0, 0.0, 1.0],
        y: [-2.0, 0.0, 2.0],
        isDataLoaded: true
    )
    return SpectroscopyFile(
        id: id,
        path: URL(fileURLWithPath: "/tmp/sxm-test/\(filename)"),
        filename: filename,
        kind: .bias,
        experiment: "Bias Spectroscopy",
        modifiedTime: .distantPast,
        savedTime: nil,
        position: nil,
        xLabel: "Bias (V)",
        yLabel: "Current (A)",
        colorIndex: colorIndex,
        curve: curve
    )
}

@MainActor
private final class CurveLoaderHarness {
    var startedOrder: [String] = []
    var loadCount = 0
    private var slotContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var activeWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    func waitUntilStarted(_ filename: String) async {
        if slotContinuations[filename] != nil || startedOrder.contains(filename) {
            return
        }
        await withCheckedContinuation { continuation in
            activeWaiters[filename] = continuation
        }
    }

    func recordStart(_ filename: String) async {
        loadCount += 1
        startedOrder.append(filename)
        await withCheckedContinuation { continuation in
            slotContinuations[filename] = continuation
            activeWaiters.removeValue(forKey: filename)?.resume()
        }
    }

    func finish(_ filename: String) {
        slotContinuations.removeValue(forKey: filename)?.resume()
    }
}

@Suite(.serialized)
struct WaveM2IntegrationTests {
    @MainActor
    @Test
    func openFolderLoadsHeaderOnlySpectraAssociatesOffMainAndHydratesLazily() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let datasetDir = tempDir.appendingPathComponent("dataset_one", isDirectory: true)
        let secondDir = tempDir.appendingPathComponent("dataset_two", isDirectory: true)
        try FileManager.default.createDirectory(at: datasetDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondDir, withIntermediateDirectories: true)

        let baseTime = Date(timeIntervalSince1970: 1_700_000_000)
        try writeValidSXM(
            to: datasetDir.appendingPathComponent("sample_01.sxm"),
            modifiedDate: baseTime
        )
        try writeValidSXM(
            to: datasetDir.appendingPathComponent("sample_02.sxm"),
            modifiedDate: baseTime.addingTimeInterval(60)
        )
        try writeValidSXM(
            to: secondDir.appendingPathComponent("other.sxm"),
            modifiedDate: baseTime.addingTimeInterval(120)
        )

        let ivText = """
        Experiment\tBias Spectroscopy
        [DATA]
        Bias (V)\tCurrent (A)
        -1.0\t-2.0e-12
        0.0\t0.0
        1.0\t2.0e-12
        """
        try Data(ivText.utf8).write(
            to: datasetDir.appendingPathComponent("sample_01_iv.dat")
        )

        let zText = """
        Experiment\tZ spectroscopy
        [DATA]
        Z rel (m)\tOC M1 Freq. Shift (Hz)
        0.0\t-5.0
        1.0e-10\t-2.5
        """
        try Data(zText.utf8).write(
            to: datasetDir.appendingPathComponent("sample_01_z.dat")
        )

        // Valid header + column names (so scanFolderHeaders loads it), but only 1 valid row -> deferred parse fails.
        let badRowsText = """
        Experiment\tBias Spectroscopy
        [DATA]
        Bias (V)\tCurrent (A)
        0.0\t1.0e-12
        not-a-number\t2.0e-12
        """
        try Data(badRowsText.utf8).write(
            to: datasetDir.appendingPathComponent("sample_02_bad.dat")
        )

        let metadataURL = tempDir.appendingPathComponent("metadata-v1.json")
        let store = DatasetMetadataStore(fileURL: metadataURL)
        let model = AppModel(
            metadataStore: store,
            legacyTagMigrator: LegacyTagMigrator(
                metadataStore: store,
                defaults: EmptyLegacyTagDefaults()
            ),
            folderBookmarker: StaticWaveM2Bookmarker(),
            persistsLastFolder: false
        )

        model.openFolder(datasetDir)
        await waitUntil {
            model.datasetLoadState == .ready && model.activeDatasetSession != nil
        }

        #expect(model.datasetLoadState == .ready)
        #expect(model.dataset.files.count == 2)
        #expect(model.dataset.spectra.count == 3)
        // Header-only initial load: curves must not be parsed eagerly.
        #expect(model.dataset.spectra.allSatisfy { !$0.curve.isDataLoaded })
        #expect(model.dataset.spectra.allSatisfy {
            $0.curve.valuesByColumn.isEmpty && $0.curve.x.isEmpty && $0.curve.y.isEmpty
        })

        let sxm1 = try #require(model.dataset.files.first { $0.filename == "sample_01.sxm" })
        let sxm2 = try #require(model.dataset.files.first { $0.filename == "sample_02.sxm" })
        #expect(model.spectroscopy.spectraByFileID[sxm1.id]?.map(\.filename) == ["sample_01_iv.dat", "sample_01_z.dat"])
        #expect(model.spectroscopy.spectraByFileID[sxm2.id]?.map(\.filename) == ["sample_02_bad.dat"])
        #expect(model.spectroscopy.associatedDATFilenamesByFileID[sxm1.id] == ["sample_01_iv.dat", "sample_01_z.dat"])

        let sxm1Groups = model.spectrumGroups(for: sxm1)
        let sxm2Groups = model.spectrumGroups(for: sxm2)
        #expect(sxm1Groups.count == 2)
        #expect(sxm2Groups.count == 1)

        let ivGroup = try #require(sxm1Groups.first { $0.kind == .bias })
        let zGroup = try #require(sxm1Groups.first { $0.kind == .z })
        let badGroup = try #require(sxm2Groups.first)
        let ivSpectrum = try #require(ivGroup.spectra.first)
        let zSpectrum = try #require(zGroup.spectra.first)
        let badSpectrum = try #require(badGroup.spectra.first)

        #expect(model.curvePipeline.cachedCurve(for: ivSpectrum) == nil)
        #expect(!model.resolvedSpectroscopyGroup(ivGroup).spectra[0].curve.isDataLoaded)
        #expect(model.resolvedSpectroscopyGroup(ivGroup).columnSeries(
            for: ivSpectrum,
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        ) == nil)

        // Lazy hydration populates cache and resolves group curves cleanly.
        await model.ensureCurvesLoaded(for: ivGroup)
        let hydratedIV = try #require(model.curvePipeline.cachedCurve(for: ivSpectrum))
        #expect(hydratedIV.isDataLoaded)
        #expect(hydratedIV.x == [-1.0, 0.0, 1.0])
        #expect(model.curveErrorMessage(for: ivSpectrum) == nil)
        // Unrequested zGroup stays unloaded until needed.
        #expect(model.curvePipeline.cachedCurve(for: zSpectrum) == nil)

        let resolvedIV = model.resolvedSpectroscopyGroup(ivGroup)
        #expect(resolvedIV.id == ivGroup.id)
        #expect(resolvedIV.renderID == ivGroup.renderID)
        #expect(resolvedIV.spectra.allSatisfy { $0.curve.isDataLoaded })
        let ivSeries = try #require(resolvedIV.columnSeries(
            for: resolvedIV.spectra[0],
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        ))
        #expect(ivSeries.x == [-1.0, 0.0, 1.0])
        #expect(ivSeries.y == [-2.0e-12, 0.0, 2.0e-12])

        // Deferred parse failure captures a clean error message without crashing or caching empty data.
        await model.ensureCurvesLoaded(for: badGroup)
        #expect(model.curvePipeline.cachedCurve(for: badSpectrum) == nil)
        let badError = try #require(model.curveErrorMessage(for: badSpectrum))
        #expect(badError.contains("at least 2"))

        // Load zGroup too, then verify per-path invalidation removes only the target path.
        await model.ensureCurvesLoaded(for: zGroup)
        #expect(model.curvePipeline.cachedCurve(for: zSpectrum) != nil)
        model.removeCachedData(for: ivSpectrum.path)
        #expect(model.curvePipeline.cachedCurve(for: ivSpectrum) == nil)
        #expect(model.curvePipeline.cachedCurve(for: zSpectrum) != nil)

        // Opening another folder clears curvePipeline via invalidateAll().
        model.openFolder(secondDir)
        await waitUntil {
            model.folder == secondDir.standardizedFileURL && model.datasetLoadState == .ready
        }
        #expect(model.curvePipeline.cachedCurve(for: zSpectrum) == nil)
        #expect(model.curveErrorMessage(for: badSpectrum) == nil)
        #expect(model.dataset.files.map(\.filename) == ["other.sxm"])
    }

    @MainActor
    @Test
    func curvePipelineEnforcesLIFOAndDeduplicatesAndBoundsLRU() async throws {
        let harness = CurveLoaderHarness()
        let pipeline = SpectroscopyCurvePipeline(
            concurrencyLimit: 4,
            countLimit: 2,
            totalCostLimit: 64 * 1024 * 1024
        ) { file in
            await harness.recordStart(file.filename)
            if Task.isCancelled {
                throw CancellationError()
            }
            return SpectroscopyCurve(
                id: file.curve.id,
                filename: file.filename,
                modifiedTime: file.modifiedTime,
                columns: file.curve.columns,
                valuesByColumn: [
                    "Bias (V)": [0.0, 1.0],
                    "Current (A)": [1.0, 2.0],
                ],
                x: [0.0, 1.0],
                y: [1.0, 2.0],
                isDataLoaded: true
            )
        }

        let initial = (1...4).map { makeHeaderOnlySpectrum(filename: "init_\($0).dat", modifiedOffset: TimeInterval($0)) }
        let queued = ["q1.dat", "q2.dat", "q3.dat", "q4.dat"].enumerated().map { idx, name in
            makeHeaderOnlySpectrum(filename: name, modifiedOffset: TimeInterval(10 + idx))
        }

        let initialTasks = initial.map { file in
            Task { @MainActor in
                await pipeline.loadCurves(for: [file])
            }
        }
        for file in initial {
            await harness.waitUntilStarted(file.filename)
        }

        var queuedTasks: [Task<Void, Never>] = []
        for (index, file) in queued.enumerated() {
            let task = Task { @MainActor in
                await pipeline.loadCurves(for: [file])
            }
            queuedTasks.append(task)
            let expectedWaiters = index + 1
            for _ in 0..<200 {
                if await pipeline.waitingCount == expectedWaiters {
                    break
                }
                await Task.yield()
            }
            #expect(await pipeline.waitingCount == expectedWaiters)
        }

        let expectedWakeOrder = ["q4.dat", "q3.dat", "q2.dat", "q1.dat"]
        for (index, name) in expectedWakeOrder.enumerated() {
            harness.finish(initial[index].filename)
            await harness.waitUntilStarted(name)
        }
        for name in expectedWakeOrder {
            harness.finish(name)
        }
        for task in initialTasks + queuedTasks {
            await task.value
        }

        #expect(Array(harness.startedOrder.suffix(4)) == expectedWakeOrder)
        // countLimit == 2 bounded the cache and evicted older entries via LRU.
        #expect(pipeline.cachedCount == 2)

        // Verify deduplication across concurrent callers for the same spectrum.
        let shared = makeHeaderOnlySpectrum(filename: "shared.dat", modifiedOffset: 99)
        let loadBeforeShared = harness.loadCount
        let waiterA = Task { @MainActor in await pipeline.loadCurves(for: [shared]) }
        let waiterB = Task { @MainActor in await pipeline.loadCurves(for: [shared]) }
        await harness.waitUntilStarted("shared.dat")
        #expect(harness.loadCount == loadBeforeShared + 1)

        waiterA.cancel()
        await Task.yield()
        harness.finish("shared.dat")
        await waiterA.value
        await waiterB.value
        #expect(pipeline.cachedCurve(for: shared) != nil)

        // Verify byte-cost LRU eviction when totalCostLimit is exceeded.
        // Each 2-point curve has 2*3 = 6 Doubles = 48 bytes (2 columns + x + y = 8 Doubles = 64 bytes).
        let byteBounded = SpectroscopyCurvePipeline(
            concurrencyLimit: 4,
            countLimit: 100,
            totalCostLimit: 64
        ) { file in
            SpectroscopyCurve(
                id: file.curve.id,
                filename: file.filename,
                modifiedTime: file.modifiedTime,
                columns: file.curve.columns,
                valuesByColumn: [
                    "Bias (V)": [0.0, 1.0],
                    "Current (A)": [1.0, 2.0],
                ],
                x: [0.0, 1.0],
                y: [1.0, 2.0],
                isDataLoaded: true
            )
        }
        let firstByteFile = makeHeaderOnlySpectrum(filename: "byte_1.dat", modifiedOffset: 1)
        let secondByteFile = makeHeaderOnlySpectrum(filename: "byte_2.dat", modifiedOffset: 2)
        await byteBounded.loadCurves(for: [firstByteFile])
        #expect(byteBounded.cachedCurve(for: firstByteFile) != nil)
        await byteBounded.loadCurves(for: [secondByteFile])
        #expect(byteBounded.cachedCount == 1)
        #expect(byteBounded.cachedByteCount == 64)
        #expect(byteBounded.cachedCurve(for: firstByteFile) == nil)
        #expect(byteBounded.cachedCurve(for: secondByteFile) != nil)
    }

    @MainActor
    @Test
    func eagerSpectraRenderSynchronouslyAndLegendEquatableRemainsAccurate() throws {
        let model = AppModel()
        let sxm = makeTestSXM(filename: "eager.sxm")
        let s1 = makeEagerSpectrum(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000301")!,
            filename: "eager_01.dat",
            colorIndex: 0
        )
        let s2 = makeEagerSpectrum(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000302")!,
            filename: "eager_02.dat",
            colorIndex: 1
        )
        let group = SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [s1, s2])[0]

        let resolved = model.resolvedSpectroscopyGroup(group)
        #expect(resolved.spectra.allSatisfy { $0.curve.isDataLoaded })
        #expect(
            SpectroscopyPlotView.resolveLoadStatus(spectra: resolved.spectra, curveErrors: [:])
                == .ready
        )
        let placeholder = makeHeaderOnlySpectrum(filename: "lazy_01.dat")
        #expect(
            SpectroscopyPlotView.resolveLoadStatus(spectra: [placeholder], curveErrors: [:])
                == .loading(pendingCount: 1, hasLoadedCurves: false)
        )
        #expect(
            SpectroscopyPlotView.resolveLoadStatus(
                spectra: [s1, placeholder],
                curveErrors: [placeholder.id: "Parse error"]
            ) == .failed(messages: ["Parse error"], hasLoadedCurves: true)
        )
        let series = try #require(resolved.columnSeries(
            for: s1,
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        ))
        let path = SpectroscopyPlotView.curvePath(
            series: series,
            plot: CGRect(x: 0, y: 0, width: 100, height: 100),
            ranges: (xMin: -1, xMax: 1, yMin: -2, yMax: 2)
        )
        #expect(!path.isEmpty)
        #expect(model.curvePipeline.cachedCount == 0)

        let onlyFirst = SpectroscopyPresentationProjection(
            groups: [group],
            hiddenSpectrumIDs: [s2.id]
        ).groups[0]
        let onlySecond = SpectroscopyPresentationProjection(
            groups: [group],
            hiddenSpectrumIDs: [s1.id]
        ).groups[0]

        let legend1 = SpectroscopyLegend(model: model, presentation: onlyFirst)
        let legend2 = SpectroscopyLegend(model: model, presentation: onlySecond)
        #expect(legend1 != legend2)

        model.dataset.files = [sxm]
        model.spectroscopy.spectrumGroupsByFileID[sxm.id] = [group]
        model.spectroscopy.spectrumParentIDBySpectrumID[s1.id] = sxm.id
        model.spectroscopy.spectrumParentIDBySpectrumID[s2.id] = sxm.id
        model.select(sxm)
        model.focusSingleSpectrum(s1)
        let legendFocused = SpectroscopyLegend(model: model, presentation: onlyFirst)
        #expect(legend1 != legendFocused)
    }

    @MainActor
    @Test
    func thousandSXMThreeThousandDATScaleBenchmarkUnder100ms() async throws {
        let sxmCount = 1_000
        let spectraCount = 3_000
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        var sxmFiles: [SXMMetadata] = []
        sxmFiles.reserveCapacity(sxmCount)
        for index in (0..<sxmCount).reversed() {
            let filename = String(format: "au111_%04d.sxm", index)
            sxmFiles.append(
                SXMMetadata(
                    path: URL(fileURLWithPath: "/tmp/scale-bench/\(filename)"),
                    filename: filename,
                    header: [:],
                    recordedTime: baseDate.addingTimeInterval(TimeInterval(index * 10)),
                    modifiedTime: baseDate.addingTimeInterval(TimeInterval(index * 10)),
                    pixels: (width: 128, height: 128),
                    scanRange: (x: 10e-9, y: 10e-9),
                    scanOffset: (x: 0, y: 0),
                    scanAngle: 0,
                    scanDir: "up",
                    zControllerOn: true,
                    channels: [
                        SXMChannel(
                            name: "Z",
                            unit: "m",
                            directions: [.fwd],
                            kind: .topography
                        )
                    ],
                    defaultChannel: "Z"
                )
            )
        }

        var spectra: [SpectroscopyFile] = []
        spectra.reserveCapacity(spectraCount)
        for index in 0..<spectraCount {
            let targetIndex = index % sxmCount
            let filename: String
            let modifiedOffset: TimeInterval
            if index.isMultiple(of: 3) {
                filename = String(format: "au111_%04d_spec_%04d.dat", targetIndex, index)
                modifiedOffset = 0
            } else {
                filename = String(format: "bias_curve_%04d.dat", index)
                modifiedOffset = TimeInterval(targetIndex * 10 + 4)
            }
            spectra.append(
                makeHeaderOnlySpectrum(
                    filename: filename,
                    modifiedOffset: modifiedOffset
                )
            )
        }

        let model = AppModel()
        let prevSortMode = model.dataset.sortMode
        let prevSortAscending = model.dataset.sortAscending
        defer {
            model.dataset.sortMode = prevSortMode
            model.dataset.sortAscending = prevSortAscending
        }

        model.dataset.files = sxmFiles
        model.dataset.spectra = spectra
        model.dataset.sortMode = .name
        model.dataset.sortAscending = true

        let clock = ContinuousClock()

        let assocStart = clock.now
        let associations = try SpectroscopyController.computeAssociations(
            spectra: spectra,
            sxmFiles: sxmFiles,
            checkCancellation: false
        )
        let assocElapsed = assocStart.duration(to: clock.now)

        model.applySpectrumAssociations(associations)
        #expect(model.spectroscopy.spectraByFileID.count == sxmCount)
        #expect(model.spectroscopy.associatedDATFilenamesByFileID.count == sxmCount)
        #expect(model.spectroscopy.unassociatedSpectrumIDs.isEmpty)

        let sortStart = clock.now
        let sorted = model.dataset.sortedFiles
        let sortElapsed = sortStart.duration(to: clock.now)
        #expect(sorted.count == sxmCount)
        #expect(sorted.first?.filename == "au111_0000.sxm")

        model.dataset.appliedFilenameSearch = "bias_curve_0778"
        let searchStart = clock.now
        let matched = model.dataset.visibleFiles
        let searchElapsed = searchStart.duration(to: clock.now)
        #expect(matched.map(\.filename) == ["au111_0778.sxm"])

        print("WaveM2 scale check (1000 sxm + 3000 dat): assoc=\(assocElapsed) sort=\(sortElapsed) search=\(searchElapsed)")
        #expect(assocElapsed < .milliseconds(100))
        #expect(sortElapsed < .milliseconds(100))
        #expect(searchElapsed < .milliseconds(100))
    }
}
