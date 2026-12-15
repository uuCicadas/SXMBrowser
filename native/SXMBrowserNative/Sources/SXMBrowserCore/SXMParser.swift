import Darwin
import Foundation

public enum SXMParserError: LocalizedError, Equatable, Sendable {
    case markerNotFound(URL)
    case missingPixels(URL)
    case invalidPixels(URL, rawValue: String)
    case pixelDimensionsOutOfRange(
        URL,
        width: Int,
        height: Int,
        maximumDimension: Int
    )
    case pixelCountOverflow(URL, width: Int, height: Int)
    case pixelCountExceedsLimit(URL, count: Int, maximumCount: Int)
    case missingChannels(URL)
    case duplicateChannel(URL, name: String)
    case missingScanType(URL)
    case unsupportedScanType(URL, rawValue: String)
    case dataSizeOverflow(URL, pixelCount: Int, matrixCount: Int)
    case matrixNotFound(URL, channel: String, direction: ScanDirection)
    case cannotOpen(URL)
    case shortData(URL, expectedBytes: UInt64, availableBytes: UInt64)

    public var errorDescription: String? {
        switch self {
        case .markerNotFound(let url): "SXM data marker not found: \(url.lastPathComponent)"
        case .missingPixels(let url): "SCAN_PIXELS not found: \(url.lastPathComponent)"
        case .invalidPixels(let url, let rawValue):
            "Invalid SCAN_PIXELS \"\(rawValue)\": \(url.lastPathComponent)"
        case .pixelDimensionsOutOfRange(let url, let width, let height, let maximumDimension):
            "SCAN_PIXELS \(width)×\(height) must be within 1...\(maximumDimension): \(url.lastPathComponent)"
        case .pixelCountOverflow(let url, let width, let height):
            "SCAN_PIXELS \(width)×\(height) overflows the supported size: \(url.lastPathComponent)"
        case .pixelCountExceedsLimit(let url, let count, let maximumCount):
            "SXM has \(count) pixels; maximum is \(maximumCount): \(url.lastPathComponent)"
        case .missingChannels(let url): "DATA_INFO has no channels: \(url.lastPathComponent)"
        case .duplicateChannel(let url, let name):
            "DATA_INFO contains duplicate channel \"\(name)\": \(url.lastPathComponent)"
        case .missingScanType(let url):
            "SCANIT_TYPE not found: \(url.lastPathComponent)"
        case .unsupportedScanType(let url, let rawValue):
            "Unsupported SCANIT_TYPE \"\(rawValue)\": \(url.lastPathComponent)"
        case .dataSizeOverflow(let url, let pixelCount, let matrixCount):
            "Matrix byte size overflows for \(pixelCount) pixels × \(matrixCount) matrices: \(url.lastPathComponent)"
        case .matrixNotFound(let url, let channel, let direction):
            "Matrix \(channel) \(direction.label) is not available: \(url.lastPathComponent)"
        case .cannotOpen(let url): "Cannot open file: \(url.path)"
        case .shortData(let url, let expectedBytes, let availableBytes):
            "File has \(availableBytes) matrix bytes; expected \(expectedBytes): \(url.lastPathComponent)"
        }
    }
}

private let dataMarker = Data([0x1a, 0x04])

private enum SXMStorageEncoding {
    case float32MSBFirst
}

struct ChannelSpec: Sendable {
    let name: String
    let unit: String
    let directions: [ScanDirection]
}

public final class SXMParser: Sendable {
    public static let maximumPixelDimension = 16_384
    public static let maximumPixelCount = 64 * 1024 * 1024
    private static let bytesPerSample = 4
    private static let headerChunkByteCount = 64 * 1024
    private static let matrixReadBufferByteCount = 256 * 1024

    public init() {}

    public func scanFolder(_ folder: URL) throws -> ScanReport<SXMMetadata> {
        try Task.checkCancellation()
        let urls = try FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        let sxmURLs = urls
            .filter { $0.pathExtension.lowercased() == "sxm" }
            .sorted(by: SXMScanPathOrdering.orderedBefore)

        var output: [SXMMetadata] = []
        var issues: [ScanIssue] = []
        for url in sxmURLs {
            try Task.checkCancellation()
            do {
                output.append(try loadMetadata(url))
            } catch let error as CancellationError {
                throw error
            } catch {
                issues.append(
                    ScanIssue(
                        file: url,
                        stage: .sxmMetadata,
                        reason: error.localizedDescription
                    )
                )
            }
        }
        return ScanReport(items: output, issues: issues)
    }

    public func loadMetadata(_ url: URL) throws -> SXMMetadata {
        try Task.checkCancellation()
        let fd = try openReadOnlyDescriptor(url)
        defer { Darwin.close(fd) }
        let headerRead = try readHeader(fd: fd, url: url)
        try Task.checkCancellation()
        return try metadata(
            from: url,
            header: headerRead.header,
            specs: try parseDataInfo(
                headerRead.header["DATA_INFO"] ?? "",
                cancellation: .task
            )
        )
    }

    public func validateCompleteness(_ url: URL) throws {
        try Task.checkCancellation()
        let fd = try openReadOnlyDescriptor(url)
        defer { Darwin.close(fd) }

        let headerRead = try readHeader(fd: fd, url: url)
        try Task.checkCancellation()
        let specs = try parseDataInfo(
            headerRead.header["DATA_INFO"] ?? "",
            cancellation: .task
        )
        let pixels = try parsePixels(headerRead.header["SCAN_PIXELS"], url: url)
        guard !specs.isEmpty else { throw SXMParserError.missingChannels(url) }
        var channelNames: Set<String> = []
        for spec in specs where !channelNames.insert(spec.name).inserted {
            throw SXMParserError.duplicateChannel(url, name: spec.name)
        }
        try Task.checkCancellation()
        _ = try storageEncoding(headerRead.header["SCANIT_TYPE"], url: url)
        let layout = try matrixLayout(
            url: url,
            width: pixels.width,
            height: pixels.height,
            specs: specs
        )
        try validateFileLength(
            fd: fd,
            url: url,
            payloadOffset: headerRead.bodyOffset,
            layout: layout
        )
    }

    public func loadFullFile(_ metadata: SXMMetadata) throws -> SXMFullFile {
        try Task.checkCancellation()
        let fd = try openReadOnlyDescriptor(metadata.path)
        defer { Darwin.close(fd) }
        let headerRead = try readHeader(fd: fd, url: metadata.path)
        try Task.checkCancellation()
        let specs = try parseDataInfo(
            headerRead.header["DATA_INFO"] ?? "",
            cancellation: .task
        )
        let currentMetadata = try self.metadata(
            from: metadata.path,
            header: headerRead.header,
            specs: specs,
            id: metadata.id
        )
        let encoding = try storageEncoding(
            headerRead.header["SCANIT_TYPE"],
            url: metadata.path
        )
        try Task.checkCancellation()
        let matrices = try readMatrices(
            fd: fd,
            url: metadata.path,
            offset: headerRead.bodyOffset,
            width: currentMetadata.pixels.width,
            height: currentMetadata.pixels.height,
            specs: specs,
            scanDir: currentMetadata.scanDir,
            encoding: encoding
        )
        try Task.checkCancellation()
        let channels = channelsFromSpecs(specs, matrices: matrices)
        let refreshed = SXMMetadata(
            id: metadata.id,
            path: metadata.path,
            filename: metadata.filename,
            header: currentMetadata.header,
            recordedTime: currentMetadata.recordedTime,
            modifiedTime: currentMetadata.modifiedTime,
            pixels: currentMetadata.pixels,
            scanRange: currentMetadata.scanRange,
            scanOffset: currentMetadata.scanOffset,
            scanAngle: currentMetadata.scanAngle,
            scanDir: currentMetadata.scanDir,
            zControllerOn: currentMetadata.zControllerOn,
            channels: channels,
            defaultChannel: chooseDefaultChannel(
                channels,
                zControllerOn: currentMetadata.zControllerOn
            )
        )
        return SXMFullFile(metadata: refreshed, matrices: matrices)
    }

    public func loadMatrix(
        _ metadata: SXMMetadata,
        key: MatrixKey
    ) throws -> Matrix {
        try Task.checkCancellation()
        let fd = try openReadOnlyDescriptor(metadata.path)
        defer { Darwin.close(fd) }
        let headerRead = try readHeader(fd: fd, url: metadata.path)
        try Task.checkCancellation()
        let specs = try parseDataInfo(
            headerRead.header["DATA_INFO"] ?? "",
            cancellation: .task
        )
        let currentMetadata = try self.metadata(
            from: metadata.path,
            header: headerRead.header,
            specs: specs,
            id: metadata.id
        )
        let encoding = try storageEncoding(
            headerRead.header["SCANIT_TYPE"],
            url: metadata.path
        )
        let layout = try matrixLayout(
            url: metadata.path,
            width: currentMetadata.pixels.width,
            height: currentMetadata.pixels.height,
            specs: specs
        )
        guard let matrixIndex = matrixIndex(for: key, specs: specs) else {
            throw SXMParserError.matrixNotFound(
                metadata.path,
                channel: key.channel,
                direction: key.direction
            )
        }
        try Task.checkCancellation()
        return try readMatrix(
            fd: fd,
            url: metadata.path,
            payloadOffset: headerRead.bodyOffset,
            layout: layout,
            matrixIndex: matrixIndex,
            direction: key.direction,
            scanDir: currentMetadata.scanDir,
            encoding: encoding
        )
    }

    private func metadata(
        from url: URL,
        header: [String: String],
        specs: [ChannelSpec],
        id: UUID = UUID()
    ) throws -> SXMMetadata {
        try Task.checkCancellation()
        let pixels = try parsePixels(header["SCAN_PIXELS"], url: url)
        guard !specs.isEmpty else { throw SXMParserError.missingChannels(url) }
        var channelNames: Set<String> = []
        for spec in specs where !channelNames.insert(spec.name).inserted {
            throw SXMParserError.duplicateChannel(url, name: spec.name)
        }
        try Task.checkCancellation()
        _ = try storageEncoding(header["SCANIT_TYPE"], url: url)

        let resourceValues = try? url.resourceValues(forKeys: [.contentModificationDateKey])
        let modifiedTime = resourceValues?.contentModificationDate ?? Date.distantPast
        let zControllerOn = parseZControllerOn(header["Z-CONTROLLER"] ?? "")
        let channels = channelsFromSpecs(specs, matrices: nil)

        return SXMMetadata(
            id: id,
            path: url,
            filename: url.lastPathComponent,
            header: header,
            recordedTime: parseRecordedTime(header),
            modifiedTime: modifiedTime,
            pixels: pixels,
            scanRange: parseFloatPair(header["SCAN_RANGE"]),
            scanOffset: parseFloatPair(header["SCAN_OFFSET"]),
            scanAngle: parseSingleFloat(header["SCAN_ANGLE"]),
            scanDir: cleanSingleLine(header["SCAN_DIR"]),
            zControllerOn: zControllerOn,
            channels: channels,
            defaultChannel: chooseDefaultChannel(channels, zControllerOn: zControllerOn)
        )
    }

    private func openReadOnlyDescriptor(_ url: URL) throws -> Int32 {
        let fd = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_RDONLY)
        }
        guard fd >= 0 else {
            throw SXMParserError.cannotOpen(url)
        }
        return fd
    }

    private func preadChunk(
        fd: Int32,
        into buffer: UnsafeMutableRawPointer,
        count: Int,
        offset: off_t
    ) throws -> Int {
        while true {
            let bytesRead = Darwin.pread(fd, buffer, count, offset)
            if bytesRead < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return bytesRead
        }
    }

    private func readHeader(
        fd: Int32,
        url: URL
    ) throws -> (text: String, header: [String: String], bodyOffset: UInt64) {
        try Task.checkCancellation()
        var buffer = Data()
        var chunkBuffer = [UInt8](repeating: 0, count: Self.headerChunkByteCount)
        var totalOffset: UInt64 = 0
        while true {
            try Task.checkCancellation()
            let readCount = try chunkBuffer.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return try preadChunk(
                    fd: fd,
                    into: base,
                    count: rawBuf.count,
                    offset: off_t(totalOffset)
                )
            }
            if readCount == 0 { break }
            let previousCount = buffer.count
            chunkBuffer.withUnsafeBytes { rawBuf in
                if let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    buffer.append(base, count: readCount)
                }
            }
            let searchStart = max(0, previousCount - (dataMarker.count - 1))
            if let range = buffer.range(of: dataMarker, in: searchStart..<buffer.count) {
                let headerData = buffer.subdata(in: 0..<range.lowerBound)
                let text = String(data: headerData, encoding: .utf8)
                    ?? String(data: headerData, encoding: .isoLatin1)
                    ?? String(decoding: headerData, as: UTF8.self)
                try Task.checkCancellation()
                return (
                    text,
                    try parseHeader(text, cancellation: .task),
                    UInt64(range.upperBound)
                )
            }
            totalOffset += UInt64(readCount)
            if totalOffset > 16 * 1024 * 1024 {
                break
            }
        }
        throw SXMParserError.markerNotFound(url)
    }

    private func readMatrices(
        fd: Int32,
        url: URL,
        offset: UInt64,
        width: Int,
        height: Int,
        specs: [ChannelSpec],
        scanDir: String?,
        encoding: SXMStorageEncoding
    ) throws -> [MatrixKey: Matrix] {
        try Task.checkCancellation()
        let layout = try matrixLayout(
            url: url,
            width: width,
            height: height,
            specs: specs
        )
        try validateFileLength(fd: fd, url: url, payloadOffset: offset, layout: layout)

        var matrices: [MatrixKey: Matrix] = [:]
        matrices.reserveCapacity(layout.matrixCount)
        var reusableBuffer = [UInt8](
            repeating: 0,
            count: chunkBufferByteCount(forMatrixByteCount: layout.byteCount)
        )
        var consumedPayloadBytes = 0

        for spec in specs {
            for direction in spec.directions {
                try Task.checkCancellation()
                let (matrixOffset, offsetOverflow) = offset.addingReportingOverflow(
                    UInt64(consumedPayloadBytes)
                )
                guard !offsetOverflow else {
                    throw SXMParserError.dataSizeOverflow(
                        url,
                        pixelCount: layout.itemCount,
                        matrixCount: layout.matrixCount
                    )
                }
                let values = try readAndDecodeMatrix(
                    fd: fd,
                    url: url,
                    matrixOffset: matrixOffset,
                    matrixBytesBefore: consumedPayloadBytes,
                    layout: layout,
                    direction: direction,
                    scanDir: scanDir,
                    encoding: encoding,
                    reusableBuffer: &reusableBuffer
                )
                consumedPayloadBytes += layout.byteCount
                try Task.checkCancellation()
                matrices[MatrixKey(channel: spec.name, direction: direction)] = Matrix(
                    width: width,
                    height: height,
                    values: values
                )
            }
        }
        return matrices
    }

    private struct MatrixLayout {
        let width: Int
        let height: Int
        let itemCount: Int
        let byteCount: Int
        let matrixCount: Int
        let expectedPayloadBytes: Int
    }

    private func matrixLayout(
        url: URL,
        width: Int,
        height: Int,
        specs: [ChannelSpec]
    ) throws -> MatrixLayout {
        let (itemCount, pixelOverflow) = width.multipliedReportingOverflow(by: height)
        guard !pixelOverflow else {
            throw SXMParserError.pixelCountOverflow(
                url,
                width: width,
                height: height
            )
        }
        let (byteCount, matrixByteOverflow) = itemCount.multipliedReportingOverflow(
            by: Self.bytesPerSample
        )
        guard !matrixByteOverflow else {
            throw SXMParserError.dataSizeOverflow(
                url,
                pixelCount: itemCount,
                matrixCount: 1
            )
        }

        var matrixCount = 0
        for spec in specs {
            try Task.checkCancellation()
            let (nextCount, overflowed) = matrixCount.addingReportingOverflow(
                spec.directions.count
            )
            guard !overflowed else {
                throw SXMParserError.dataSizeOverflow(
                    url,
                    pixelCount: itemCount,
                    matrixCount: matrixCount
                )
            }
            matrixCount = nextCount
        }
        let (expectedPayloadBytes, payloadOverflow) = byteCount
            .multipliedReportingOverflow(by: matrixCount)
        guard !payloadOverflow else {
            throw SXMParserError.dataSizeOverflow(
                url,
                pixelCount: itemCount,
                matrixCount: matrixCount
            )
        }
        return MatrixLayout(
            width: width,
            height: height,
            itemCount: itemCount,
            byteCount: byteCount,
            matrixCount: matrixCount,
            expectedPayloadBytes: expectedPayloadBytes
        )
    }

    private func matrixIndex(
        for key: MatrixKey,
        specs: [ChannelSpec]
    ) -> Int? {
        var index = 0
        for spec in specs {
            for direction in spec.directions {
                if spec.name == key.channel, direction == key.direction {
                    return index
                }
                index += 1
            }
        }
        return nil
    }

    private func validateFileLength(
        fd: Int32,
        url: URL,
        payloadOffset: UInt64,
        layout: MatrixLayout
    ) throws {
        try Task.checkCancellation()
        var statInfo = stat()
        guard Darwin.fstat(fd, &statInfo) == 0, statInfo.st_size >= 0 else {
            throw SXMParserError.cannotOpen(url)
        }
        let fileLength = UInt64(statInfo.st_size)
        let availablePayloadBytes = fileLength >= payloadOffset
            ? fileLength - payloadOffset
            : 0
        let expectedPayloadBytes = UInt64(layout.expectedPayloadBytes)
        guard availablePayloadBytes >= expectedPayloadBytes else {
            throw SXMParserError.shortData(
                url,
                expectedBytes: expectedPayloadBytes,
                availableBytes: availablePayloadBytes
            )
        }
    }

    private func chunkBufferByteCount(forMatrixByteCount byteCount: Int) -> Int {
        max(Self.bytesPerSample, min(byteCount, Self.matrixReadBufferByteCount))
    }

    private func readMatrix(
        fd: Int32,
        url: URL,
        payloadOffset: UInt64,
        layout: MatrixLayout,
        matrixIndex: Int,
        direction: ScanDirection,
        scanDir: String?,
        encoding: SXMStorageEncoding
    ) throws -> Matrix {
        try Task.checkCancellation()
        try validateFileLength(
            fd: fd,
            url: url,
            payloadOffset: payloadOffset,
            layout: layout
        )
        let (relativeOffset, offsetOverflow) = layout.byteCount
            .multipliedReportingOverflow(by: matrixIndex)
        guard !offsetOverflow,
              let relativeOffset64 = UInt64(exactly: relativeOffset) else {
            throw SXMParserError.dataSizeOverflow(
                url,
                pixelCount: layout.itemCount,
                matrixCount: layout.matrixCount
            )
        }
        let (matrixOffset, matrixOffsetOverflow) = payloadOffset
            .addingReportingOverflow(relativeOffset64)
        guard !matrixOffsetOverflow else {
            throw SXMParserError.dataSizeOverflow(
                url,
                pixelCount: layout.itemCount,
                matrixCount: layout.matrixCount
            )
        }

        var reusableBuffer = [UInt8](
            repeating: 0,
            count: chunkBufferByteCount(forMatrixByteCount: layout.byteCount)
        )
        let values = try readAndDecodeMatrix(
            fd: fd,
            url: url,
            matrixOffset: matrixOffset,
            matrixBytesBefore: relativeOffset,
            layout: layout,
            direction: direction,
            scanDir: scanDir,
            encoding: encoding,
            reusableBuffer: &reusableBuffer
        )
        return Matrix(
            width: layout.width,
            height: layout.height,
            values: values
        )
    }

    private func readAndDecodeMatrix(
        fd: Int32,
        url: URL,
        matrixOffset: UInt64,
        matrixBytesBefore: Int,
        layout: MatrixLayout,
        direction: ScanDirection,
        scanDir: String?,
        encoding: SXMStorageEncoding,
        reusableBuffer: inout [UInt8]
    ) throws -> [Float] {
        guard layout.itemCount > 0 else { return [] }
        guard Int64(exactly: matrixOffset) != nil else {
            throw SXMParserError.dataSizeOverflow(
                url,
                pixelCount: layout.itemCount,
                matrixCount: layout.matrixCount
            )
        }

        let flipHorizontally = (direction == .bwd)
        let flipVertically = isUpwardScanDirection(scanDir)
        let width = layout.width
        let height = layout.height
        let itemCount = layout.itemCount
        let totalByteCount = layout.byteCount

        var decodeError: Error?
        let values = [Float](unsafeUninitializedCapacity: itemCount) { dstBuffer, initializedCount in
            initializedCount = 0
            guard let dstBase = dstBuffer.baseAddress else { return }

            do {
                var bytesReadTotal = 0
                var carryCount = 0
                var srcRow = 0
                var srcCol = 0
                var samplesSinceCancelCheck = 0

                while bytesReadTotal < totalByteCount {
                    try Task.checkCancellation()
                    let remainingBytes = totalByteCount - bytesReadTotal
                    let freeSpace = reusableBuffer.count - carryCount
                    let toRead = min(freeSpace, remainingBytes)

                    guard let fileOffset = off_t(exactly: matrixOffset + UInt64(bytesReadTotal)) else {
                        throw SXMParserError.dataSizeOverflow(
                            url,
                            pixelCount: itemCount,
                            matrixCount: layout.matrixCount
                        )
                    }

                    let readCount = try reusableBuffer.withUnsafeMutableBytes { rawBuf -> Int in
                        guard let base = rawBuf.baseAddress else { return 0 }
                        return try preadChunk(
                            fd: fd,
                            into: base.advanced(by: carryCount),
                            count: toRead,
                            offset: fileOffset
                        )
                    }
                    if readCount == 0 {
                        throw SXMParserError.shortData(
                            url,
                            expectedBytes: UInt64(layout.expectedPayloadBytes),
                            availableBytes: UInt64(matrixBytesBefore + bytesReadTotal)
                        )
                    }

                    bytesReadTotal += readCount
                    let bufferedBytes = carryCount + readCount
                    let completeSamples = bufferedBytes / Self.bytesPerSample
                    let consumedBytes = completeSamples * Self.bytesPerSample
                    let newCarry = bufferedBytes - consumedBytes

                    if completeSamples > 0 {
                        try reusableBuffer.withUnsafeBytes { rawBuf in
                            guard let rawBase = rawBuf.baseAddress else { return }
                            var sampleCursor = 0
                            while sampleCursor < completeSamples {
                                let rowRemaining = width - srcCol
                                let runCount = min(completeSamples - sampleCursor, rowRemaining)
                                let dstRow = flipVertically ? (height - 1 - srcRow) : srcRow
                                let dstRowStart = dstRow * width

                                var k = 0
                                while k < runCount {
                                    if samplesSinceCancelCheck >= 4_096 {
                                        try Task.checkCancellation()
                                        samplesSinceCancelCheck = 0
                                    }
                                    let batch = min(runCount - k, 4_096 - samplesSinceCancelCheck)
                                    let byteStart = (sampleCursor + k) * Self.bytesPerSample
                                    if flipHorizontally {
                                        let dstStart = dstRowStart + (width - 1 - (srcCol + k))
                                        switch encoding {
                                        case .float32MSBFirst:
                                            for j in 0..<batch {
                                                let rawBits = rawBase.loadUnaligned(
                                                    fromByteOffset: byteStart + j * Self.bytesPerSample,
                                                    as: UInt32.self
                                                )
                                                dstBase[dstStart - j] = Float(
                                                    bitPattern: UInt32(bigEndian: rawBits)
                                                )
                                            }
                                        }
                                    } else {
                                        let dstStart = dstRowStart + srcCol + k
                                        switch encoding {
                                        case .float32MSBFirst:
                                            for j in 0..<batch {
                                                let rawBits = rawBase.loadUnaligned(
                                                    fromByteOffset: byteStart + j * Self.bytesPerSample,
                                                    as: UInt32.self
                                                )
                                                dstBase[dstStart + j] = Float(
                                                    bitPattern: UInt32(bigEndian: rawBits)
                                                )
                                            }
                                        }
                                    }
                                    k += batch
                                    samplesSinceCancelCheck += batch
                                }

                                sampleCursor += runCount
                                srcCol += runCount
                                if srcCol == width {
                                    srcCol = 0
                                    srcRow += 1
                                }
                            }
                        }
                    }

                    if newCarry > 0 {
                        for i in 0..<newCarry {
                            reusableBuffer[i] = reusableBuffer[consumedBytes + i]
                        }
                    }
                    carryCount = newCarry
                }

                try Task.checkCancellation()
                initializedCount = itemCount
            } catch {
                decodeError = error
            }
        }

        if let decodeError {
            throw decodeError
        }
        return values
    }
}

public func parseHeader(_ headerText: String) -> [String: String] {
    try! parseHeader(headerText, cancellation: .none)
}

private func parseHeader(
    _ headerText: String,
    cancellation: CancellationCheckpoint
) throws -> [String: String] {
    try cancellation.check()
    var header: [String: String] = [:]
    var currentKey: String?
    var currentLines: [String] = []

    for (lineIndex, rawLine) in headerText
        .split(whereSeparator: \.isNewline)
        .enumerated() {
        if lineIndex.isMultiple(of: 128) {
            try cancellation.check()
        }
        let rawLine = String(rawLine)
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.hasPrefix(":") && line.hasSuffix(":") && line.count > 2 {
            if let key = currentKey {
                header[key] = currentLines.joined(separator: "\n").trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
            }
            let key = String(line.dropFirst().dropLast())
            if key == "SCANIT_END" {
                currentKey = nil
                currentLines.removeAll()
                break
            }
            currentKey = key
            currentLines.removeAll()
        } else if currentKey != nil {
            currentLines.append(line)
        }
    }

    if let key = currentKey {
        header[key] = currentLines.joined(separator: "\n").trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
    }
    try cancellation.check()
    return header
}

func parseDataInfo(_ value: String) -> [ChannelSpec] {
    try! parseDataInfo(value, cancellation: .none)
}

private func parseDataInfo(
    _ value: String,
    cancellation: CancellationCheckpoint
) throws -> [ChannelSpec] {
    try cancellation.check()
    let lines = value
        .split(whereSeparator: \.isNewline)
        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    guard lines.count >= 2 else { return [] }

    let header = splitDataLine(lines[0]).map { $0.lowercased() }
    var specs: [ChannelSpec] = []
    for (lineIndex, line) in lines.dropFirst().enumerated() {
        if lineIndex.isMultiple(of: 128) {
            try cancellation.check()
        }
        let parts = splitDataLine(line)
        if parts.count < 2 { continue }
        var row: [String: String] = [:]
        for (idx, key) in header.enumerated() where idx < parts.count {
            row[key] = parts[idx]
        }
        let name = row["name"] ?? parts[safe: 1] ?? parts[0]
        let unit = row["unit"] ?? parts[safe: 2] ?? ""
        let directionValue = (row["direction"] ?? parts[safe: 3] ?? "both").lowercased()
        specs.append(ChannelSpec(name: name, unit: unit, directions: directions(for: directionValue)))
    }
    try cancellation.check()
    return specs
}

func chooseDefaultChannel(_ channels: [SXMChannel], zControllerOn: Bool?) -> String? {
    guard !channels.isEmpty else { return nil }
    let freq = channels.first(where: { isFrequencyShiftChannel($0.name) })?.name
    if zControllerOn == false, let freq {
        return freq
    }
    if let topography = channels.first(where: { classifyChannel($0.name) == .topography })?.name {
        return topography
    }
    if let freq {
        return freq
    }
    return channels[0].name
}

func channelsFromSpecs(_ specs: [ChannelSpec], matrices: [MatrixKey: Matrix]?) -> [SXMChannel] {
    specs.map { spec in
        let dirs: [ScanDirection]
        if let matrices {
            dirs = ScanDirection.allCases.filter { matrices[MatrixKey(channel: spec.name, direction: $0)] != nil }
        } else {
            dirs = spec.directions
        }
        return SXMChannel(name: spec.name, unit: spec.unit, directions: dirs, kind: classifyChannel(spec.name))
    }
}

private func splitDataLine(_ line: String) -> [String] {
    if line.contains("\t") {
        return line.split(separator: "\t").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    return line.split(whereSeparator: \.isWhitespace).map(String.init)
}

private func directions(for value: String) -> [ScanDirection] {
    if ["both", "fwd+bwd", "forward+backward"].contains(value) {
        return [.fwd, .bwd]
    }
    if ["backward", "bwd"].contains(value) {
        return [.bwd]
    }
    return [.fwd]
}

private func parsePixels(
    _ value: String?,
    url: URL
) throws -> (width: Int, height: Int) {
    guard let value else { throw SXMParserError.missingPixels(url) }
    let parts = value.split(whereSeparator: \.isWhitespace)
    guard parts.count == 2,
          let width = Int(parts[0]),
          let height = Int(parts[1]) else {
        throw SXMParserError.invalidPixels(url, rawValue: value)
    }

    let (pixelCount, overflowed) = width.multipliedReportingOverflow(by: height)
    guard !overflowed else {
        throw SXMParserError.pixelCountOverflow(
            url,
            width: width,
            height: height
        )
    }
    guard (1...SXMParser.maximumPixelDimension).contains(width),
          (1...SXMParser.maximumPixelDimension).contains(height) else {
        throw SXMParserError.pixelDimensionsOutOfRange(
            url,
            width: width,
            height: height,
            maximumDimension: SXMParser.maximumPixelDimension
        )
    }
    guard pixelCount <= SXMParser.maximumPixelCount else {
        throw SXMParserError.pixelCountExceedsLimit(
            url,
            count: pixelCount,
            maximumCount: SXMParser.maximumPixelCount
        )
    }
    return (width, height)
}

private func storageEncoding(
    _ value: String?,
    url: URL
) throws -> SXMStorageEncoding {
    guard let value,
          !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        throw SXMParserError.missingScanType(url)
    }
    let tokens = value
        .split(whereSeparator: \.isWhitespace)
        .map { $0.uppercased() }
    guard tokens == ["FLOAT", "MSBFIRST"] else {
        throw SXMParserError.unsupportedScanType(url, rawValue: value)
    }
    return .float32MSBFirst
}

private func parseFloatPair(_ value: String?) -> (x: Double, y: Double)? {
    guard let value else { return nil }
    let parts = value.split(whereSeparator: \.isWhitespace)
    guard parts.count >= 2, let x = Double(parts[0]), let y = Double(parts[1]) else { return nil }
    return (x, y)
}

private func parseSingleFloat(_ value: String?) -> Double? {
    guard let value else { return nil }
    return value.split(whereSeparator: \.isWhitespace).first.flatMap { Double($0) }
}

private let sxmRecordedTimeParser = POSIXDateParser(formats: [
    "dd.MM.yyyy HH:mm:ss",
    "dd.MM.yy HH:mm:ss",
    "yyyy-MM-dd HH:mm:ss",
    "MM/dd/yyyy HH:mm:ss",
])

private func parseRecordedTime(_ header: [String: String]) -> Date? {
    guard let dateValue = cleanSingleLine(header["REC_DATE"]) else { return nil }
    let timeValue = cleanSingleLine(header["REC_TIME"]) ?? "00:00:00"
    return sxmRecordedTimeParser.date(from: "\(dateValue) \(timeValue)")
}

private func parseZControllerOn(_ value: String) -> Bool? {
    let lines = value
        .split(whereSeparator: \.isNewline)
        .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    if lines.count >= 2 {
        let labels = splitDataLine(lines[0]).map { $0.lowercased() }
        let values = splitDataLine(lines[1]).map { $0.lowercased() }
        var hasStatusColumn = false
        for (idx, label) in labels.enumerated()
        where ["on/off", "on", "active"].contains(label) && idx < values.count {
            hasStatusColumn = true
            if let parsed = parseZControllerToken(values[idx]) {
                return parsed
            }
        }
        if hasStatusColumn {
            return nil
        }
    }

    for line in lines where isZControllerStatusLine(line) {
        if let parsed = parseZControllerTokensInLine(line) {
            return parsed
        }
    }

    for line in lines {
        if let parsed = parseZControllerTokensInLine(line) {
            return parsed
        }
    }
    return nil
}

private func isZControllerStatusLine(_ line: String) -> Bool {
    line.lowercased()
        .split(whereSeparator: { !$0.isLetter })
        .contains("status")
}

private func parseZControllerToken(_ token: String) -> Bool? {
    switch token {
    case "1", "on", "true": true
    case "0", "off", "false": false
    default: nil
    }
}

private func parseZControllerTokensInLine(_ line: String) -> Bool? {
    let candidateText: String
    if let separatorIndex = line.firstIndex(where: { $0 == ":" || $0 == "=" }) {
        let rhs = line[line.index(after: separatorIndex)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        candidateText = rhs.isEmpty ? line : rhs
    } else {
        candidateText = line
    }
    let tokens = candidateText
        .lowercased()
        .split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "." && $0 != "-" && $0 != "+" })
        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
        .filter { !$0.isEmpty }
    let states = tokens.compactMap(parseZControllerToken)
    guard let first = states.first, states.allSatisfy({ $0 == first }) else {
        return nil
    }
    return first
}

private func cleanSingleLine(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed.split(whereSeparator: \.isNewline).first.map(String.init)
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
