import Foundation

public enum SpectroscopyParserError: LocalizedError, Sendable {
    case cannotRead(URL)
    case fileTooLarge(URL, byteCount: UInt64, maximumByteCount: UInt64)
    case missingData(URL)
    case missingColumns(URL)
    case insufficientValidRows(URL, validRowCount: Int, badLineCount: Int)

    public var errorDescription: String? {
        switch self {
        case .cannotRead(let url): "Cannot read spectroscopy file: \(url.lastPathComponent)"
        case .fileTooLarge(let url, let byteCount, let maximumByteCount):
            "Spectroscopy file is too large (\(byteCount) bytes; maximum \(maximumByteCount) bytes): \(url.lastPathComponent)"
        case .missingData(let url): "No [DATA] section found: \(url.lastPathComponent)"
        case .missingColumns(let url): "No plottable columns found: \(url.lastPathComponent)"
        case .insufficientValidRows(let url, let validRowCount, let badLineCount):
            "Only \(validRowCount) complete data row\(validRowCount == 1 ? "" : "s") found; at least 2 are required and \(badLineCount) malformed row\(badLineCount == 1 ? "" : "s") were ignored: \(url.lastPathComponent)"
        }
    }

    var badLineCount: Int? {
        switch self {
        case .insufficientValidRows(_, _, let badLineCount):
            badLineCount
        default:
            nil
        }
    }
}

public final class SpectroscopyParser: Sendable {
    public static let maximumFileByteCount: UInt64 = 64 * 1_024 * 1_024
    private static let headerSniffByteCount = 262_144
    private static let dataMarkerBytes = Data("[DATA]".utf8)

    public init() {}

    public func scanFolder(_ folder: URL) throws -> ScanReport<SpectroscopyFile> {
        try Task.checkCancellation()
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let spectroscopyURLs = urls
            .filter { $0.pathExtension.lowercased() == "dat" }
            .sorted(by: SXMScanPathOrdering.orderedBefore)

        var output: [SpectroscopyFile] = []
        var issues: [ScanIssue] = []
        for url in spectroscopyURLs {
            try Task.checkCancellation()
            do {
                let parsed = try loadFileWithDiagnostics(url)
                output.append(parsed.file)
                if parsed.badLineCount > 0 {
                    issues.append(
                        ScanIssue(
                            file: url,
                            stage: .spectroscopyRows,
                            reason: "Ignored \(parsed.badLineCount) malformed data row\(parsed.badLineCount == 1 ? "" : "s").",
                            badLineCount: parsed.badLineCount
                        )
                    )
                }
            } catch let error as CancellationError {
                throw error
            } catch {
                let badLineCount = (error as? SpectroscopyParserError)?.badLineCount
                issues.append(
                    ScanIssue(
                        file: url,
                        stage: .spectroscopyFile,
                        reason: error.localizedDescription,
                        badLineCount: badLineCount
                    )
                )
            }
        }
        return ScanReport(items: output, issues: issues)
    }

    public func scanFolderHeaders(
        _ folder: URL,
        maxConcurrency: Int = 6
    ) async throws -> ScanReport<SpectroscopyFile> {
        try Task.checkCancellation()
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let spectroscopyURLs = urls
            .filter { $0.pathExtension.lowercased() == "dat" }
            .sorted(by: SXMScanPathOrdering.orderedBefore)
        guard !spectroscopyURLs.isEmpty else {
            return ScanReport(items: [], issues: [])
        }

        let concurrencyLimit = max(1, maxConcurrency)
        var results = [Result<SpectroscopyFile, Error>?](
            repeating: nil,
            count: spectroscopyURLs.count
        )

        try await withThrowingTaskGroup(of: (Int, Result<SpectroscopyFile, Error>).self) { group in
            var nextIndex = 0
            let initialCount = min(concurrencyLimit, spectroscopyURLs.count)
            for _ in 0..<initialCount {
                let index = nextIndex
                let url = spectroscopyURLs[index]
                nextIndex += 1
                group.addTask {
                    try Task.checkCancellation()
                    do {
                        return (index, .success(try self.loadHeader(url)))
                    } catch let error as CancellationError {
                        throw error
                    } catch {
                        return (index, .failure(error))
                    }
                }
            }

            while let (completedIndex, result) = try await group.next() {
                results[completedIndex] = result
                if nextIndex < spectroscopyURLs.count {
                    try Task.checkCancellation()
                    let index = nextIndex
                    let url = spectroscopyURLs[index]
                    nextIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            return (index, .success(try self.loadHeader(url)))
                        } catch let error as CancellationError {
                            throw error
                        } catch {
                            return (index, .failure(error))
                        }
                    }
                }
            }
        }

        var output: [SpectroscopyFile] = []
        var issues: [ScanIssue] = []
        output.reserveCapacity(spectroscopyURLs.count)
        for index in spectroscopyURLs.indices {
            let url = spectroscopyURLs[index]
            guard let result = results[index] else { continue }
            switch result {
            case .success(let file):
                output.append(file)
            case .failure(let error):
                let badLineCount = (error as? SpectroscopyParserError)?.badLineCount
                issues.append(
                    ScanIssue(
                        file: url,
                        stage: .spectroscopyFile,
                        reason: error.localizedDescription,
                        badLineCount: badLineCount
                    )
                )
            }
        }
        return ScanReport(items: output, issues: issues)
    }

    public func loadHeader(_ url: URL) throws -> SpectroscopyFile {
        try Task.checkCancellation()
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw SpectroscopyParserError.cannotRead(url)
        }
        defer { try? handle.close() }

        let byteCount = try handle.seekToEnd()
        guard byteCount <= Self.maximumFileByteCount else {
            throw SpectroscopyParserError.fileTooLarge(
                url,
                byteCount: byteCount,
                maximumByteCount: Self.maximumFileByteCount
            )
        }

        try handle.seek(toOffset: 0)
        let prefixLimit = min(Int(byteCount), Self.headerSniffByteCount)
        let prefix = try readUpTo(handle, count: prefixLimit)
        try Task.checkCancellation()

        guard let markerRange = prefix.range(of: Self.dataMarkerBytes) else {
            throw SpectroscopyParserError.missingData(url)
        }
        if prefix[..<markerRange.lowerBound].contains(0x00) {
            throw SpectroscopyParserError.missingData(url)
        }

        let headerSlice = prefix[..<markerRange.lowerBound]
        guard let headerText = decodeTextSlice(headerSlice) else {
            throw SpectroscopyParserError.cannotRead(url)
        }
        try Task.checkCancellation()

        guard let columnLine = firstNonEmptyLine(in: prefix[markerRange.upperBound...]) else {
            throw SpectroscopyParserError.missingColumns(url)
        }

        let header = parseSpectroscopyHeader(headerText[...])
        let columns = makeUniqueColumnNames(
            trimTrailingEmptyColumns(splitSpectroscopyLineStrings(columnLine[...]))
        )
        guard columns.count >= 2 else {
            throw SpectroscopyParserError.missingColumns(url)
        }

        let kind = spectroscopyKind(experiment: header["Experiment"], filename: url.lastPathComponent)
        let xIndex = 0
        let yIndex = preferredYColumn(for: kind, columns: columns)
        guard yIndex < columns.count else {
            throw SpectroscopyParserError.missingColumns(url)
        }

        let resourceValues = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let modifiedTime = resourceValues?.contentModificationDate ?? Date.distantPast
        let curve = SpectroscopyCurve(
            filename: url.lastPathComponent,
            modifiedTime: modifiedTime,
            columns: columns,
            valuesByColumn: [:],
            x: [],
            y: [],
            isDataLoaded: false
        )

        return SpectroscopyFile(
            path: url,
            filename: url.lastPathComponent,
            kind: kind,
            experiment: header["Experiment"] ?? kind.label,
            experimentIdentity: SpectroscopyExperimentIdentity.make(
                experiment: header["Experiment"],
                fallbackKind: kind
            ),
            modifiedTime: modifiedTime,
            savedTime: parseSpectroscopyDate(header["Saved Date"]),
            position: parsePosition(header),
            xLabel: columns[xIndex],
            yLabel: columns[yIndex],
            colorIndex: stableSpectrumColorIndex(for: url.lastPathComponent),
            curve: curve
        )
    }

    public func loadFile(_ url: URL) throws -> SpectroscopyFile {
        try Task.checkCancellation()
        return try loadFileWithDiagnostics(url).file
    }

    public func loadCurveData(for file: SpectroscopyFile) throws -> SpectroscopyCurve {
        try Task.checkCancellation()
        return try loadFileWithDiagnostics(file.path, curveID: file.curve.id).file.curve
    }

    private func loadFileWithDiagnostics(
        _ url: URL,
        curveID: UUID = UUID()
    ) throws -> (file: SpectroscopyFile, badLineCount: Int) {
        try Task.checkCancellation()
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw SpectroscopyParserError.cannotRead(url)
        }
        defer { try? handle.close() }

        let byteCount = try handle.seekToEnd()
        guard byteCount <= Self.maximumFileByteCount else {
            throw SpectroscopyParserError.fileTooLarge(
                url,
                byteCount: byteCount,
                maximumByteCount: Self.maximumFileByteCount
            )
        }

        try handle.seek(toOffset: 0)
        let prefixLimit = min(Int(byteCount), Self.headerSniffByteCount)
        let prefix = try readUpTo(handle, count: prefixLimit)
        try Task.checkCancellation()

        let markerRange = prefix.range(of: Self.dataMarkerBytes)
        let nulSearchSlice = markerRange.map { prefix[..<$0.lowerBound] } ?? prefix[...]
        if nulSearchSlice.contains(0x00) {
            throw SpectroscopyParserError.missingData(url)
        }
        if byteCount > UInt64(Self.headerSniffByteCount), markerRange == nil {
            throw SpectroscopyParserError.missingData(url)
        }

        var data = prefix
        let totalBytes = Int(byteCount)
        if data.count < totalBytes {
            data.reserveCapacity(totalBytes)
            let chunkSize = 1_048_576
            while data.count < totalBytes {
                try Task.checkCancellation()
                let chunk = try readUpTo(handle, count: min(chunkSize, totalBytes - data.count))
                if chunk.isEmpty { break }
                data.append(chunk)
            }
        }

        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw SpectroscopyParserError.cannotRead(url)
        }
        try Task.checkCancellation()
        guard let dataRange = text.range(of: "[DATA]") else {
            throw SpectroscopyParserError.missingData(url)
        }

        let headerSlice = text[..<dataRange.lowerBound]
        let dataSlice = text[dataRange.upperBound...]
        let header = parseSpectroscopyHeader(headerSlice)

        var columns: [String]?
        var columnBuffers: [[Double]] = []
        var rowCells: [Substring] = []
        var rowValues: [Double] = []
        var badLineCount = 0
        var rowLineIndex = 0

        for rawLine in dataSlice.split(whereSeparator: \.isNewline) {
            let line = trimmingWhitespace(rawLine)
            guard !line.isEmpty else { continue }

            guard let resolvedColumns = columns else {
                let parsedColumns = makeUniqueColumnNames(
                    trimTrailingEmptyColumns(splitSpectroscopyLineStrings(line))
                )
                guard parsedColumns.count >= 2 else {
                    throw SpectroscopyParserError.missingColumns(url)
                }
                columns = parsedColumns
                let estimatedRows = max(
                    16,
                    dataSlice.utf8.count / max(1, parsedColumns.count * 12)
                )
                columnBuffers = Array(repeating: [], count: parsedColumns.count)
                for columnIndex in columnBuffers.indices {
                    columnBuffers[columnIndex].reserveCapacity(estimatedRows)
                }
                rowCells.reserveCapacity(parsedColumns.count)
                rowValues = [Double](repeating: 0, count: parsedColumns.count)
                continue
            }

            if rowLineIndex.isMultiple(of: 256) {
                try Task.checkCancellation()
            }
            rowLineIndex += 1

            splitSpectroscopyLine(line, into: &rowCells)
            guard rowCells.count == resolvedColumns.count else {
                badLineCount += 1
                continue
            }

            var isValidRow = true
            for index in resolvedColumns.indices {
                guard let value = parseSpectroscopyCell(rowCells[index]) else {
                    isValidRow = false
                    break
                }
                rowValues[index] = value
            }
            guard isValidRow else {
                badLineCount += 1
                continue
            }
            for index in resolvedColumns.indices {
                columnBuffers[index].append(rowValues[index])
            }
        }

        guard let columns else {
            throw SpectroscopyParserError.missingColumns(url)
        }

        let kind = spectroscopyKind(experiment: header["Experiment"], filename: url.lastPathComponent)
        let xIndex = 0
        let yIndex = preferredYColumn(for: kind, columns: columns)
        guard yIndex < columns.count else {
            throw SpectroscopyParserError.missingColumns(url)
        }

        try Task.checkCancellation()
        let resolvedPair = bestPlottableColumnPair(
            columnBuffers: columnBuffers,
            preferredXIndex: xIndex,
            preferredYIndex: yIndex
        )
        guard resolvedPair.pairCount >= 2 else {
            throw SpectroscopyParserError.insufficientValidRows(
                url,
                validRowCount: resolvedPair.pairCount,
                badLineCount: badLineCount
            )
        }

        let resolvedXIndex = resolvedPair.xIndex
        let resolvedYIndex = resolvedPair.yIndex
        let defaultFinitePairs = SpectroscopyCurve.finitePoints(
            xs: columnBuffers[resolvedXIndex],
            ys: columnBuffers[resolvedYIndex]
        )
        let xs = defaultFinitePairs.map(\.x)
        let ys = defaultFinitePairs.map(\.y)
        let valuesByColumn = Dictionary(uniqueKeysWithValues: zip(columns, columnBuffers))
        let resourceValues = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let modifiedTime = resourceValues?.contentModificationDate ?? Date.distantPast
        let xLabel = columns[resolvedXIndex]
        let yLabel = columns[resolvedYIndex]
        let curve = SpectroscopyCurve(
            id: curveID,
            filename: url.lastPathComponent,
            modifiedTime: modifiedTime,
            columns: columns,
            valuesByColumn: valuesByColumn,
            x: xs,
            y: ys,
            isDataLoaded: true
        )

        return (
            SpectroscopyFile(
                path: url,
                filename: url.lastPathComponent,
                kind: kind,
                experiment: header["Experiment"] ?? kind.label,
                experimentIdentity:
                    SpectroscopyExperimentIdentity.make(
                        experiment: header["Experiment"],
                        fallbackKind: kind
                    ),
                modifiedTime: modifiedTime,
                savedTime: parseSpectroscopyDate(header["Saved Date"]),
                position: parsePosition(header),
                xLabel: xLabel,
                yLabel: yLabel,
                colorIndex: stableSpectrumColorIndex(for: url.lastPathComponent),
                curve: curve
            ),
            badLineCount
        )
    }
}

private func decodeTextSlice(_ slice: Data.SubSequence) -> String? {
    let data = Data(slice)
    return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
}

private func firstNonEmptyLine(in slice: Data.SubSequence) -> String? {
    var cursor = slice.startIndex
    while cursor < slice.endIndex {
        let lineStart = cursor
        while cursor < slice.endIndex,
              slice[cursor] != 0x0A,
              slice[cursor] != 0x0D {
            cursor = slice.index(after: cursor)
        }
        let lineEnd = cursor
        while cursor < slice.endIndex,
              (slice[cursor] == 0x0A || slice[cursor] == 0x0D) {
            cursor = slice.index(after: cursor)
        }
        if lineStart < lineEnd, let decoded = decodeTextSlice(slice[lineStart..<lineEnd]) {
            let trimmed = trimmingWhitespace(decoded[...])
            if !trimmed.isEmpty {
                return String(trimmed)
            }
        }
    }
    return nil
}

private func finitePointPairCount(xs: [Double], ys: [Double]) -> Int {
    var count = 0
    for (x, y) in zip(xs, ys) where x.isFinite && y.isFinite {
        count += 1
    }
    return count
}

private func bestPlottableColumnPair(
    columnBuffers: [[Double]],
    preferredXIndex: Int,
    preferredYIndex: Int
) -> (xIndex: Int, yIndex: Int, pairCount: Int) {
    let preferredCount = finitePointPairCount(
        xs: columnBuffers[preferredXIndex],
        ys: columnBuffers[preferredYIndex]
    )
    if preferredCount >= 2 {
        return (preferredXIndex, preferredYIndex, preferredCount)
    }

    var bestX = preferredXIndex
    var bestY = preferredYIndex
    var bestCount = preferredCount

    for candidateX in columnBuffers.indices {
        let xs = columnBuffers[candidateX]
        for candidateY in columnBuffers.indices where candidateY != candidateX {
            if candidateX == preferredXIndex && candidateY == preferredYIndex {
                continue
            }
            let ys = columnBuffers[candidateY]
            let pairCount = finitePointPairCount(xs: xs, ys: ys)
            if pairCount >= 2 {
                return (candidateX, candidateY, pairCount)
            }
            if pairCount > bestCount {
                bestX = candidateX
                bestY = candidateY
                bestCount = pairCount
            }
        }
    }

    return (bestX, bestY, bestCount)
}

private func parseSpectroscopyHeader(_ text: Substring) -> [String: String] {
    var header: [String: String] = [:]
    var cells: [Substring] = []
    for rawLine in text.split(whereSeparator: \.isNewline) {
        splitSpectroscopyLine(rawLine, into: &cells)
        guard cells.count >= 2 else { continue }
        header[String(cells[0])] = String(cells[1])
    }
    return header
}

@inline(__always)
private func trimmingWhitespace(_ slice: Substring) -> Substring {
    var start = slice.startIndex
    var end = slice.endIndex
    while start < end, slice[start].isWhitespace {
        start = slice.index(after: start)
    }
    while end > start {
        let previous = slice.index(before: end)
        guard slice[previous].isWhitespace else { break }
        end = previous
    }
    return slice[start..<end]
}

private func splitSpectroscopyLine(
    _ line: Substring,
    into cells: inout [Substring]
) {
    cells.removeAll(keepingCapacity: true)
    if line.contains("\t") {
        var start = line.startIndex
        while true {
            if let tabIndex = line[start...].firstIndex(of: "\t") {
                cells.append(trimmingWhitespace(line[start..<tabIndex]))
                start = line.index(after: tabIndex)
            } else {
                cells.append(trimmingWhitespace(line[start...]))
                break
            }
        }
        return
    }
    var index = line.startIndex
    while index < line.endIndex {
        while index < line.endIndex, line[index].isWhitespace {
            index = line.index(after: index)
        }
        guard index < line.endIndex else { break }
        let tokenStart = index
        while index < line.endIndex, !line[index].isWhitespace {
            index = line.index(after: index)
        }
        cells.append(line[tokenStart..<index])
    }
}

private func splitSpectroscopyLineStrings(_ line: Substring) -> [String] {
    var cells: [Substring] = []
    splitSpectroscopyLine(line, into: &cells)
    return cells.map(String.init)
}

private func makeUniqueColumnNames(_ columns: [String]) -> [String] {
    // Reserve literal labels, including numbered labels appearing later in the header.
    let reserved = Set(columns)
    var nextSuffix: [String: Int] = [:]
    return columns.map { column in
        let name = column.isEmpty ? "Column" : column
        guard var suffix = nextSuffix[name] else {
            nextSuffix[name] = 2
            return name
        }

        var candidate: String
        repeat {
            candidate = "\(name) (\(suffix))"
            suffix += 1
        } while reserved.contains(candidate)
        nextSuffix[name] = suffix
        return candidate
    }
}

private func trimTrailingEmptyColumns(_ columns: [String]) -> [String] {
    var trimmed = columns
    while trimmed.last?.isEmpty == true {
        trimmed.removeLast()
    }
    return trimmed
}

private func spectroscopyKind(experiment: String?, filename: String) -> SpectroscopyKind {
    let folded = "\(experiment ?? "") \(filename)".lowercased()
    if folded.contains("bias") { return .bias }
    if folded.contains("z spectroscopy") || folded.hasPrefix("z-") || folded.contains("/z-") {
        return .z
    }
    return .other
}

private func preferredYColumn(for kind: SpectroscopyKind, columns: [String]) -> Int {
    let preferred: [String]
    switch kind {
    case .z:
        preferred = ["OC M1 Freq. Shift (Hz)", "Frequency Shift", "Current (A)"]
    case .bias:
        preferred = ["Current (A)", "OC M1 Freq. Shift (Hz)"]
    case .other:
        preferred = ["Current (A)", "OC M1 Freq. Shift (Hz)"]
    }

    for name in preferred {
        if let index = columns.firstIndex(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
            return index
        }
    }
    if let index = columns.firstIndex(where: { !$0.localizedCaseInsensitiveContains("[bwd]") && $0 != columns[0] }) {
        return index
    }
    return min(1, columns.count - 1)
}

private func parsePosition(_ header: [String: String]) -> (x: Double, y: Double)? {
    guard let x = parseEngineeringDouble(header["X (m)"] ?? ""),
          let y = parseEngineeringDouble(header["Y (m)"] ?? "") else {
        return nil
    }
    return (x, y)
}

private let spectroscopyDateParser = POSIXDateParser(formats: [
    "dd.MM.yyyy HH:mm:ss",
    "dd.MM.yy HH:mm:ss",
    "yyyy-MM-dd HH:mm:ss",
])

private func parseSpectroscopyDate(_ value: String?) -> Date? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    return spectroscopyDateParser.date(from: trimmed)
}

private func readUpTo(_ handle: FileHandle, count: Int) throws -> Data {
    guard count > 0 else { return Data() }
    var buffer = Data()
    buffer.reserveCapacity(count)
    while buffer.count < count {
        try Task.checkCancellation()
        let chunk = try handle.read(upToCount: count - buffer.count) ?? Data()
        if chunk.isEmpty { break }
        buffer.append(chunk)
    }
    return buffer
}

@inline(__always)
private func isCaseInsensitiveNA(_ slice: Substring) -> Bool {
    var bytes = slice.utf8.makeIterator()
    guard let b0 = bytes.next(), (b0 == 0x4E || b0 == 0x6E),
          let b1 = bytes.next(), b1 == 0x2F,
          let b2 = bytes.next(), (b2 == 0x41 || b2 == 0x61),
          bytes.next() == nil else {
        return false
    }
    return true
}

@inline(__always)
private func siMultiplier(for suffix: Character) -> Double? {
    switch suffix {
    case "f": 1e-15
    case "p": 1e-12
    case "n": 1e-9
    case "u", "µ": 1e-6
    case "m": 1e-3
    case "k": 1e3
    case "M": 1e6
    case "G": 1e9
    default: nil
    }
}

@inline(__always)
private func parseScaledEngineeringSuffix(_ trimmed: Substring) -> Double? {
    guard let suffix = trimmed.last, let multiplier = siMultiplier(for: suffix) else {
        return nil
    }
    let numberPart = trimmingWhitespace(trimmed.dropLast())
    guard let value = Double(numberPart) else { return nil }
    let scaled = value * multiplier
    return scaled.isFinite ? scaled : nil
}

func parseSpectroscopyCell(_ raw: String) -> Double? {
    parseSpectroscopyCell(raw[...])
}

private func parseSpectroscopyCell(_ raw: Substring) -> Double? {
    let trimmed = trimmingWhitespace(raw)
    guard !trimmed.isEmpty else { return nil }
    if let direct = Double(trimmed) {
        return direct.isFinite ? direct : .nan
    }
    if isCaseInsensitiveNA(trimmed) {
        return .nan
    }
    return parseScaledEngineeringSuffix(trimmed)
}

public func parseEngineeringDouble(_ raw: String) -> Double? {
    parseEngineeringDouble(raw[...])
}

private func parseEngineeringDouble(_ raw: Substring) -> Double? {
    let trimmed = trimmingWhitespace(raw)
    guard !trimmed.isEmpty, !isCaseInsensitiveNA(trimmed) else { return nil }
    if let direct = Double(trimmed) {
        return direct.isFinite ? direct : nil
    }
    return parseScaledEngineeringSuffix(trimmed)
}

private func stableSpectrumColorIndex(for filename: String) -> Int {
    let base = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
    var digits = ""
    var hasStartedDigits = false
    for character in base.reversed() {
        if character.isNumber {
            digits.insert(character, at: digits.startIndex)
            hasStartedDigits = true
        } else if hasStartedDigits {
            break
        }
    }
    if let value = Int(digits), value > 0 {
        return value - 1
    }
    var hash: UInt32 = 2166136261
    for byte in base.utf8 {
        hash ^= UInt32(byte)
        hash &*= 16777619
    }
    return Int(hash % 8)
}
