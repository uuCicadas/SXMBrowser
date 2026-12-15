import Darwin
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
    private static let dataMarkerBytes: [UInt8] = [0x5B, 0x44, 0x41, 0x54, 0x41, 0x5D] // "[DATA]"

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
        let fd = try openReadOnlyDescriptor(url)
        defer { Darwin.close(fd) }

        let byteCount = try regularFileByteCount(fd: fd, url: url)
        guard byteCount <= Self.maximumFileByteCount else {
            throw SpectroscopyParserError.fileTooLarge(
                url,
                byteCount: byteCount,
                maximumByteCount: Self.maximumFileByteCount
            )
        }

        let totalBytes = Int(byteCount)
        let prefixLimit = min(totalBytes, Self.headerSniffByteCount)
        var prefix = try readBytes(fd: fd, url: url, fileOffset: 0, count: prefixLimit)
        try Task.checkCancellation()

        guard let markerRange = findDataMarker(in: prefix) else {
            throw SpectroscopyParserError.missingData(url)
        }
        if containsNulByte(in: prefix, upTo: markerRange.lowerBound) {
            throw SpectroscopyParserError.missingData(url)
        }

        let headerText: String = prefix.withUnsafeBytes { rawBuf in
            let slice = UnsafeRawBufferPointer(rebasing: rawBuf[..<markerRange.lowerBound])
            return decodeTextBuffer(slice)
        }
        try Task.checkCancellation()

        // If the column line right after [DATA] crosses headerSniffByteCount, extend once so
        // loadHeader and loadCurveData always see the exact same column list and schema.
        var columnLine = prefix.withUnsafeBytes { rawBuf -> String? in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            return firstNonEmptyLine(in: bytes, from: markerRange.upperBound, upTo: prefix.count)?.line
        }
        if columnLine == nil || (prefix.count < totalBytes && !hasNewlineAfterFirstNonEmptyLine(in: prefix, from: markerRange.upperBound)) {
            let previousCount = prefix.count
            let extraLimit = min(totalBytes, previousCount + 65_536)
            if extraLimit > previousCount {
                prefix.count = extraLimit
                try readIntoBuffer(
                    fd: fd,
                    url: url,
                    data: &prefix,
                    bufferOffset: previousCount,
                    fileOffset: previousCount,
                    count: extraLimit - previousCount
                )
                columnLine = prefix.withUnsafeBytes { rawBuf -> String? in
                    let bytes = rawBuf.bindMemory(to: UInt8.self)
                    return firstNonEmptyLine(in: bytes, from: markerRange.upperBound, upTo: prefix.count)?.line
                }
            }
        }

        guard let columnLine else {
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
        let url = file.path
        let (data, markerRange) = try readValidatedFileData(url)
        let parsed = try parseDataSection(
            in: data,
            url: url,
            markerUpperBound: markerRange.upperBound,
            kind: file.kind,
            expectedColumns: file.curve.columns,
            expectedSchema: file.curve.columnSchema
        )
        return SpectroscopyCurve(
            id: file.curve.id,
            filename: file.filename,
            modifiedTime: file.modifiedTime,
            columns: parsed.columns,
            valuesByColumn: parsed.valuesByColumn,
            x: parsed.xs,
            y: parsed.ys,
            columnSchema: parsed.columnSchema,
            isDataLoaded: true
        )
    }

    private func loadFileWithDiagnostics(
        _ url: URL,
        curveID: UUID = UUID()
    ) throws -> (file: SpectroscopyFile, badLineCount: Int) {
        try Task.checkCancellation()
        let (data, markerRange) = try readValidatedFileData(url)

        let headerText: String = data.withUnsafeBytes { rawBuf in
            let slice = UnsafeRawBufferPointer(rebasing: rawBuf[..<markerRange.lowerBound])
            return decodeTextBuffer(slice)
        }
        let header = parseSpectroscopyHeader(headerText[...])
        let kind = spectroscopyKind(experiment: header["Experiment"], filename: url.lastPathComponent)

        let parsed = try parseDataSection(
            in: data,
            url: url,
            markerUpperBound: markerRange.upperBound,
            kind: kind,
            expectedColumns: nil,
            expectedSchema: nil
        )

        let resourceValues = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let modifiedTime = resourceValues?.contentModificationDate ?? Date.distantPast
        let xLabel = parsed.columns[parsed.xIndex]
        let yLabel = parsed.columns[parsed.yIndex]
        let curve = SpectroscopyCurve(
            id: curveID,
            filename: url.lastPathComponent,
            modifiedTime: modifiedTime,
            columns: parsed.columns,
            valuesByColumn: parsed.valuesByColumn,
            x: parsed.xs,
            y: parsed.ys,
            columnSchema: parsed.columnSchema,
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
            parsed.badLineCount
        )
    }

    private struct ParsedDataSection {
        let columns: [String]
        let columnSchema: SpectroscopyColumnSchema
        let valuesByColumn: [String: [Double]]
        let xIndex: Int
        let yIndex: Int
        let xs: [Double]
        let ys: [Double]
        let badLineCount: Int
    }

    private func readValidatedFileData(_ url: URL) throws -> (data: Data, markerRange: Range<Int>) {
        let fd = try openReadOnlyDescriptor(url)
        defer { Darwin.close(fd) }

        let byteCount = try regularFileByteCount(fd: fd, url: url)
        guard byteCount <= Self.maximumFileByteCount else {
            throw SpectroscopyParserError.fileTooLarge(
                url,
                byteCount: byteCount,
                maximumByteCount: Self.maximumFileByteCount
            )
        }

        let totalBytes = Int(byteCount)
        let prefixLimit = min(totalBytes, Self.headerSniffByteCount)
        var data = Data(count: prefixLimit)
        try readIntoBuffer(
            fd: fd,
            url: url,
            data: &data,
            bufferOffset: 0,
            fileOffset: 0,
            count: prefixLimit
        )
        try Task.checkCancellation()

        let markerRange = findDataMarker(in: data)
        let nulCheckLimit = markerRange?.lowerBound ?? data.count
        if containsNulByte(in: data, upTo: nulCheckLimit) {
            throw SpectroscopyParserError.missingData(url)
        }
        guard let markerRange else {
            throw SpectroscopyParserError.missingData(url)
        }

        if data.count == prefixLimit, prefixLimit < totalBytes {
            data.count = totalBytes
            let chunkSize = 1_048_576
            var currentOffset = prefixLimit
            while currentOffset < totalBytes {
                try Task.checkCancellation()
                let readSize = min(chunkSize, totalBytes - currentOffset)
                let bytesRead = try readIntoBuffer(
                    fd: fd,
                    url: url,
                    data: &data,
                    bufferOffset: currentOffset,
                    fileOffset: currentOffset,
                    count: readSize
                )
                currentOffset += bytesRead
                if bytesRead < readSize { break }
            }
        }

        return (data, markerRange)
    }

    private func parseDataSection(
        in data: Data,
        url: URL,
        markerUpperBound: Int,
        kind: SpectroscopyKind,
        expectedColumns: [String]?,
        expectedSchema: SpectroscopyColumnSchema?
    ) throws -> ParsedDataSection {
        try Task.checkCancellation()

        var columns: [String] = []
        var columnBuffers: [[Double]] = []
        var badLineCount = 0
        var parseError: Error?

        data.withUnsafeBytes { rawBuf in
            let bytes = rawBuf.bindMemory(to: UInt8.self)
            let totalBytes = bytes.count
            guard let base = bytes.baseAddress else {
                parseError = SpectroscopyParserError.missingColumns(url)
                return
            }

            guard let headerLineMatch = firstNonEmptyLine(in: bytes, from: markerUpperBound, upTo: totalBytes) else {
                parseError = SpectroscopyParserError.missingColumns(url)
                return
            }

            let parsedColumns = makeUniqueColumnNames(
                trimTrailingEmptyColumns(splitSpectroscopyLineStrings(headerLineMatch.line[...]))
            )
            guard parsedColumns.count >= 2 else {
                parseError = SpectroscopyParserError.missingColumns(url)
                return
            }

            columns = parsedColumns
            let columnCount = parsedColumns.count
            let dataStartOffset = headerLineMatch.nextOffset
            let estimatedRows = max(
                16,
                (totalBytes - dataStartOffset) / max(1, columnCount * 12)
            )
            columnBuffers = Array(repeating: [], count: columnCount)
            for idx in columnBuffers.indices {
                columnBuffers[idx].reserveCapacity(estimatedRows)
            }

            var rowValues = [Double](repeating: 0, count: columnCount)
            var rowLineIndex = 0
            var cursor = dataStartOffset

            do {
                while cursor < totalBytes {
                    while cursor < totalBytes,
                          base[cursor] == 0x0A || base[cursor] == 0x0D {
                        cursor += 1
                    }
                    guard cursor < totalBytes else { break }

                    let lineStart = cursor
                    while cursor < totalBytes,
                          base[cursor] != 0x0A && base[cursor] != 0x0D {
                        cursor += 1
                    }
                    let lineEnd = cursor

                    var trimmedStart = lineStart
                    var trimmedEnd = lineEnd
                    while trimmedStart < trimmedEnd, isASCIIHorizontalWhitespace(base[trimmedStart]) {
                        trimmedStart += 1
                    }
                    while trimmedEnd > trimmedStart, isASCIIHorizontalWhitespace(base[trimmedEnd - 1]) {
                        trimmedEnd -= 1
                    }
                    guard trimmedStart < trimmedEnd else { continue }

                    if (rowLineIndex & 255) == 0 {
                        try Task.checkCancellation()
                    }
                    rowLineIndex += 1

                    let trimmedLength = trimmedEnd - trimmedStart
                    let hasTab = Darwin.memchr(base + trimmedStart, 0x09, trimmedLength) != nil
                    var isValidRow = true

                    if hasTab {
                        var cellStart = trimmedStart
                        var col = 0
                        while col < columnCount {
                            let cellEnd: Int
                            let nextCellStart: Int
                            if let tabPtr = Darwin.memchr(base + cellStart, 0x09, trimmedEnd - cellStart) {
                                let tabOffset = UnsafeRawPointer(tabPtr) - UnsafeRawPointer(base)
                                if col == columnCount - 1 {
                                    isValidRow = false
                                    break
                                }
                                cellEnd = tabOffset
                                nextCellStart = tabOffset + 1
                            } else {
                                if col < columnCount - 1 {
                                    isValidRow = false
                                    break
                                }
                                cellEnd = trimmedEnd
                                nextCellStart = trimmedEnd
                            }

                            var cs = cellStart
                            var ce = cellEnd
                            while cs < ce, isASCIIHorizontalWhitespace(base[cs]) {
                                cs += 1
                            }
                            while ce > cs, isASCIIHorizontalWhitespace(base[ce - 1]) {
                                ce -= 1
                            }

                            if cs >= ce {
                                isValidRow = false
                                break
                            }

                            if let parsed = parseSpectroscopyCellBytes(base: base, start: cs, end: ce) {
                                rowValues[col] = parsed
                            } else if containsNonASCIIByte(base: base, start: cs, end: ce),
                                      let fallback = parseSpectroscopyCellFallback(base: base, start: cs, end: ce) {
                                rowValues[col] = fallback
                            } else {
                                isValidRow = false
                                break
                            }
                            cellStart = nextCellStart
                            col += 1
                        }
                    } else {
                        var pos = trimmedStart
                        var col = 0
                        while col < columnCount {
                            while pos < trimmedEnd, isASCIIHorizontalWhitespace(base[pos]) {
                                pos += 1
                            }
                            guard pos < trimmedEnd else {
                                isValidRow = false
                                break
                            }
                            let tokenStart = pos
                            while pos < trimmedEnd, !isASCIIHorizontalWhitespace(base[pos]) {
                                pos += 1
                            }
                            if let parsed = parseSpectroscopyCellBytes(base: base, start: tokenStart, end: pos) {
                                rowValues[col] = parsed
                            } else if containsNonASCIIByte(base: base, start: trimmedStart, end: trimmedEnd) {
                                isValidRow = parseRowFallback(
                                    base: base,
                                    start: trimmedStart,
                                    end: trimmedEnd,
                                    columnCount: columnCount,
                                    into: &rowValues
                                )
                                pos = trimmedEnd
                                break
                            } else {
                                isValidRow = false
                                break
                            }
                            col += 1
                        }
                        if isValidRow {
                            while pos < trimmedEnd, isASCIIHorizontalWhitespace(base[pos]) {
                                pos += 1
                            }
                            if pos < trimmedEnd {
                                isValidRow = false
                            }
                        }
                    }

                    guard isValidRow else {
                        badLineCount += 1
                        continue
                    }

                    for col in 0..<columnCount {
                        columnBuffers[col].append(rowValues[col])
                    }
                }
            } catch {
                parseError = error
            }
        }

        if let parseError {
            throw parseError
        }
        guard columns.count >= 2 else {
            throw SpectroscopyParserError.missingColumns(url)
        }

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
        let rawXs = columnBuffers[resolvedXIndex]
        let rawYs = columnBuffers[resolvedYIndex]
        var xs: [Double] = []
        var ys: [Double] = []
        xs.reserveCapacity(resolvedPair.pairCount)
        ys.reserveCapacity(resolvedPair.pairCount)
        let sampleCount = min(rawXs.count, rawYs.count)
        for index in 0..<sampleCount {
            let x = rawXs[index]
            let y = rawYs[index]
            if x.isFinite && y.isFinite {
                xs.append(x)
                ys.append(y)
            }
        }

        let valuesByColumn = Dictionary(uniqueKeysWithValues: zip(columns, columnBuffers))
        let resolvedSchema: SpectroscopyColumnSchema
        if let expectedColumns, let expectedSchema, columns == expectedColumns {
            resolvedSchema = expectedSchema
        } else {
            resolvedSchema = SpectroscopyColumnSchema(columns: columns)
        }

        return ParsedDataSection(
            columns: columns,
            columnSchema: resolvedSchema,
            valuesByColumn: valuesByColumn,
            xIndex: resolvedXIndex,
            yIndex: resolvedYIndex,
            xs: xs,
            ys: ys,
            badLineCount: badLineCount
        )
    }

    private func openReadOnlyDescriptor(_ url: URL) throws -> Int32 {
        let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_RDONLY)
        }
        guard fd >= 0 else {
            throw SpectroscopyParserError.cannotRead(url)
        }
        return fd
    }

    private func regularFileByteCount(fd: Int32, url: URL) throws -> UInt64 {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0, st.st_size >= 0 else {
            throw SpectroscopyParserError.cannotRead(url)
        }
        return UInt64(st.st_size)
    }

    private func readBytes(fd: Int32, url: URL, fileOffset: Int, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        try readIntoBuffer(
            fd: fd,
            url: url,
            data: &data,
            bufferOffset: 0,
            fileOffset: fileOffset,
            count: count
        )
        return data
    }

    @discardableResult
    private func readIntoBuffer(
        fd: Int32,
        url: URL,
        data: inout Data,
        bufferOffset: Int,
        fileOffset: Int,
        count: Int
    ) throws -> Int {
        guard count > 0 else { return 0 }
        precondition(bufferOffset >= 0 && fileOffset >= 0 && bufferOffset + count <= data.count)
        var totalRead = 0
        try data.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress else {
                throw SpectroscopyParserError.cannotRead(url)
            }
            while totalRead < count {
                try Task.checkCancellation()
                let readBytes = Darwin.pread(
                    fd,
                    base.advanced(by: bufferOffset + totalRead),
                    count - totalRead,
                    off_t(fileOffset + totalRead)
                )
                if readBytes < 0 {
                    if errno == EINTR { continue }
                    throw SpectroscopyParserError.cannotRead(url)
                }
                if readBytes == 0 { break }
                totalRead += readBytes
            }
        }
        if totalRead < count {
            data.count = bufferOffset + totalRead
        }
        return totalRead
    }

    private func findDataMarker(in data: Data) -> Range<Int>? {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = rawBuf.count
            guard count >= 6 else { return nil }
            let marker: [UInt8] = Self.dataMarkerBytes
            guard let foundPtr = Darwin.memmem(base, count, marker, 6) else {
                return nil
            }
            let offset = UnsafeRawPointer(foundPtr) - UnsafeRawPointer(base)
            return offset..<(offset + 6)
        }
    }

    private func containsNulByte(in data: Data, upTo limit: Int) -> Bool {
        guard limit > 0 else { return false }
        return data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return false }
            let boundedLimit = min(limit, rawBuf.count)
            return Darwin.memchr(base, 0, boundedLimit) != nil
        }
    }
}

private let exactPowersOfTen: [Double] = [
    1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7,
    1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15,
    1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
]

@inline(__always)
private func isASCIIHorizontalWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0B || byte == 0x0C
}

@inline(__always)
private func containsNonASCIIByte(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Bool {
    for index in start..<end where base[index] >= 0x80 {
        return true
    }
    return false
}

private func decodeTextBuffer(_ rawBuf: UnsafeRawBufferPointer) -> String {
    if rawBuf.isEmpty { return "" }
    let bytes = rawBuf.bindMemory(to: UInt8.self)
    if let utf8 = String(bytes: bytes, encoding: .utf8) {
        return utf8
    }
    return String(bytes: bytes, encoding: .isoLatin1) ?? ""
}

private func firstNonEmptyLine(
    in bytes: UnsafeBufferPointer<UInt8>,
    from startOffset: Int,
    upTo limit: Int
) -> (line: String, nextOffset: Int)? {
    guard let base = bytes.baseAddress else { return nil }
    let boundedLimit = min(limit, bytes.count)
    var cursor = startOffset
    while cursor < boundedLimit {
        while cursor < boundedLimit,
              base[cursor] == 0x0A || base[cursor] == 0x0D {
            cursor += 1
        }
        guard cursor < boundedLimit else { break }
        let lineStart = cursor
        while cursor < boundedLimit,
              base[cursor] != 0x0A && base[cursor] != 0x0D {
            cursor += 1
        }
        let lineEnd = cursor
        while cursor < boundedLimit,
              base[cursor] == 0x0A || base[cursor] == 0x0D {
            cursor += 1
        }
        let slice = UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(bytes)[lineStart..<lineEnd])
        let decoded = decodeTextBuffer(slice)
        let trimmed = trimmingWhitespace(decoded[...])
        if !trimmed.isEmpty {
            return (String(trimmed), cursor)
        }
    }
    return nil
}

private func hasNewlineAfterFirstNonEmptyLine(in data: Data, from startOffset: Int) -> Bool {
    data.withUnsafeBytes { rawBuf in
        let bytes = rawBuf.bindMemory(to: UInt8.self)
        guard let base = bytes.baseAddress else { return false }
        let count = bytes.count
        var cursor = startOffset
        while cursor < count {
            while cursor < count, base[cursor] == 0x0A || base[cursor] == 0x0D {
                cursor += 1
            }
            guard cursor < count else { return false }
            var hasContent = false
            while cursor < count, base[cursor] != 0x0A && base[cursor] != 0x0D {
                if !isASCIIHorizontalWhitespace(base[cursor]) {
                    hasContent = true
                }
                cursor += 1
            }
            if hasContent {
                return cursor < count && (base[cursor] == 0x0A || base[cursor] == 0x0D)
            }
        }
        return false
    }
}

@inline(__always)
private func siMultiplier(forByte byte: UInt8) -> Double? {
    switch byte {
    case 0x66: 1e-15 // 'f'
    case 0x70: 1e-12 // 'p'
    case 0x6E: 1e-9  // 'n'
    case 0x75, 0xB5: 1e-6 // 'u' or Latin-1 'µ'
    case 0x6D: 1e-3  // 'm'
    case 0x6B: 1e3   // 'k'
    case 0x4D: 1e6   // 'M'
    case 0x47: 1e9   // 'G'
    default: nil
    }
}

@inline(__always)
private func strtodFallback(base: UnsafePointer<UInt8>, start: Int, end: Int) -> Double? {
    let count = end - start
    guard count > 0 else { return nil }
    let slice = UnsafeBufferPointer(start: base + start, count: count)
    guard let text = String(bytes: slice, encoding: .utf8) else { return nil }
    return Double(text)
}

@inline(__always)
private func parseSpectroscopyCellBytes(
    base: UnsafePointer<UInt8>,
    start: Int,
    end: Int
) -> Double? {
    guard start < end else { return nil }

    var p = start
    var isNegative = false
    let first = base[p]
    if first == 0x2D { // '-'
        isNegative = true
        p += 1
    } else if first == 0x2B { // '+'
        p += 1
    }
    guard p < end else { return nil }

    // Hex floats (e.g. 0x1.fp3): delegate directly to strtod_l.
    if p + 1 < end && base[p] == 0x30 && (base[p + 1] == 0x78 || base[p + 1] == 0x58) {
        guard let hexVal = strtodFallback(base: base, start: start, end: end) else {
            return nil
        }
        return hexVal.isFinite ? hexVal : .nan
    }

    let lead = base[p]
    if (lead >= 0x30 && lead <= 0x39) || lead == 0x2E {
        var mantissa: UInt64 = 0
        var sigDigits = 0
        var exp10 = 0
        var hasDigit = false
        var canFastPath = true

        while p < end {
            let b = base[p]
            guard b >= 0x30 && b <= 0x39 else { break }
            hasDigit = true
            let digit = UInt64(b &- 0x30)
            if mantissa != 0 || digit != 0 {
                if sigDigits < 15 {
                    mantissa = mantissa &* 10 &+ digit
                    sigDigits += 1
                } else {
                    if digit != 0 { canFastPath = false }
                    exp10 += 1
                }
            }
            p += 1
        }

        if p < end && base[p] == 0x2E { // '.'
            p += 1
            while p < end {
                let b = base[p]
                guard b >= 0x30 && b <= 0x39 else { break }
                hasDigit = true
                let digit = UInt64(b &- 0x30)
                if mantissa == 0 && digit == 0 {
                    exp10 -= 1
                } else if sigDigits < 15 {
                    mantissa = mantissa &* 10 &+ digit
                    sigDigits += 1
                    exp10 -= 1
                } else if digit != 0 {
                    canFastPath = false
                }
                p += 1
            }
        }

        guard hasDigit else { return nil }

        if p < end && (base[p] == 0x65 || base[p] == 0x45) { // 'e' / 'E'
            p += 1
            var expNegative = false
            if p < end {
                if base[p] == 0x2D {
                    expNegative = true
                    p += 1
                } else if base[p] == 0x2B {
                    p += 1
                }
            }
            var expDigits = 0
            var parsedExp = 0
            while p < end {
                let b = base[p]
                guard b >= 0x30 && b <= 0x39 else { break }
                if parsedExp < 10_000 {
                    parsedExp = parsedExp &* 10 &+ Int(b &- 0x30)
                }
                expDigits += 1
                p += 1
            }
            guard expDigits > 0 else { return nil }
            exp10 += expNegative ? -parsedExp : parsedExp
        }

        if p == end {
            if mantissa == 0 {
                return isNegative ? -0.0 : 0.0
            }
            if canFastPath && exp10 >= -22 && exp10 <= 22 {
                var value = Double(mantissa)
                if exp10 > 0 {
                    value *= exactPowersOfTen[exp10]
                } else if exp10 < 0 {
                    value /= exactPowersOfTen[-exp10]
                }
                return isNegative ? -value : value
            }
            guard let fallback = strtodFallback(base: base, start: start, end: end) else {
                return nil
            }
            return fallback.isFinite ? fallback : .nan
        }

        // Trailing characters: check engineering SI suffix (e.g. "100p", "1.5 u", "2.5 µ").
        let multiplier: Double
        let suffixStart: Int
        if end - p >= 2 && base[end - 2] == 0xC2 && base[end - 1] == 0xB5 {
            multiplier = 1e-6
            suffixStart = end - 2
        } else if let m = siMultiplier(forByte: base[end - 1]) {
            multiplier = m
            suffixStart = end - 1
        } else {
            return nil
        }

        for gap in p..<suffixStart {
            if !isASCIIHorizontalWhitespace(base[gap]) {
                return nil
            }
        }

        let numericValue: Double
        if mantissa == 0 {
            numericValue = isNegative ? -0.0 : 0.0
        } else if canFastPath && exp10 >= -22 && exp10 <= 22 {
            var value = Double(mantissa)
            if exp10 > 0 {
                value *= exactPowersOfTen[exp10]
            } else if exp10 < 0 {
                value /= exactPowersOfTen[-exp10]
            }
            numericValue = isNegative ? -value : value
        } else {
            guard let parsed = strtodFallback(base: base, start: start, end: p) else {
                return nil
            }
            numericValue = parsed
        }
        guard numericValue.isFinite else { return nil }
        let scaled = numericValue * multiplier
        return scaled.isFinite ? scaled : nil
    }

    // Non-numeric lead: check N/A, NaN, Inf, Infinity.
    if end - start == 3,
       (base[start] | 0x20) == 0x6E,
       base[start + 1] == 0x2F,
       (base[start + 2] | 0x20) == 0x61 {
        return .nan
    }
    if let nonNumeric = strtodFallback(base: base, start: start, end: end) {
        return nonNumeric.isFinite ? nonNumeric : .nan
    }
    return nil
}

private func parseSpectroscopyCellFallback(
    base: UnsafePointer<UInt8>,
    start: Int,
    end: Int
) -> Double? {
    let slice = UnsafeRawBufferPointer(start: base + start, count: end - start)
    let text = decodeTextBuffer(slice)
    return parseSpectroscopyCell(text[...])
}

private func parseRowFallback(
    base: UnsafePointer<UInt8>,
    start: Int,
    end: Int,
    columnCount: Int,
    into rowValues: inout [Double]
) -> Bool {
    let slice = UnsafeRawBufferPointer(start: base + start, count: end - start)
    let line = decodeTextBuffer(slice)
    var cells: [Substring] = []
    cells.reserveCapacity(columnCount)
    splitSpectroscopyLine(trimmingWhitespace(line[...]), into: &cells)
    guard cells.count == columnCount else { return false }
    for index in 0..<columnCount {
        guard let value = parseSpectroscopyCell(cells[index]) else {
            return false
        }
        rowValues[index] = value
    }
    return true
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
