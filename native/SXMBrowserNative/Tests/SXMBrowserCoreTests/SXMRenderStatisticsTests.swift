import Foundation
import Testing
@testable import SXMBrowserCore

@Test
func matrixStatisticsAreIndependentOfHistogramBins() throws {
    let matrix = Matrix(
        width: 4,
        height: 2,
        values: [-4, -1, 0, 2, 8, .nan, .infinity, 16]
    )
    let statistics = try #require(SXMRenderer.statistics(matrix))
    let histogram64 = try #require(SXMRenderer.histogram(matrix, bins: 64))
    let histogram512 = try #require(SXMRenderer.histogram(matrix, bins: 512))

    #expect(histogram64.statistics == statistics)
    #expect(histogram512.statistics == statistics)
    #expect(histogram64.statistics == histogram512.statistics)
    #expect(histogram64.bins == 64)
    #expect(histogram512.bins == 512)
}

@Test
func cachedStatisticsCanRebinWithoutChangingTotals() throws {
    let matrix = Matrix(
        width: 5,
        height: 2,
        values: [-10, -5, -1, 0, 1, 5, 10, .nan, .infinity, -.infinity]
    )
    let statistics = try #require(SXMRenderer.statistics(matrix))
    let histogram16 = SXMRenderer.histogram(
        matrix,
        statistics: statistics,
        bins: 16
    )
    let histogram1024 = SXMRenderer.histogram(
        matrix,
        statistics: statistics,
        bins: 1024
    )

    #expect(histogram16.counts.reduce(0, +) == statistics.count)
    #expect(histogram1024.counts.reduce(0, +) == statistics.count)
    #expect(histogram16.edges.count == histogram16.bins + 1)
    #expect(histogram1024.edges.count == histogram1024.bins + 1)
    #expect(histogram16.edges.first == statistics.min)
    #expect(histogram16.edges.last == statistics.max)
    #expect(histogram1024.edges.first == statistics.min)
    #expect(histogram1024.edges.last == statistics.max)
}

@Test
func reusableStatisticsPreserveConstantAndAllNaNBehavior() throws {
    let constant = Matrix(
        width: 3,
        height: 1,
        values: [7.25, 7.25, 7.25]
    )
    let statistics = try #require(SXMRenderer.statistics(constant))
    let histogram = SXMRenderer.histogram(
        constant,
        statistics: statistics,
        bins: 64
    )

    #expect(statistics.min == 7.25)
    #expect(statistics.max == 7.25)
    #expect(statistics.mean == 7.25)
    #expect(statistics.std == 0)
    #expect(histogram.counts[32] == 3)
    #expect(histogram.edges.allSatisfy { $0 == 7.25 })

    let allNaN = Matrix(width: 2, height: 1, values: [.nan, .nan])
    #expect(SXMRenderer.statistics(allNaN) == nil)
    #expect(SXMRenderer.histogram(allNaN, bins: 64) == nil)
    #expect(SXMRenderer.automaticScale(allNaN) == nil)
}

@Test
func automaticScaleFromStatisticsMatchesMatrixConvenience() throws {
    let matrix = Matrix(
        width: 5,
        height: 2,
        values: [-100, -4, -2, -1, 0, 1, 2, 4, 100, .nan]
    )
    let statistics = try #require(SXMRenderer.statistics(matrix))
    let direct = try #require(SXMRenderer.automaticScale(matrix))
    let reused = SXMRenderer.automaticScale(statistics)

    #expect(direct.vmin == reused.vmin)
    #expect(direct.vmax == reused.vmax)
    #expect(direct.vmin == statistics.min)
    #expect(direct.vmax == statistics.max)
}

@Test
func matrixStatisticsUseNumericallyStableVariance() throws {
    let values = (0..<10_000).map { index -> Float in
        let offset = (index * 37) % 2_001 - 1_000
        return Float(1_000_000_000 + offset)
    }
    let matrix = Matrix(width: values.count, height: 1, values: values)
    let statistics = try #require(SXMRenderer.statistics(matrix))

    let doubles = values.map(Double.init)
    let expectedMean = doubles.reduce(0, +) / Double(doubles.count)
    let expectedVariance = doubles.reduce(0) { partial, value in
        let deviation = value - expectedMean
        return partial + deviation * deviation
    } / Double(doubles.count)
    let expectedStandardDeviation = sqrt(expectedVariance)

    #expect(abs(statistics.mean - expectedMean) < 0.000_01)
    #expect(abs(statistics.std - expectedStandardDeviation) < 0.000_001)
}

private func referencePercentile(_ sorted: [Float], _ p: Double) -> Double {
    if sorted.count == 1 { return Double(sorted[0]) }
    let pos = (p / 100) * Double(sorted.count - 1)
    let lo = Int(floor(pos))
    let hi = Int(ceil(pos))
    if lo == hi { return Double(sorted[lo]) }
    let t = pos - Double(lo)
    return Double(sorted[lo]) * (1 - t) + Double(sorted[hi]) * t
}

@Test
func fastMinMaxMatchesStatisticsMinMaxAndRespectsCancellation() throws {
    let mixed = Matrix(
        width: 4,
        height: 2,
        values: [-42.5, .nan, 0, .infinity, 19.25, -.infinity, -42.5, 3]
    )
    let minMax = try #require(SXMRenderer.fastMinMax(mixed))
    let stats = try #require(SXMRenderer.statistics(mixed))
    #expect(minMax.vmin == stats.min)
    #expect(minMax.vmax == stats.max)
    #expect(minMax.vmin == -42.5)
    #expect(minMax.vmax == 19.25)

    let empty = Matrix(width: 0, height: 0, values: [])
    #expect(SXMRenderer.fastMinMax(empty) == nil)

    let allNonFinite = Matrix(width: 2, height: 1, values: [.nan, .infinity])
    #expect(SXMRenderer.fastMinMax(allNonFinite) == nil)

    var threwCancel = false
    do {
        _ = try SXMRenderer.fastMinMax(mixed, cancellation: CancellationCheckpoint {
            throw CancellationError()
        })
    } catch is CancellationError {
        threwCancel = true
    }
    #expect(threwCancel)
}

@Test
func quickSelectPercentilesMatchSortedLinearInterpolationAcrossEdgeCases() throws {
    let cases: [[Float]] = [
        [7.5],
        [10, 20],
        [30, 10, 20],
        [40, 10, 30, 20],
        Array(repeating: 5.25, count: 100),
        (0..<101).map(Float.init),
        (0..<257).reversed().map(Float.init),
        (0..<10_000).map { Float((($0 * 73) % 97) - 48) },
        [10, .nan, -5, .infinity, 2, 100, -.infinity, 15, 7, 3],
    ]

    for values in cases {
        let matrix = Matrix(width: values.count, height: 1, values: values)
        let stats = try #require(SXMRenderer.statistics(matrix))
        let sorted = values.filter(\.isFinite).sorted()
        #expect(stats.count == sorted.count)
        #expect(stats.min == Double(sorted[0]))
        #expect(stats.max == Double(sorted[sorted.count - 1]))
        #expect(stats.p1 == referencePercentile(sorted, 1))
        #expect(stats.p99 == referencePercentile(sorted, 99))
    }
}

@Test
func allProcessingModesRespectPreCancellation() {
    let matrix = Matrix(
        width: 4,
        height: 4,
        values: (0..<16).map { Float($0) * 0.5 }
    )
    let cancelled = CancellationCheckpoint {
        throw CancellationError()
    }

    for mode in ProcessingMode.allCases where mode != .raw {
        var didCancel = false
        do {
            _ = try SXMRenderer.processedMatrix(matrix, processing: mode, cancellation: cancelled)
        } catch is CancellationError {
            didCancel = true
        } catch {}
        #expect(didCancel, "Expected pre-cancellation for \(mode.rawValue)")
    }
}

@Test
func realExamplesNumericalComparisonAcrossFlatteningModes() throws {
    let fm = FileManager.default
    var cursor = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    var examplesDir: URL?
    while cursor.path != "/" {
        let candidate = cursor.appendingPathComponent("examples", isDirectory: true)
        if fm.fileExists(atPath: candidate.appendingPathComponent("Au1110164.sxm").path) {
            examplesDir = candidate
            break
        }
        let dotGit = cursor.appendingPathComponent(".git", isDirectory: false)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir),
           !isDir.boolValue,
           let text = try? String(contentsOf: dotGit, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("gitdir:") else { continue }
                let rawTarget = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                let resolved = rawTarget.hasPrefix("/")
                    ? URL(fileURLWithPath: rawTarget, isDirectory: true).standardizedFileURL
                    : cursor.appendingPathComponent(rawTarget, isDirectory: true).standardizedFileURL
                if let range = resolved.path.range(of: "/.git/worktrees/") {
                    let mainRoot = URL(fileURLWithPath: String(resolved.path[..<range.lowerBound]), isDirectory: true)
                    let mainEx = mainRoot.appendingPathComponent("examples", isDirectory: true)
                    if fm.fileExists(atPath: mainEx.appendingPathComponent("Au1110164.sxm").path) {
                        examplesDir = mainEx
                        break
                    }
                }
            }
        }
        if examplesDir != nil { break }
        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path { break }
        cursor = parent
    }

    guard let examplesDir else {
        print("Skipping realExamplesNumericalComparisonAcrossFlatteningModes: examples/ not present")
        return
    }

    let parser = SXMParser()
    let targets: [(relPath: String, channel: String, expectPartial: Bool)] = [
        ("Au1110164.sxm", "Z", false),
        ("Au1110185.sxm", "OC_M1_Freq._Shift", true),
        ("Au1110185.sxm", "Z", true),
        ("example-graph/Au1110365.sxm", "Z", true),
        ("example-graph/Au1110365.sxm", "OC_M1_Freq._Shift", true),
    ]

    for target in targets {
        let url = examplesDir.appendingPathComponent(target.relPath)
        let meta = try parser.loadMetadata(url)
        let raw = try parser.loadMatrix(meta, key: MatrixKey(channel: target.channel, direction: .fwd))
        let rawStats = try #require(SXMRenderer.statistics(raw))
        if target.expectPartial {
            #expect(rawStats.count < raw.width * raw.height)
        } else {
            #expect(rawStats.count == raw.width * raw.height)
        }

        let gw = SXMRenderer.processedMatrix(raw, processing: .gwyddionMeanPlane)
        let pl = SXMRenderer.processedMatrix(raw, processing: .planeLinear)
        let ll = SXMRenderer.processedMatrix(raw, processing: .lineLinear)
        let lm = SXMRenderer.processedMatrix(raw, processing: .lineMean)
        let ls = SXMRenderer.processedMatrix(raw, processing: .lineSlope)
        let ld = SXMRenderer.processedMatrix(raw, processing: .lineDerivative)

        let gwStats = try #require(SXMRenderer.statistics(gw))
        let plStats = try #require(SXMRenderer.statistics(pl))
        let llStats = try #require(SXMRenderer.statistics(ll))
        let lmStats = try #require(SXMRenderer.statistics(lm))
        let lsStats = try #require(SXMRenderer.statistics(ls))
        let ldStats = try #require(SXMRenderer.statistics(ld))

        // Preserve finite sample count across every processing mode.
        for stats in [gwStats, plStats, llStats, lmStats, lsStats, ldStats] {
            #expect(stats.count == rawStats.count)
        }

        // Gwyddion mean plane preserves original mean and matches planeLinear's std/range.
        #expect(abs(gwStats.mean - rawStats.mean) <= max(1e-6, abs(rawStats.mean) * 1e-6))
        #expect(abs(plStats.mean) <= max(1e-6, rawStats.std * 1e-6))
        #expect(abs(gwStats.std - plStats.std) <= max(1e-6, plStats.std * 1e-5))
        #expect(abs((gwStats.max - gwStats.min) - (plStats.max - plStats.min)) <= max(1e-6, plStats.std * 1e-5))

        // Line slope preserves finite mean; line mean & line linear zero finite mean.
        #expect(abs(lsStats.mean - rawStats.mean) <= max(1e-6, abs(rawStats.mean) * 1e-6))
        #expect(abs(lmStats.mean) <= max(1e-6, rawStats.std * 1e-6))
        #expect(abs(llStats.mean) <= max(1e-6, rawStats.std * 1e-6))

        print(
            "Compare \(target.relPath)[\(target.channel)] n=\(rawStats.count) " +
            "raw=(mean:\(rawStats.mean), std:\(rawStats.std), span:\(rawStats.max - rawStats.min)) " +
            "gw=(mean:\(gwStats.mean), std:\(gwStats.std), span:\(gwStats.max - gwStats.min)) " +
            "pl=(mean:\(plStats.mean), std:\(plStats.std), span:\(plStats.max - plStats.min)) " +
            "ll=(mean:\(llStats.mean), std:\(llStats.std), span:\(llStats.max - llStats.min))"
        )
    }
}
