import Foundation
import Testing
@testable import SXMBrowserCore

private func makeSXMFixture(
    pixels: String = "2 2",
    scanType: String? = "FLOAT MSBFIRST",
    scanDir: String? = nil,
    zController: String? = nil,
    comment: String? = nil,
    direction: String = "forward",
    samples: [Float] = [],
    channelRows: [String]? = nil,
    trailingBytes: Data = Data()
) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("sxm-parser-\(UUID().uuidString).sxm")
    let scanTypeSection = scanType.map {
        ":SCANIT_TYPE:\n\($0)\n"
    } ?? ""
    let scanDirSection = scanDir.map {
        ":SCAN_DIR:\n\($0)\n"
    } ?? ""
    let zControllerSection = zController.map {
        ":Z-CONTROLLER:\n\($0)\n"
    } ?? ""
    let commentSection = comment.map {
        ":COMMENT:\n\($0)\n"
    } ?? ""
    let rows = channelRows ?? ["0\tZ\tm\t\(direction)"]
    let header = """
    :NANONIS_VERSION:
    2
    \(scanTypeSection)\(scanDirSection)\(zControllerSection)\(commentSection):SCAN_PIXELS:
    \(pixels)
    :DATA_INFO:
    Channel\tName\tUnit\tDirection
    \(rows.joined(separator: "\n"))
    :SCANIT_END:

    """

    var data = Data(header.utf8)
    data.append(contentsOf: [0x1a, 0x04])
    for sample in samples {
        let bits = sample.bitPattern
        data.append(UInt8((bits >> 24) & 0xff))
        data.append(UInt8((bits >> 16) & 0xff))
        data.append(UInt8((bits >> 8) & 0xff))
        data.append(UInt8(bits & 0xff))
    }
    data.append(trailingBytes)
    try data.write(to: url)
    return url
}

private func capturedParserError<T>(
    _ operation: () throws -> T
) -> SXMParserError? {
    do {
        _ = try operation()
        return nil
    } catch let error as SXMParserError {
        return error
    } catch {
        return nil
    }
}

@Test
func pixelDimensionBoundariesAreValidatedWithoutAllocatingMatrices() throws {
    let validPixels = ["1 1", "16384 1", "16384 4096"]
    for pixels in validPixels {
        let url = try makeSXMFixture(pixels: pixels)
        defer { try? FileManager.default.removeItem(at: url) }
        let metadata = try SXMParser().loadMetadata(url)
        #expect(metadata.pixels.width >= 1)
        #expect(metadata.pixels.height >= 1)
    }

    let tooWide = try makeSXMFixture(pixels: "16385 1")
    defer { try? FileManager.default.removeItem(at: tooWide) }
    #expect(
        capturedParserError { try SXMParser().loadMetadata(tooWide) }
            == .pixelDimensionsOutOfRange(
                tooWide,
                width: 16_385,
                height: 1,
                maximumDimension: 16_384
            )
    )

    let tooMany = try makeSXMFixture(pixels: "16384 4097")
    defer { try? FileManager.default.removeItem(at: tooMany) }
    #expect(
        capturedParserError { try SXMParser().loadMetadata(tooMany) }
            == .pixelCountExceedsLimit(
                tooMany,
                count: 67_125_248,
                maximumCount: 67_108_864
            )
    )
}

@Test
func nonIntegerAndOutOfRangePixelTokensAreRejected() throws {
    for pixels in ["0 1", "-1 1"] {
        let url = try makeSXMFixture(pixels: pixels)
        defer { try? FileManager.default.removeItem(at: url) }
        let error = capturedParserError { try SXMParser().loadMetadata(url) }
        guard case .pixelDimensionsOutOfRange = error else {
            Issue.record("Expected out-of-range dimensions for \(pixels)")
            continue
        }
    }

    for pixels in ["1.5 2", "1e3 2", "NaN 2", "999999999999999999999999 2"] {
        let url = try makeSXMFixture(pixels: pixels)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(
            capturedParserError { try SXMParser().loadMetadata(url) }
                == .invalidPixels(url, rawValue: pixels)
        )
    }

    let overflowValue = "\(Int.max) 2"
    let overflow = try makeSXMFixture(pixels: overflowValue)
    defer { try? FileManager.default.removeItem(at: overflow) }
    #expect(
        capturedParserError { try SXMParser().loadMetadata(overflow) }
            == .pixelCountOverflow(
                overflow,
                width: Int.max,
                height: 2
            )
    )
}

@Test
func onlyExplicitFloatMSBFirstStorageIsAccepted() throws {
    let normalized = try makeSXMFixture(scanType: "  float   msbfirst  ")
    defer { try? FileManager.default.removeItem(at: normalized) }
    _ = try SXMParser().loadMetadata(normalized)

    let missing = try makeSXMFixture(scanType: nil)
    defer { try? FileManager.default.removeItem(at: missing) }
    #expect(
        capturedParserError { try SXMParser().loadMetadata(missing) }
            == .missingScanType(missing)
    )

    for value in ["FLOAT LSBFIRST", "DOUBLE MSBFIRST", "FLOAT MSBFIRST EXTRA"] {
        let url = try makeSXMFixture(scanType: value)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(
            capturedParserError { try SXMParser().loadMetadata(url) }
                == .unsupportedScanType(url, rawValue: value)
        )
    }
}

@Test
func matrixPayloadLengthIsCheckedBeforeDecoding() throws {
    let short = try makeSXMFixture(
        samples: [1, 2, 3],
        trailingBytes: Data([0, 0, 0])
    )
    defer { try? FileManager.default.removeItem(at: short) }
    let shortMetadata = try SXMParser().loadMetadata(short)
    #expect(
        capturedParserError { try SXMParser().loadFullFile(shortMetadata) }
            == .shortData(short, expectedBytes: 16, availableBytes: 15)
    )

    let shortBoth = try makeSXMFixture(
        direction: "both",
        samples: [1, 2, 3, 4]
    )
    defer { try? FileManager.default.removeItem(at: shortBoth) }
    let bothMetadata = try SXMParser().loadMetadata(shortBoth)
    #expect(
        capturedParserError { try SXMParser().loadFullFile(bothMetadata) }
            == .shortData(shortBoth, expectedBytes: 32, availableBytes: 16)
    )
}

@Test
func msbPayloadIsDecodedExactlyAndAllowsTrailingBytes() throws {
    let samples: [Float] = [1, -2.5, 0.25, 8]
    let url = try makeSXMFixture(
        samples: samples,
        trailingBytes: Data([0xff])
    )
    defer { try? FileManager.default.removeItem(at: url) }

    let metadata = try SXMParser().loadMetadata(url)
    let full = try SXMParser().loadFullFile(metadata)
    let matrix = try #require(
        full.matrices[MatrixKey(channel: "Z", direction: .fwd)]
    )

    #expect(matrix.values == samples)
}

@Test
func singleMatrixLoadUsesExactChannelOffsetsAndFlipsBackwardRows() throws {
    let url = try makeSXMFixture(
        samples: [
            1, 2, 3, 4,
            10, 11, 12, 13,
            20, 21, 22, 23,
        ],
        channelRows: [
            "0\tZ\tm\tboth",
            "1\tCurrent\tA\tforward",
        ]
    )
    defer { try? FileManager.default.removeItem(at: url) }

    let parser = SXMParser()
    let metadata = try parser.loadMetadata(url)

    let forward = try parser.loadMatrix(
        metadata,
        key: MatrixKey(channel: "Z", direction: .fwd)
    )
    let backward = try parser.loadMatrix(
        metadata,
        key: MatrixKey(channel: "Z", direction: .bwd)
    )
    let laterChannel = try parser.loadMatrix(
        metadata,
        key: MatrixKey(channel: "Current", direction: .fwd)
    )

    #expect(forward.values == [1, 2, 3, 4])
    #expect(backward.values == [11, 10, 13, 12])
    #expect(laterChannel.values == [20, 21, 22, 23])
}

@Test
func singleMatrixLoadValidatesWholePayloadAndRequestedKey() throws {
    let short = try makeSXMFixture(
        direction: "both",
        samples: [1, 2, 3, 4]
    )
    defer { try? FileManager.default.removeItem(at: short) }
    let parser = SXMParser()
    let metadata = try parser.loadMetadata(short)

    #expect(
        capturedParserError {
            try parser.loadMatrix(
                metadata,
                key: MatrixKey(channel: "Z", direction: .fwd)
            )
        } == .shortData(short, expectedBytes: 32, availableBytes: 16)
    )

    let complete = try makeSXMFixture(samples: [1, 2, 3, 4])
    defer { try? FileManager.default.removeItem(at: complete) }
    let completeMetadata = try parser.loadMetadata(complete)
    #expect(
        capturedParserError {
            try parser.loadMatrix(
                completeMetadata,
                key: MatrixKey(channel: "Missing", direction: .fwd)
            )
        } == .matrixNotFound(
            complete,
            channel: "Missing",
            direction: .fwd
        )
    )
}

@Test
func fullLoadRevalidatesHeaderAndRejectsExternalReplacement() throws {
    let url = try makeSXMFixture(
        pixels: "1 1",
        samples: [1]
    )
    defer { try? FileManager.default.removeItem(at: url) }
    let metadata = try SXMParser().loadMetadata(url)

    let replacement = try makeSXMFixture(
        pixels: "1 1",
        scanType: "FLOAT LSBFIRST",
        samples: [1]
    )
    defer { try? FileManager.default.removeItem(at: replacement) }
    try Data(contentsOf: replacement).write(to: url, options: .atomic)

    #expect(
        capturedParserError { try SXMParser().loadFullFile(metadata) }
            == .unsupportedScanType(url, rawValue: "FLOAT LSBFIRST")
    )
}

@Test
func singleMatrixLoadRevalidatesHeaderAndHonorsPreCancellation() async throws {
    let url = try makeSXMFixture(
        pixels: "1 1",
        samples: [1]
    )
    defer { try? FileManager.default.removeItem(at: url) }
    let parser = SXMParser()
    let metadata = try parser.loadMetadata(url)

    let replacement = try makeSXMFixture(
        pixels: "1 1",
        scanType: "FLOAT LSBFIRST",
        samples: [1]
    )
    defer { try? FileManager.default.removeItem(at: replacement) }
    try Data(contentsOf: replacement).write(to: url, options: .atomic)

    #expect(
        capturedParserError {
            try parser.loadMatrix(
                metadata,
                key: MatrixKey(channel: "Z", direction: .fwd)
            )
        } == .unsupportedScanType(url, rawValue: "FLOAT LSBFIRST")
    )

    let cancelledURL = try makeSXMFixture(samples: [1, 2, 3, 4])
    defer { try? FileManager.default.removeItem(at: cancelledURL) }
    let cancelledMetadata = try parser.loadMetadata(cancelledURL)
    let wasCancelled = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            _ = try parser.loadMatrix(
                cancelledMetadata,
                key: MatrixKey(channel: "Z", direction: .fwd)
            )
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }.value
    #expect(wasCancelled)
}

@Test
func fullLoadHonorsPreCancellation() async throws {
    let url = try makeSXMFixture(
        pixels: "2 2",
        samples: [1, 2, 3, 4]
    )
    defer { try? FileManager.default.removeItem(at: url) }
    let parser = SXMParser()
    let metadata = try parser.loadMetadata(url)

    let wasCancelled = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        do {
            _ = try parser.loadFullFile(metadata)
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }.value

    #expect(wasCancelled)
}

@Test
func duplicateChannelNamesAreRejected() throws {
    let url = try makeSXMFixture(
        channelRows: [
            "0\tZ\tm\tforward",
            "1\tZ\tm\tbackward",
        ]
    )
    defer { try? FileManager.default.removeItem(at: url) }

    #expect(
        capturedParserError { try SXMParser().loadMetadata(url) }
            == .duplicateChannel(url, name: "Z")
    )
}

@Test
func upwardScanDirectionFlipsRowsVerticallyToMatchDownwardPhysicalFrame() throws {
    let parser = SXMParser()
    let downURL = try makeSXMFixture(
        pixels: "2 2",
        scanDir: "down",
        samples: [1, 2, 3, 4, 5, 6, 7, 8],
        channelRows: ["0\tZ\tm\tboth"]
    )
    defer { try? FileManager.default.removeItem(at: downURL) }

    let upURL = try makeSXMFixture(
        pixels: "2 2",
        scanDir: "up",
        samples: [1, 2, 3, 4, 5, 6, 7, 8],
        channelRows: ["0\tZ\tm\tboth"]
    )
    defer { try? FileManager.default.removeItem(at: upURL) }

    let scanUpURL = try makeSXMFixture(
        pixels: "2 2",
        scanDir: "SCAN UP",
        samples: [1, 2, 3, 4],
        channelRows: ["0\tZ\tm\tforward"]
    )
    defer { try? FileManager.default.removeItem(at: scanUpURL) }

    let pickupURL = try makeSXMFixture(
        pixels: "2 2",
        scanDir: "pickup",
        samples: [1, 2, 3, 4],
        channelRows: ["0\tZ\tm\tforward"]
    )
    defer { try? FileManager.default.removeItem(at: pickupURL) }

    let downMeta = try parser.loadMetadata(downURL)
    let upMeta = try parser.loadMetadata(upURL)
    let scanUpMeta = try parser.loadMetadata(scanUpURL)
    let pickupMeta = try parser.loadMetadata(pickupURL)

    let downFull = try parser.loadFullFile(downMeta)
    let upFull = try parser.loadFullFile(upMeta)
    let fwdKey = MatrixKey(channel: "Z", direction: .fwd)
    let bwdKey = MatrixKey(channel: "Z", direction: .bwd)

    #expect(downFull.matrices[fwdKey]?.values == [1, 2, 3, 4])
    #expect(downFull.matrices[bwdKey]?.values == [6, 5, 8, 7])
    #expect(upFull.matrices[fwdKey]?.values == [3, 4, 1, 2])
    #expect(upFull.matrices[bwdKey]?.values == [8, 7, 6, 5])
    #expect(try parser.loadMatrix(upMeta, key: fwdKey).values == [3, 4, 1, 2])
    #expect(try parser.loadMatrix(upMeta, key: bwdKey).values == [8, 7, 6, 5])
    #expect(try parser.loadMatrix(scanUpMeta, key: fwdKey).values == [3, 4, 1, 2])
    #expect(try parser.loadMatrix(pickupMeta, key: fwdKey).values == [1, 2, 3, 4])
}

@Test
func headerMarkerSpanning64KBChunkBoundaryIsDetectedCleanly() throws {
    let chunkSize = 64 * 1024
    let suffix = """
    :SCAN_PIXELS:
    2 2
    :SCANIT_TYPE:
    FLOAT MSBFIRST
    :DATA_INFO:
    Channel\tName\tUnit\tDirection
    0\tZ\tm\tforward
    :SCANIT_END:

    """
    let prefix = ":NANONIS_VERSION:\n2\n:COMMENT:\n"
    let suffixBytes = Array(suffix.utf8)
    let prefixBytes = Array(prefix.utf8)
    // Reserve 1 byte for '\n' after the comment text so dataMarker starts at chunkSize - 1
    // (0x1a at byte 65535 of chunk 1, 0x04 at byte 65536 of chunk 2).
    let paddingCount = (chunkSize - 1) - prefixBytes.count - 1 - suffixBytes.count
    #expect(paddingCount > 0)

    var data = Data()
    data.append(contentsOf: prefixBytes)
    data.append(Data(repeating: UInt8(ascii: "A"), count: paddingCount))
    data.append(UInt8(ascii: "\n"))
    data.append(contentsOf: suffixBytes)
    #expect(data.count == chunkSize - 1)
    data.append(contentsOf: [0x1a, 0x04])

    let samples: [Float] = [1, -2.5, 0.25, 8]
    for sample in samples {
        let bits = sample.bitPattern
        data.append(UInt8((bits >> 24) & 0xff))
        data.append(UInt8((bits >> 16) & 0xff))
        data.append(UInt8((bits >> 8) & 0xff))
        data.append(UInt8(bits & 0xff))
    }

    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("sxm-boundary-\(UUID().uuidString).sxm")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }

    let parser = SXMParser()
    let metadata = try parser.loadMetadata(url)
    #expect(metadata.pixels == (width: 2, height: 2))
    #expect(metadata.header["COMMENT"]?.count == paddingCount)

    let full = try parser.loadFullFile(metadata)
    let matrix = try #require(full.matrices[MatrixKey(channel: "Z", direction: .fwd)])
    #expect(matrix.values == samples)
}

@Test
func utf8HeaderCommentsDecodeAccuratelyWithLatin1Fallback() throws {
    let comment = "Gap 200 µV, step 1.5 Å, café"
    let utf8URL = try makeSXMFixture(comment: comment, samples: [1, 2, 3, 4])
    defer { try? FileManager.default.removeItem(at: utf8URL) }

    let utf8Meta = try SXMParser().loadMetadata(utf8URL)
    #expect(utf8Meta.header["COMMENT"] == comment)

    // Construct an invalid UTF-8 header byte sequence (raw ISO-Latin1 µ = 0xB5, Å = 0xC5)
    // to confirm fallback to ISO-Latin1 when UTF-8 decoding fails.
    var latin1Data = Data(":NANONIS_VERSION:\n2\n:SCANIT_TYPE:\nFLOAT MSBFIRST\n:SCAN_PIXELS:\n1 1\n:COMMENT:\n".utf8)
    latin1Data.append(contentsOf: [0xB5, 0x20, 0xC5])
    latin1Data.append(Data("\n:DATA_INFO:\nChannel\tName\tUnit\tDirection\n0\tZ\tm\tforward\n:SCANIT_END:\n".utf8))
    latin1Data.append(contentsOf: [0x1a, 0x04])
    let latin1URL = FileManager.default.temporaryDirectory
        .appendingPathComponent("sxm-latin1-\(UUID().uuidString).sxm")
    try latin1Data.write(to: latin1URL)
    defer { try? FileManager.default.removeItem(at: latin1URL) }

    let latin1Meta = try SXMParser().loadMetadata(latin1URL)
    #expect(latin1Meta.header["COMMENT"] == "µ Å")
}

@Test
func zControllerTokenizationAvoidsControllerSubstringFalseMatches() throws {
    let parser = SXMParser()

    let ambiguousControllerURL = try makeSXMFixture(zController: "Z-Controller\nSetpoint: 1.0e-9 A")
    defer { try? FileManager.default.removeItem(at: ambiguousControllerURL) }
    #expect(try parser.loadMetadata(ambiguousControllerURL).zControllerOn == nil)

    let statusPrecedenceURL = try makeSXMFixture(
        zController: "Controller state: on\nController status: off"
    )
    defer { try? FileManager.default.removeItem(at: statusPrecedenceURL) }
    #expect(try parser.loadMetadata(statusPrecedenceURL).zControllerOn == false)

    let tabularOffURL = try makeSXMFixture(
        zController: "Name\ton/off\tSetpoint\nlog Current\tOFF\t1.0E-10"
    )
    defer { try? FileManager.default.removeItem(at: tabularOffURL) }
    #expect(try parser.loadMetadata(tabularOffURL).zControllerOn == false)

    let tokenTrueURL = try makeSXMFixture(zController: "Controller status: true")
    defer { try? FileManager.default.removeItem(at: tokenTrueURL) }
    #expect(try parser.loadMetadata(tokenTrueURL).zControllerOn == true)

    let tokenOneURL = try makeSXMFixture(zController: "Controller status: 1")
    defer { try? FileManager.default.removeItem(at: tokenOneURL) }
    #expect(try parser.loadMetadata(tokenOneURL).zControllerOn == true)
}

@Test
func chooseDefaultChannelUsesTopographyClassificationInsteadOfSubstringZ() {
    let piezo = SXMChannel(name: "Piezo", unit: "m", directions: [.fwd], kind: classifyChannel("Piezo"))
    let freq = SXMChannel(
        name: "Frequency Shift (Hz)",
        unit: "Hz",
        directions: [.fwd],
        kind: classifyChannel("Frequency Shift (Hz)")
    )
    let topo = SXMChannel(name: "Z (m)", unit: "m", directions: [.fwd], kind: classifyChannel("Z (m)"))

    // "Piezo" contains "z" as a substring, so it must NOT be picked as topography.
    #expect(chooseDefaultChannel([piezo, freq], zControllerOn: true) == "Frequency Shift (Hz)")
    #expect(chooseDefaultChannel([piezo, topo], zControllerOn: true) == "Z (m)")
    #expect(chooseDefaultChannel([topo, freq], zControllerOn: false) == "Frequency Shift (Hz)")
}

@Test
func posixDateParserSupportsExplicitWallClockTimeZone() throws {
    let utc = try #require(TimeZone(secondsFromGMT: 0))
    let plusOne = try #require(TimeZone(secondsFromGMT: 3_600))
    let utcParser = POSIXDateParser(formats: ["yyyy-MM-dd HH:mm:ss"], timeZone: utc)
    let plusOneParser = POSIXDateParser(formats: ["yyyy-MM-dd HH:mm:ss"], timeZone: plusOne)

    let utcDate = try #require(utcParser.date(from: "2026-11-29 12:00:00"))
    let plusOneDate = try #require(plusOneParser.date(from: "2026-11-29 12:00:00"))
    #expect(utcDate.timeIntervalSince(plusOneDate) == 3_600)
}

@Test
func validateCompletenessDetectsHalfWrittenAndValidFilesWithoutDecodingMatrices() throws {
    let parser = SXMParser()
    let validURL = try makeSXMFixture(
        pixels: "2 2",
        direction: "both",
        samples: [1, 2, 3, 4, 5, 6, 7, 8]
    )
    defer { try? FileManager.default.removeItem(at: validURL) }
    try parser.validateCompleteness(validURL)

    let completeData = try Data(contentsOf: validURL)
    let truncatedURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("sxm-half-written-\(UUID().uuidString).sxm")
    try completeData.dropLast(1).write(to: truncatedURL)
    defer { try? FileManager.default.removeItem(at: truncatedURL) }

    #expect(
        capturedParserError { try parser.validateCompleteness(truncatedURL) }
            == .shortData(truncatedURL, expectedBytes: 32, availableBytes: 31)
    )
}

@Test
func multiChunkMatrixDecodeMatchesRowAndColumnFlipsAcrossAllOrientations() throws {
    let width = 300
    let height = 300
    let total = width * height // 360,000 bytes > 256 KiB pread chunk buffer
    let rawSamples = (0..<total).map { Float($0) * 0.25 }

    for scanDir in ["down", "up"] {
        let url = try makeSXMFixture(
            pixels: "\(width) \(height)",
            scanDir: scanDir,
            samples: rawSamples + rawSamples,
            channelRows: ["0\tZ\tm\tboth"]
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let parser = SXMParser()
        try parser.validateCompleteness(url)
        let metadata = try parser.loadMetadata(url)
        let flipV = (scanDir == "up")

        for (direction, flipH) in [(ScanDirection.fwd, false), (ScanDirection.bwd, true)] {
            let matrix = try parser.loadMatrix(
                metadata,
                key: MatrixKey(channel: "Z", direction: direction)
            )
            #expect(matrix.width == width)
            #expect(matrix.height == height)
            #expect(matrix.values.count == total)

            for y in [0, 1, height / 2, height - 2, height - 1] {
                for x in [0, 1, width / 2, width - 2, width - 1] {
                    let srcRow = flipV ? (height - 1 - y) : y
                    let srcCol = flipH ? (width - 1 - x) : x
                    let expected = rawSamples[srcRow * width + srcCol]
                    #expect(matrix[x, y] == expected)
                }
            }
        }
    }
}
