import Foundation
import Testing
@testable import SXMBrowserCore

private func makeDATFixture(
    columns: [String] = ["Bias (V)", "Current (A)"],
    rows: [String]
) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("spectroscopy-parser-\(UUID().uuidString).dat")
    let text = """
    Experiment\tBias Spectroscopy
    [DATA]
    \(columns.joined(separator: "\t"))
    \(rows.joined(separator: "\n"))
    """
    try Data(text.utf8).write(to: url)
    return url
}

@Test
func datLoadsWithExactlyTwoCompleteFiniteRows() throws {
    let url = try makeDATFixture(rows: ["0\t1", "1\t2"])
    defer { try? FileManager.default.removeItem(at: url) }

    let file = try SpectroscopyParser().loadFile(url)

    #expect(file.curve.x == [0, 1])
    #expect(file.curve.y == [1, 2])
}

@Test
func datRejectsTooFewValidRowsAndReportsEveryBadLine() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("spectroscopy-scan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try makeDATFixture(
        rows: [
            "0\t1",
            "1",
            "2\tnot-a-number",
            "3\tNaN",
            "4\tInfinity",
            "5\t6\textra",
        ]
    )
    let url = directory.appendingPathComponent("invalid.dat")
    try FileManager.default.moveItem(at: source, to: url)

    let report = try SpectroscopyParser().scanFolder(directory)

    #expect(report.items.isEmpty)
    #expect(report.issues.count == 1)
    #expect(report.issues[0].file.lastPathComponent == url.lastPathComponent)
    #expect(report.issues[0].badLineCount == 3)
    #expect(report.issues[0].reason.contains("at least 2"))
}

@Test
func datPreservesExplicitNonFiniteCellsAndCountsOnlyMalformedRows() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("spectroscopy-partial-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = try makeDATFixture(
        rows: [
            "0\t1",
            "1\t2",
            "2\tNaN",
            "3\t4\textra",
        ]
    )
    let url = directory.appendingPathComponent("partial.dat")
    try FileManager.default.moveItem(at: source, to: url)

    let report = try SpectroscopyParser().scanFolder(directory)

    #expect(report.items.count == 1)
    let curve = report.items[0].curve
    #expect(curve.x == [0, 1])
    #expect(curve.y == [1, 2])
    #expect(curve.valuesByColumn["Bias (V)"] == [0, 1, 2])
    let currentValues = try #require(curve.valuesByColumn["Current (A)"])
    #expect(currentValues.count == 3)
    #expect(currentValues[0] == 1)
    #expect(currentValues[1] == 2)
    #expect(currentValues[2].isNaN)

    let filtered = try #require(curve.points(xColumn: "Bias (V)", yColumn: "Current (A)"))
    #expect(filtered.map(\.x) == [0, 1])
    #expect(filtered.map(\.y) == [1, 2])

    #expect(report.issues.count == 1)
    #expect(report.issues[0].badLineCount == 1)
}

@Test
func datDoesNotDropRowsWhenAuxiliaryColumnsContainNaNOrInfOrNA() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("spectroscopy-aux-nan-\(UUID().uuidString)")
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    defer { try? FileManager.default.removeItem(at: directory) }

    let source = try makeDATFixture(
        columns: ["Bias (V)", "Current (A)", "Aux (V)"],
        rows: [
            "0\t10\tNaN",
            "1\t20\t100",
            "2\t30\tN/A",
            "3\t40\t-Inf",
            "4\t50\t200",
            "5\t60\t+Infinity",
        ]
    )
    let url = directory.appendingPathComponent("aux-nan.dat")
    try FileManager.default.moveItem(at: source, to: url)

    let report = try SpectroscopyParser().scanFolder(directory)
    #expect(report.issues.isEmpty)
    #expect(report.items.count == 1)

    let file = report.items[0]
    #expect(file.xLabel == "Bias (V)")
    #expect(file.yLabel == "Current (A)")
    #expect(file.curve.x == [0, 1, 2, 3, 4, 5])
    #expect(file.curve.y == [10, 20, 30, 40, 50, 60])

    let auxValues = try #require(file.curve.valuesByColumn["Aux (V)"])
    #expect(auxValues.count == 6)
    #expect(auxValues[0].isNaN)
    #expect(auxValues[1] == 100)
    #expect(auxValues[2].isNaN)
    #expect(auxValues[3].isNaN)
    #expect(auxValues[4] == 200)
    #expect(auxValues[5].isNaN)

    let auxPoints = try #require(file.curve.points(xColumn: "Bias (V)", yColumn: "Aux (V)"))
    #expect(auxPoints.map(\.x) == [1, 4])
    #expect(auxPoints.map(\.y) == [100, 200])

    // Confirm parseEngineeringDouble keeps rejecting non-finite tokens while
    // parseSpectroscopyCell preserves them as Double.nan.
    #expect(parseEngineeringDouble("NaN") == nil)
    #expect(parseSpectroscopyCell("NaN")?.isNaN == true)
    #expect(parseSpectroscopyCell("-Inf")?.isNaN == true)
    #expect(parseSpectroscopyCell("N/A")?.isNaN == true)
    #expect(parseSpectroscopyCell("not-a-number") == nil)
}

@Test
func datFallsBackToPlottableAuxPairWhenPreferredYHasTooFewFinitePoints() throws {
    let url = try makeDATFixture(
        columns: ["Bias (V)", "Current (A)", "Aux (V)"],
        rows: [
            "0\tNaN\t10",
            "1\t2\t20",
            "2\tNaN\t30",
        ]
    )
    defer { try? FileManager.default.removeItem(at: url) }

    let file = try SpectroscopyParser().loadFile(url)
    #expect(file.xLabel == "Bias (V)")
    #expect(file.yLabel == "Aux (V)")
    #expect(file.curve.x == [0, 1, 2])
    #expect(file.curve.y == [10, 20, 30])
}

@Test
func duplicateDatColumnNamesAreMadeUnambiguous() throws {
    let url = try makeDATFixture(
        columns: ["Bias", "Current", "Current"],
        rows: ["0\t1\t2", "1\t3\t4"]
    )
    defer { try? FileManager.default.removeItem(at: url) }

    let file = try SpectroscopyParser().loadFile(url)

    #expect(file.curve.columns == ["Bias", "Current", "Current (2)"])
    #expect(file.curve.valuesByColumn["Current"] == [1, 3])
    #expect(file.curve.valuesByColumn["Current (2)"] == [2, 4])
}

@Test
func duplicateDatColumnsPreserveNumberedChannelValues() throws {
    let url = try makeDATFixture(
        columns: ["Bias", "Current", "Current", "Current (2)", "Current"],
        rows: ["0\t1\t2\t3\t4", "1\t5\t6\t7\t8"]
    )
    defer { try? FileManager.default.removeItem(at: url) }

    let curve = try SpectroscopyParser().loadFile(url).curve

    #expect(curve.columns == ["Bias", "Current", "Current (3)", "Current (2)", "Current (4)"])
    #expect(curve.valuesByColumn["Current"] == [1, 5])
    #expect(curve.valuesByColumn["Current (3)"] == [2, 6])
    #expect(curve.valuesByColumn["Current (2)"] == [3, 7])
    #expect(curve.valuesByColumn["Current (4)"] == [4, 8])
}

@Test
func datRejectsOversizedAndBinaryFilesWithoutFullRead() throws {
    let oversizedURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("spectroscopy-oversized-\(UUID().uuidString).dat")
    FileManager.default.createFile(atPath: oversizedURL.path, contents: nil)
    defer { try? FileManager.default.removeItem(at: oversizedURL) }

    let oversizedHandle = try FileHandle(forWritingTo: oversizedURL)
    try oversizedHandle.truncate(atOffset: SpectroscopyParser.maximumFileByteCount + 1)
    try oversizedHandle.close()

    var caughtOversized = false
    do {
        _ = try SpectroscopyParser().loadFile(oversizedURL)
    } catch SpectroscopyParserError.fileTooLarge(_, let byteCount, let maximumByteCount) {
        caughtOversized = byteCount == SpectroscopyParser.maximumFileByteCount + 1
            && maximumByteCount == SpectroscopyParser.maximumFileByteCount
    }
    #expect(caughtOversized)

    let binaryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("spectroscopy-binary-\(UUID().uuidString).dat")
    try Data([0x01, 0x00, 0x02, 0x03]).write(to: binaryURL)
    defer { try? FileManager.default.removeItem(at: binaryURL) }

    var caughtBinary = false
    do {
        _ = try SpectroscopyParser().loadFile(binaryURL)
    } catch SpectroscopyParserError.missingData {
        caughtBinary = true
    }
    #expect(caughtBinary)
}
