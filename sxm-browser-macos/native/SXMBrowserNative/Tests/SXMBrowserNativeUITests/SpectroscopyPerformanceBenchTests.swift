import Foundation
import Observation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private func resolveBenchExamplesGraphDir(filePath: String = #filePath) -> URL? {
    let fm = FileManager.default
    if let override = ProcessInfo.processInfo.environment["SXM_BROWSER_EXAMPLES_DIR"],
       !override.isEmpty {
        let candidate = URL(fileURLWithPath: override, isDirectory: true)
            .appendingPathComponent("example-graph", isDirectory: true)
            .standardizedFileURL
        if fm.fileExists(atPath: candidate.path) {
            return candidate
        }
    }
    var cursor = URL(fileURLWithPath: filePath).deletingLastPathComponent()
    while cursor.path != "/" {
        let dotGit = cursor.appendingPathComponent(".git", isDirectory: false)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir),
           !isDir.boolValue,
           let pointer = try? String(contentsOf: dotGit, encoding: .utf8) {
            for line in pointer.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("gitdir:") else { continue }
                let rawTarget = trimmed.dropFirst("gitdir:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let gitDir = rawTarget.hasPrefix("/")
                    ? URL(fileURLWithPath: rawTarget, isDirectory: true).standardizedFileURL
                    : cursor.appendingPathComponent(rawTarget, isDirectory: true).standardizedFileURL
                if let range = gitDir.path.range(of: "/.git/worktrees/") {
                    let mainRoot = URL(fileURLWithPath: String(gitDir.path[..<range.lowerBound]), isDirectory: true)
                    let graphDir = mainRoot
                        .appendingPathComponent("examples/example-graph", isDirectory: true)
                    if fm.fileExists(atPath: graphDir.path) {
                        return graphDir
                    }
                }
            }
        }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path { break }
        cursor = parent
    }
    return nil
}

private func writeSyntheticDATFile(
    to url: URL,
    rows: Int,
    columns: Int,
    experiment: String,
    seed: Int
) throws {
    var colNames: [String] = ["Bias calc (V)", "Current (A)", "OC M1 Freq. Shift (Hz)"]
    for col in 3..<columns {
        colNames.append("Aux \(col) (V)")
    }
    var buffer = String()
    buffer.reserveCapacity(rows * columns * 16 + 512)
    buffer.append("Experiment\t\(experiment)\r\n")
    buffer.append("Saved Date\t19.06.2026 19:18:07\r\n")
    buffer.append("X (m)\t82.3144E-9\r\n")
    buffer.append("Y (m)\t-106.941E-9\r\n")
    buffer.append("Final Z (m)\tN/A\r\n")
    buffer.append("[DATA]\r\n")
    buffer.append(colNames.joined(separator: "\t"))
    buffer.append("\r\n")

    for row in 0..<rows {
        let bias = -1.0 + 2.0 * Double(row) / Double(max(1, rows - 1))
        let current = bias * 1.25e-10 + Double((seed + row) % 17) * 1e-13
        let df = -4.5 + 0.001 * Double(row)
        buffer.append(String(format: "%.6E\t%.6E\t%.6E", bias, current, df))
        for col in 3..<columns {
            if col == columns - 1 && (row % 250 == 125) {
                buffer.append("\tNaN")
            } else {
                let val = Double(col) * 0.1 + bias * 0.05
                buffer.append(String(format: "\t%.6E", val))
            }
        }
        buffer.append("\r\n")
    }
    try Data(buffer.utf8).write(to: url)
}

@MainActor
private final class ObservationTrackerCounter {
    var evaluationCount = 0
    var invalidationCount = 0
    var isActive = true
}

@MainActor
private func trackCard(
    presentation: PresentedSpectroscopyGroup,
    model: AppModel,
    counter: ObservationTrackerCounter,
    simulatePlotWork: Bool = false
) {
    guard counter.isActive else { return }
    counter.evaluationCount += 1
    withObservationTracking {
        let context = model.resolvedPlotContext(for: presentation)
        if simulatePlotWork {
            let loadedCount = context.visibleSpectra.filter { $0.curve.isDataLoaded }.count
            if loadedCount > 0 {
                let ranges = SpectroscopyPlotView.dataRanges(
                    for: context.visibleSpectra,
                    in: context.group,
                    xColumn: context.xColumn,
                    yColumn: context.yColumn
                )
                for spec in context.visibleSpectra where spec.curve.isDataLoaded {
                    if let series = context.group.columnSeries(
                        for: spec,
                        xColumn: context.xColumn,
                        yColumn: context.yColumn
                    ) {
                        _ = SpectroscopyPlotView.curvePath(
                            series: series,
                            plot: CGRect(x: 70, y: 20, width: 240, height: 180),
                            ranges: ranges,
                            liveResizing: false
                        )
                    }
                }
            }
        }
    } onChange: {
        Task { @MainActor in
            guard counter.isActive else { return }
            counter.invalidationCount += 1
            trackCard(
                presentation: presentation,
                model: model,
                counter: counter,
                simulatePlotWork: simulatePlotWork
            )
        }
    }
}

@Suite(.serialized)
struct SpectroscopyPerformanceBenchTests {
    @MainActor
    @Test
    func profileBaselineAndRegressionEndToEndCurveLoading() async throws {
        let clock = ContinuousClock()
        let parser = SpectroscopyParser()

        // 1. Profile real examples/example-graph if available on disk
        if let graphDir = resolveBenchExamplesGraphDir() {
            let tScan0 = clock.now
            let sxmReport = try SXMParser().scanFolder(graphDir)
            let headerReport = try await parser.scanFolderHeaders(graphDir, maxConcurrency: 6)
            let scanMs = tScan0.duration(to: clock.now).asMilliseconds

            let tParse0 = clock.now
            var totalExampleRows = 0
            for file in headerReport.items {
                let curve = try parser.loadCurveData(for: file)
                totalExampleRows += curve.x.count
            }
            let parseMs = tParse0.duration(to: clock.now).asMilliseconds

            let exampleAssoc = try SpectroscopyController.computeAssociations(
                spectra: headerReport.items,
                sxmFiles: sxmReport.items,
                checkCancellation: false
            )
            let groups = sxmReport.items.flatMap { exampleAssoc.groupsByFileID[$0.id] ?? [] }
            let presentations = groups.map { PresentedSpectroscopyGroup(group: $0, visibleSpectra: $0.spectra) }
            let model = AppModel(persistsLastFolder: false)
            let counter = ObservationTrackerCounter()
            for pres in presentations {
                trackCard(presentation: pres, model: model, counter: counter, simulatePlotWork: true)
            }

            let tGrid0 = clock.now
            let tasks = groups.map { group in
                Task { @MainActor in
                    await model.ensureCurvesLoaded(for: group)
                }
            }
            for task in tasks {
                await task.value
            }
            // Allow MainActor observation callbacks to drain
            await Task.yield()
            await Task.yield()
            let gridMs = tGrid0.duration(to: clock.now).asMilliseconds
            counter.isActive = false

            let tRender0 = clock.now
            for group in groups {
                let resolved = model.resolvedSpectroscopyGroup(group)
                let ranges = SpectroscopyPlotView.dataRanges(
                    for: resolved.spectra,
                    in: resolved,
                    xColumn: resolved.xLabel,
                    yColumn: resolved.yLabel
                )
                for spec in resolved.spectra {
                    if let series = resolved.columnSeries(for: spec, xColumn: resolved.xLabel, yColumn: resolved.yLabel) {
                        _ = SpectroscopyPlotView.curvePath(
                            series: series,
                            plot: CGRect(x: 0, y: 0, width: 240, height: 180),
                            ranges: ranges,
                            liveResizing: false
                        )
                    }
                }
            }
            let renderMs = tRender0.duration(to: clock.now).asMilliseconds

            print("BENCH_EXAMPLE_GRAPH files=\(headerReport.items.count) groups=\(groups.count) totalRows=\(totalExampleRows) scanMs=\(String(format: "%.2f", scanMs)) seqParseMs=\(String(format: "%.2f", parseMs)) gridLoadMs=\(String(format: "%.2f", gridMs)) evals=\(counter.evaluationCount) invalidations=\(counter.invalidationCount) renderMs=\(String(format: "%.2f", renderMs))")
        }

        // 2. Synthetic Grid multi-card benchmark: 60 .dat files across 50 cards, 2000 rows x 14 columns
        let benchDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spec-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: benchDir) }

        let gridDir = benchDir.appendingPathComponent("grid50", isDirectory: true)
        try FileManager.default.createDirectory(at: gridDir, withIntermediateDirectories: true)

        let cardCount = 50
        let gridFileCount = 60
        let gridRows = 3_000
        let gridCols = 14
        var sxmFiles: [SXMMetadata] = []
        for idx in 0..<cardCount {
            sxmFiles.append(makeTestSXM(filename: String(format: "grid_%03d.sxm", idx), modifiedOffset: TimeInterval(idx * 10)))
        }
        for fileIdx in 0..<gridFileCount {
            let groupIdx = fileIdx < 20 ? (fileIdx / 2) : (10 + (fileIdx - 20))
            let datName = String(format: "grid_%03d_spec_%03d.dat", groupIdx, fileIdx)
            try writeSyntheticDATFile(
                to: gridDir.appendingPathComponent(datName),
                rows: gridRows,
                columns: gridCols,
                experiment: "Bias Spectroscopy",
                seed: fileIdx
            )
        }

        let tGridScan0 = clock.now
        let gridHeaders = try await parser.scanFolderHeaders(gridDir, maxConcurrency: 6)
        let gridScanMs = tGridScan0.duration(to: clock.now).asMilliseconds
        #expect(gridHeaders.items.count == gridFileCount)

        let tGridSeq0 = clock.now
        for file in gridHeaders.items {
            _ = try parser.loadCurveData(for: file)
        }
        let gridSeqMs = tGridSeq0.duration(to: clock.now).asMilliseconds

        let assoc = try SpectroscopyController.computeAssociations(
            spectra: gridHeaders.items,
            sxmFiles: sxmFiles,
            checkCancellation: false
        )
        let gridGroups = sxmFiles.compactMap { assoc.groupsByFileID[$0.id]?.first }
        #expect(gridGroups.count == cardCount)
        let gridPresentations = gridGroups.map { PresentedSpectroscopyGroup(group: $0, visibleSpectra: $0.spectra) }

        let gridModel = AppModel(persistsLastFolder: false)
        let gridCounter = ObservationTrackerCounter()
        for pres in gridPresentations {
            trackCard(presentation: pres, model: gridModel, counter: gridCounter, simulatePlotWork: true)
        }

        let tGridLoad0 = clock.now
        let gridTasks = gridGroups.map { group in
            Task { @MainActor in
                await gridModel.ensureCurvesLoaded(for: group)
            }
        }
        for task in gridTasks {
            await task.value
        }
        await Task.yield()
        await Task.yield()
        let gridLoadMs = tGridLoad0.duration(to: clock.now).asMilliseconds
        gridCounter.isActive = false

        let tResolve0 = clock.now
        for _ in 0..<20 {
            for pres in gridPresentations {
                _ = gridModel.resolvedPlotContext(for: pres)
            }
        }
        let resolve1000Ms = tResolve0.duration(to: clock.now).asMilliseconds

        print("BENCH_SYNTH_GRID files=\(gridFileCount) cards=\(cardCount) rows=\(gridRows) cols=\(gridCols) scanMs=\(String(format: "%.2f", gridScanMs)) seqParseMs=\(String(format: "%.2f", gridSeqMs)) gridLoadMs=\(String(format: "%.2f", gridLoadMs)) evals=\(gridCounter.evaluationCount) invalidations=\(gridCounter.invalidationCount) resolve1000Ms=\(String(format: "%.2f", resolve1000Ms))")

        // 3. Synthetic Single drawer benchmark: 1 group with 20 .dat files x 4000 rows x 14 columns
        let drawerDir = benchDir.appendingPathComponent("drawer20", isDirectory: true)
        try FileManager.default.createDirectory(at: drawerDir, withIntermediateDirectories: true)
        let drawerFiles = 20
        let drawerRows = 4_000
        let drawerCols = 14
        for idx in 0..<drawerFiles {
            let datName = String(format: "drawer_%03d.dat", idx)
            try writeSyntheticDATFile(
                to: drawerDir.appendingPathComponent(datName),
                rows: drawerRows,
                columns: drawerCols,
                experiment: "Bias Spectroscopy",
                seed: idx
            )
        }

        let drawerHeaders = try await parser.scanFolderHeaders(drawerDir, maxConcurrency: 6)
        #expect(drawerHeaders.items.count == drawerFiles)
        let drawerSXM = makeTestSXM(filename: "drawer.sxm")
        let drawerGroup = try #require(SpectroscopyGroup.compatibleGroups(sxm: drawerSXM, spectra: drawerHeaders.items).first)
        let drawerPres = PresentedSpectroscopyGroup(group: drawerGroup, visibleSpectra: drawerGroup.spectra)

        let drawerModel = AppModel(persistsLastFolder: false)
        let drawerCounter = ObservationTrackerCounter()
        trackCard(presentation: drawerPres, model: drawerModel, counter: drawerCounter, simulatePlotWork: true)

        let tDrawerLoad0 = clock.now
        await drawerModel.ensureCurvesLoaded(for: drawerGroup)
        await Task.yield()
        await Task.yield()
        let drawerLoadMs = tDrawerLoad0.duration(to: clock.now).asMilliseconds
        drawerCounter.isActive = false

        let resolvedDrawer = drawerModel.resolvedSpectroscopyGroup(drawerGroup)
        #expect(resolvedDrawer.spectra.allSatisfy { $0.curve.isDataLoaded })

        let plotRect = CGRect(x: 70, y: 20, width: 600, height: 180)
        let tSettled0 = clock.now
        let ranges = SpectroscopyPlotView.dataRanges(
            for: resolvedDrawer.spectra,
            in: resolvedDrawer,
            xColumn: resolvedDrawer.xLabel,
            yColumn: resolvedDrawer.yLabel
        )
        var totalPathVertices = 0
        for spec in resolvedDrawer.spectra {
            if let series = resolvedDrawer.columnSeries(for: spec, xColumn: resolvedDrawer.xLabel, yColumn: resolvedDrawer.yLabel) {
                let p = SpectroscopyPlotView.curvePath(
                    series: series,
                    plot: plotRect,
                    ranges: ranges,
                    liveResizing: false
                )
                p.forEach { _ in totalPathVertices += 1 }
            }
        }
        let settledRenderMs = tSettled0.duration(to: clock.now).asMilliseconds

        let tResizing0 = clock.now
        let rangesResize = SpectroscopyPlotView.dataRanges(
            for: resolvedDrawer.spectra,
            in: resolvedDrawer,
            xColumn: resolvedDrawer.xLabel,
            yColumn: resolvedDrawer.yLabel
        )
        for spec in resolvedDrawer.spectra {
            if let series = resolvedDrawer.columnSeries(for: spec, xColumn: resolvedDrawer.xLabel, yColumn: resolvedDrawer.yLabel) {
                _ = SpectroscopyPlotView.curvePath(
                    series: series,
                    plot: plotRect,
                    ranges: rangesResize,
                    liveResizing: true
                )
            }
        }
        let resizingRenderMs = tResizing0.duration(to: clock.now).asMilliseconds

        let tHover0 = clock.now
        for step in 0..<10 {
            _ = SpectroscopyPlotView.nearestSample(
                at: CGPoint(x: 100 + CGFloat(step * 40), y: 100),
                plot: plotRect,
                ranges: ranges,
                group: resolvedDrawer,
                spectra: resolvedDrawer.spectra,
                focusedSpectrumID: nil,
                xColumn: resolvedDrawer.xLabel,
                yColumn: resolvedDrawer.yLabel
            )
        }
        let hover10Ms = tHover0.duration(to: clock.now).asMilliseconds

        print("BENCH_SYNTH_DRAWER files=\(drawerFiles) rows=\(drawerRows) cols=\(drawerCols) loadMs=\(String(format: "%.2f", drawerLoadMs)) evals=\(drawerCounter.evaluationCount) invalidations=\(drawerCounter.invalidationCount) settledRenderMs=\(String(format: "%.2f", settledRenderMs)) resizingRenderMs=\(String(format: "%.2f", resizingRenderMs)) pathElements=\(totalPathVertices) hover10Ms=\(String(format: "%.2f", hover10Ms))")

        // Regression assertions: zero O(N^2) fan-out and single batch update per group.
        #expect(gridCounter.invalidationCount == cardCount)
        #expect(gridCounter.evaluationCount == cardCount * 2)
        #expect(drawerCounter.invalidationCount == 1)
        #expect(drawerCounter.evaluationCount == 2)
        #expect(totalPathVertices < drawerFiles * drawerRows)
    }

    @MainActor
    @Test
    func curvePipelineScopesObservationsPerCardBatchesGroupLoadsAndInvalidatesResolvedGroupCacheOnEviction() async throws {
        let count = 24
        var sxmFiles: [SXMMetadata] = []
        var spectra: [SpectroscopyFile] = []
        for index in 0..<count {
            let sxm = makeTestSXM(
                filename: String(format: "scope_%02d.sxm", index),
                modifiedOffset: TimeInterval(index * 10)
            )
            sxmFiles.append(sxm)

            let curveCount = index == 0 ? 6 : 1
            for c in 0..<curveCount {
                let filename = String(format: "scope_%02d_c%02d.dat", index, c)
                let curve = SpectroscopyCurve(
                    filename: filename,
                    modifiedTime: Date(timeIntervalSince1970: 1_700_000_000 + TimeInterval(index * 10 + c)),
                    columns: ["Bias (V)", "Current (A)"],
                    valuesByColumn: [:],
                    x: [],
                    y: [],
                    isDataLoaded: false
                )
                spectra.append(
                    SpectroscopyFile(
                        path: URL(fileURLWithPath: "/tmp/scope-test/\(filename)"),
                        filename: filename,
                        kind: .bias,
                        experiment: "Bias Spectroscopy",
                        modifiedTime: curve.modifiedTime,
                        savedTime: nil,
                        position: nil,
                        xLabel: "Bias (V)",
                        yLabel: "Current (A)",
                        colorIndex: c,
                        curve: curve
                    )
                )
            }
        }

        let pipeline = SpectroscopyCurvePipeline(
            concurrencyLimit: 4,
            countLimit: 24,
            totalCostLimit: 64 * 1024 * 1024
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
        let model = AppModel(curvePipeline: pipeline, persistsLastFolder: false)
        let assoc = try SpectroscopyController.computeAssociations(
            spectra: spectra,
            sxmFiles: sxmFiles,
            checkCancellation: false
        )
        model.dataset.files = sxmFiles
        model.dataset.spectra = spectra
        model.applySpectrumAssociations(assoc)

        let presentations = sxmFiles.compactMap { model.presentedSpectrumGroups(for: $0).first }
        #expect(presentations.count == count)

        let counters = (0..<count).map { _ in ObservationTrackerCounter() }
        for index in 0..<count {
            trackCard(presentation: presentations[index], model: model, counter: counters[index])
        }

        // Loading group 0 (6 curves) must fire ONLY card 0 once (batch insertion) and 0 times on cards 1..23.
        await model.ensureCurvesLoaded(for: presentations[0].group)
        await Task.yield()
        await Task.yield()

        #expect(counters[0].invalidationCount == 1)
        for index in 1..<count {
            #expect(counters[index].invalidationCount == 0)
        }

        // Invalidating one path in group 0 must NOT invalidate cards 1..23 or change their loadTaskID.
        let taskIDsBefore = (0..<count).map { model.resolvedPlotContext(for: presentations[$0]).loadTaskID }
        let targetPath = presentations[0].group.spectra[0].path.standardizedFileURL.path
        pipeline.invalidate(standardizedPath: targetPath)
        await Task.yield()

        #expect(counters[0].invalidationCount == 2)
        for index in 1..<count {
            #expect(counters[index].invalidationCount == 0)
            #expect(model.resolvedPlotContext(for: presentations[index]).loadTaskID == taskIDsBefore[index])
        }

        for counter in counters {
            counter.isActive = false
        }

        // Verify LRU eviction invalidates resolvedGroup cache cleanly so stale curves aren't stuck.
        let boundedPipeline = SpectroscopyCurvePipeline(
            concurrencyLimit: 2,
            countLimit: 1,
            totalCostLimit: 64 * 1024 * 1024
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
        let g0 = presentations[0].group
        let g1 = presentations[1].group
        await boundedPipeline.loadCurves(for: [g0.spectra[0]])
        #expect(boundedPipeline.resolveGroup(g0).spectra[0].curve.isDataLoaded)
        await boundedPipeline.loadCurves(for: [g1.spectra[0]])
        // g0.spectra[0] was evicted by countLimit == 1 -> resolveGroup(g0) must reflect unloaded state!
        #expect(!boundedPipeline.resolveGroup(g0).spectra[0].curve.isDataLoaded)
    }

    @MainActor
    @Test
    func settledDecimationPreservesNonMonotonicSweepOrderAndEquatableDetectsPlotUpdates() throws {
        let sampleCount = 4_000
        var xs: [Double] = []
        var ys: [Double] = []
        xs.reserveCapacity(sampleCount)
        ys.reserveCapacity(sampleCount)
        // Forward-backward sweep (0 -> 1 -> 0) with distinct branches + central NaN gap.
        for index in 0..<sampleCount {
            if (1_950..<2_050).contains(index) {
                xs.append(Double(index) / Double(sampleCount))
                ys.append(.nan)
                continue
            }
            if index < 2_000 {
                let t = Double(index) / 1_999.0
                xs.append(t)
                ys.append(t + (index == 500 ? 3.0 : 0.0))
            } else {
                let t = 1.0 - Double(index - 2_000) / 1_999.0
                xs.append(t)
                ys.append(-t - (index == 3_500 ? 3.0 : 0.0))
            }
        }

        let settledPath = SpectroscopyPlotView.curvePath(
            series: (x: xs, y: ys),
            plot: CGRect(x: 0, y: 0, width: 200, height: 100),
            ranges: (xMin: 0, xMax: 1, yMin: -4, yMax: 4),
            liveResizing: false
        )
        var moveCount = 0
        var vertexCount = 0
        var minY = Double.infinity
        var maxY = -Double.infinity
        settledPath.forEach { element in
            switch element {
            case .move(let pt):
                moveCount += 1
                vertexCount += 1
                minY = min(minY, Double(pt.y))
                maxY = max(maxY, Double(pt.y))
            case .line(let pt):
                vertexCount += 1
                minY = min(minY, Double(pt.y))
                maxY = max(maxY, Double(pt.y))
            default:
                break
            }
        }
        #expect(moveCount == 2)
        #expect(vertexCount < 1_000)
        // Peaks (+3 -> y near 12.5, -3 -> y near 87.5) are preserved by min/max decimation.
        #expect(minY < 15.0)
        #expect(maxY > 85.0)

        // Equatable checks on SpectroscopyPlotView and SpectroscopyPlotCard.
        let sxm = makeTestSXM(filename: "eq.sxm")
        let id = UUID()
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let unloadedCurve = SpectroscopyCurve(
            id: id,
            filename: "eq.dat",
            modifiedTime: baseDate,
            columns: ["Bias (V)", "Current (A)"],
            valuesByColumn: [:],
            x: [],
            y: [],
            isDataLoaded: false
        )
        let loadedCurve = SpectroscopyCurve(
            id: id,
            filename: "eq.dat",
            modifiedTime: baseDate,
            columns: ["Bias (V)", "Current (A)"],
            valuesByColumn: ["Bias (V)": [0, 1], "Current (A)": [1, 2]],
            x: [0, 1],
            y: [1, 2],
            isDataLoaded: true
        )
        let specUnloaded = SpectroscopyFile(
            id: id,
            path: URL(fileURLWithPath: "/tmp/eq.dat"),
            filename: "eq.dat",
            kind: .bias,
            experiment: "Bias",
            modifiedTime: baseDate,
            savedTime: nil,
            position: nil,
            xLabel: "Bias (V)",
            yLabel: "Current (A)",
            colorIndex: 0,
            curve: unloadedCurve
        )
        let specLoaded = specUnloaded.withCurve(loadedCurve)
        let groupUnloaded = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [specUnloaded]).first)
        let groupLoaded = groupUnloaded.replacingSpectraPreservingOrder([specLoaded])

        let viewUnloaded = SpectroscopyPlotView(
            group: groupUnloaded,
            spectra: groupUnloaded.spectra,
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        )
        let viewLoaded = SpectroscopyPlotView(
            group: groupLoaded,
            spectra: groupLoaded.spectra,
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        )
        let viewWithError = SpectroscopyPlotView(
            group: groupUnloaded,
            spectra: groupUnloaded.spectra,
            xColumn: "Bias (V)",
            yColumn: "Current (A)",
            curveErrors: [id: "Error"]
        )
        #expect(viewUnloaded == viewUnloaded)
        #expect(viewUnloaded != viewLoaded)
        #expect(viewUnloaded != viewWithError)

        let model = AppModel(persistsLastFolder: false)
        let cardA = SpectroscopyPlotCard(
            model: model,
            presentation: PresentedSpectroscopyGroup(group: groupUnloaded, visibleSpectra: [specUnloaded])
        )
        let cardB = SpectroscopyPlotCard(
            model: model,
            presentation: PresentedSpectroscopyGroup(group: groupLoaded, visibleSpectra: [specLoaded])
        )
        #expect(cardA == cardA)
        #expect(cardA != cardB)
    }

    @MainActor
    @Test
    func resolveGroupAndSignalsHandlePreservedIDModifiedTimeChangesAndLRUEviction() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("spec-cache-stale-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let targetURL = dir.appendingPathComponent("target.dat").standardizedFileURL
        let otherURL = dir.appendingPathComponent("other.dat").standardizedFileURL
        let stableSpectrumID = UUID()
        let stableCurveID = UUID()
        let t1 = Date(timeIntervalSince1970: 1_700_000_100)
        let t2 = Date(timeIntervalSince1970: 1_700_000_200)

        let makeSpectrum: (UUID, UUID, URL, Date) -> SpectroscopyFile = { specID, curveID, url, modified in
            let curve = SpectroscopyCurve(
                id: curveID,
                filename: url.lastPathComponent,
                modifiedTime: modified,
                columns: ["Bias (V)", "Current (A)"],
                valuesByColumn: [:],
                x: [],
                y: [],
                isDataLoaded: false
            )
            return SpectroscopyFile(
                id: specID,
                path: url,
                filename: url.lastPathComponent,
                kind: .bias,
                experiment: "Bias Spectroscopy",
                modifiedTime: modified,
                savedTime: nil,
                position: nil,
                xLabel: "Bias (V)",
                yLabel: "Current (A)",
                colorIndex: 0,
                curve: curve
            )
        }

        let pipeline = SpectroscopyCurvePipeline(
            concurrencyLimit: 2,
            countLimit: 1,
            totalCostLimit: 64 * 1024 * 1024
        ) { file in
            let marker = file.modifiedTime == t2 ? 2.0 : 1.0
            return SpectroscopyCurve(
                id: file.curve.id,
                filename: file.filename,
                modifiedTime: file.modifiedTime,
                columns: file.curve.columns,
                valuesByColumn: [
                    "Bias (V)": [0.0, marker],
                    "Current (A)": [marker, marker * 2.0],
                ],
                x: [0.0, marker],
                y: [marker, marker * 2.0],
                isDataLoaded: true
            )
        }

        let sxmTarget = makeTestSXM(filename: "target.sxm")
        let sxmOther = makeTestSXM(filename: "other.sxm", modifiedOffset: 50)
        let specT1 = makeSpectrum(stableSpectrumID, stableCurveID, targetURL, t1)
        let specT2 = makeSpectrum(stableSpectrumID, stableCurveID, targetURL, t2)
        let specOther = makeSpectrum(UUID(), UUID(), otherURL, t1)

        let groupT1 = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxmTarget, spectra: [specT1]).first)
        let groupT2 = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxmTarget, spectra: [specT2]).first)
        let groupOther = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxmOther, spectra: [specOther]).first)
        #expect(groupT1.renderID == groupT2.renderID)

        // Case A: Unloaded resolveGroup -> invalidate(standardizedPath:) -> preserved-ID modifiedTime t2 -> load.
        let model = AppModel(curvePipeline: pipeline, persistsLastFolder: false)
        let presentationT1 = PresentedSpectroscopyGroup(group: groupT1, visibleSpectra: groupT1.spectra)
        let unloadedObsCounter = ObservationTrackerCounter()
        withObservationTracking {
            _ = pipeline.resolvedPlotState(for: presentationT1.group, visibleSpectra: presentationT1.visibleSpectra)
        } onChange: {
            Task { @MainActor in
                unloadedObsCounter.invalidationCount += 1
            }
        }

        let initialResolved = pipeline.resolveGroup(groupT1)
        #expect(!initialResolved.spectra[0].curve.isDataLoaded)

        pipeline.invalidate(standardizedPath: targetURL.path)
        await Task.yield()
        #expect(unloadedObsCounter.invalidationCount == 1)

        let afterInvalidateT2 = pipeline.resolveGroup(groupT2)
        #expect(afterInvalidateT2.spectra[0].modifiedTime == t2)
        #expect(!afterInvalidateT2.spectra[0].curve.isDataLoaded)

        await pipeline.loadCurves(for: groupT2.spectra)
        let loadedT2 = pipeline.resolveGroup(groupT2)
        #expect(loadedT2.spectra[0].curve.isDataLoaded)
        #expect(loadedT2.spectra[0].curve.modifiedTime == t2)
        #expect(loadedT2.spectra[0].curve.y == [2.0, 4.0])

        // Case B: Load groupT1 (after resetting t1) -> LRU evict via otherGroup -> unloaded resolveGroup(t1)
        // -> invalidate(standardizedPath:) -> resolveGroup(t2) & load(t2) must not stick on t1.
        pipeline.invalidateAll()
        await pipeline.loadCurves(for: groupT1.spectra)
        #expect(pipeline.resolveGroup(groupT1).spectra[0].curve.y == [1.0, 2.0])

        // countLimit == 1 evicts target_t1 and prunes key_t1 from keysByStandardizedPath.
        await pipeline.loadCurves(for: groupOther.spectra)
        let postEvictT1 = pipeline.resolveGroup(groupT1)
        #expect(!postEvictT1.spectra[0].curve.isDataLoaded)
        #expect(postEvictT1.spectra[0].modifiedTime == t1)

        pipeline.invalidate(standardizedPath: targetURL.path)
        let postInvalidateT2 = pipeline.resolveGroup(groupT2)
        #expect(!postInvalidateT2.spectra[0].curve.isDataLoaded)
        #expect(postInvalidateT2.spectra[0].modifiedTime == t2)

        await pipeline.loadCurves(for: groupT2.spectra)
        let postEvictLoadedT2 = pipeline.resolveGroup(groupT2)
        #expect(postEvictLoadedT2.spectra[0].curve.isDataLoaded)
        #expect(postEvictLoadedT2.spectra[0].curve.modifiedTime == t2)
        #expect(postEvictLoadedT2.spectra[0].curve.y == [2.0, 4.0])

        // Silence unused model warning while exercising AppModel pipeline wiring.
        #expect(model.curvePipeline === pipeline)
    }

    @MainActor
    @Test
    func scopedInvalidationTokenStaysConstantAcrossMultiBatchPartialLoadsOver64Curves() async throws {
        let curveCount = 80
        let sxm = makeTestSXM(filename: "multibatch.sxm")
        var spectra: [SpectroscopyFile] = []
        spectra.reserveCapacity(curveCount)
        for index in 0..<curveCount {
            let filename = String(format: "mb_%03d.dat", index)
            let modified = Date(timeIntervalSince1970: 1_700_001_000 + TimeInterval(index))
            let curve = SpectroscopyCurve(
                filename: filename,
                modifiedTime: modified,
                columns: ["Bias (V)", "Current (A)"],
                valuesByColumn: [:],
                x: [],
                y: [],
                isDataLoaded: false
            )
            spectra.append(
                SpectroscopyFile(
                    path: URL(fileURLWithPath: "/tmp/multibatch-test/\(filename)"),
                    filename: filename,
                    kind: .bias,
                    experiment: "Bias Spectroscopy",
                    modifiedTime: modified,
                    savedTime: nil,
                    position: nil,
                    xLabel: "Bias (V)",
                    yLabel: "Current (A)",
                    colorIndex: index,
                    curve: curve
                )
            )
        }
        let group = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: spectra).first)
        #expect(group.spectra.count == curveCount)

        final class LoadCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]

            func record(_ filename: String) {
                lock.lock()
                counts[filename, default: 0] += 1
                lock.unlock()
            }

            var totalCalls: Int {
                lock.lock()
                defer { lock.unlock() }
                return counts.values.reduce(0, +)
            }
        }

        let loadCounter = LoadCounter()
        let pipeline = SpectroscopyCurvePipeline(
            concurrencyLimit: 4,
            countLimit: 128,
            totalCostLimit: 64 * 1024 * 1024
        ) { file in
            loadCounter.record(file.filename)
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

        let model = AppModel(curvePipeline: pipeline, persistsLastFolder: false)
        let assoc = try SpectroscopyController.computeAssociations(
            spectra: spectra,
            sxmFiles: [sxm],
            checkCancellation: false
        )
        model.dataset.files = [sxm]
        model.dataset.spectra = spectra
        model.applySpectrumAssociations(assoc)

        let presentation = try #require(model.presentedSpectrumGroups(for: sxm).first)
        let initialContext = model.resolvedPlotContext(for: presentation)
        let initialTaskID = try #require(initialContext.loadTaskID)

        // Load only batch 1 (64 curves); loadTaskID must stay identical so .task(id:) does not restart batch 2.
        await pipeline.loadCurves(for: Array(group.spectra.prefix(64)))
        let midBatchContext = model.resolvedPlotContext(for: presentation)
        #expect(midBatchContext.visibleSpectra.filter(\.curve.isDataLoaded).count == 64)
        #expect(midBatchContext.loadTaskID == initialTaskID)

        // Loading the remaining 16 curves via ensureCurvesLoaded completes cleanly without duplicating batch 1.
        await model.ensureCurvesLoaded(for: group)
        #expect(loadCounter.totalCalls == curveCount)
        let completedContext = model.resolvedPlotContext(for: presentation)
        #expect(completedContext.visibleSpectra.filter(\.curve.isDataLoaded).count == curveCount)
        #expect(completedContext.loadTaskID == nil)

        // Invalidating any spectrum path (even one beyond batch 1) updates loadTaskID cleanly.
        pipeline.invalidate(standardizedPath: group.spectra[70].path.standardizedFileURL.path)
        let invalidatedContext = model.resolvedPlotContext(for: presentation)
        let restartedTaskID = try #require(invalidatedContext.loadTaskID)
        #expect(restartedTaskID != initialTaskID)
    }
}

private extension Duration {
    var asMilliseconds: Double {
        let (s, a) = components
        return Double(s) * 1_000.0 + Double(a) / 1_000_000_000_000_000.0
    }
}
