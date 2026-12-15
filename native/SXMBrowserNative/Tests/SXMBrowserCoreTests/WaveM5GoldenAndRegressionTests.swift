import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SXMBrowserCore

private enum WaveM5CoreFixtures {
    static func resolveExamplesDirectory(filePath: String = #filePath) -> URL? {
        let fm = FileManager.default
        if let override = ProcessInfo.processInfo.environment["SXM_BROWSER_EXAMPLES_DIR"],
           !override.isEmpty {
            let candidate = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
            if isValidExamplesDirectory(candidate, fileManager: fm) {
                return candidate
            }
        }

        var cursor = URL(fileURLWithPath: filePath).deletingLastPathComponent()
        while cursor.path != "/" {
            let directExamples = cursor.appendingPathComponent("examples", isDirectory: true)
            if isValidExamplesDirectory(directExamples, fileManager: fm) {
                return directExamples
            }

            let dotGitURL = cursor.appendingPathComponent(".git", isDirectory: false)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGitURL.path, isDirectory: &isDir),
               !isDir.boolValue,
               let pointerText = try? String(contentsOf: dotGitURL, encoding: .utf8),
               let mainRepoURL = mainRepositoryRoot(fromWorktreeGitPointer: pointerText, worktreeRoot: cursor) {
                let mainExamples = mainRepoURL.appendingPathComponent("examples", isDirectory: true)
                if isValidExamplesDirectory(mainExamples, fileManager: fm) {
                    return mainExamples
                }
            }

            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path { break }
            cursor = parent
        }
        return nil
    }

    private static func isValidExamplesDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isGraphDir: ObjCBool = false
        let graphURL = url.appendingPathComponent("example-graph", isDirectory: true)
        return fileManager.fileExists(atPath: graphURL.path, isDirectory: &isGraphDir)
            && isGraphDir.boolValue
            && fileManager.isReadableFile(atPath: graphURL.path)
    }

    private static func mainRepositoryRoot(
        fromWorktreeGitPointer text: String,
        worktreeRoot: URL
    ) -> URL? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("gitdir:") else { continue }
            let rawTarget = trimmed.dropFirst("gitdir:".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedGitDir: URL
            if rawTarget.hasPrefix("/") {
                resolvedGitDir = URL(fileURLWithPath: rawTarget, isDirectory: true).standardizedFileURL
            } else {
                resolvedGitDir = worktreeRoot
                    .appendingPathComponent(rawTarget, isDirectory: true)
                    .standardizedFileURL
            }
            if let range = resolvedGitDir.path.range(of: "/.git/worktrees/") {
                let repoPath = String(resolvedGitDir.path[..<range.lowerBound])
                return URL(fileURLWithPath: repoPath, isDirectory: true)
            }
        }
        return nil
    }

    static func makeTempSXM(
        pixels: String,
        scanType: String? = "FLOAT MSBFIRST",
        scanDir: String = "down",
        comment: String? = nil,
        channelRows: [String] = ["0\tZ\tm\tforward"],
        samples: [Float] = [],
        includeMarker: Bool = true
    ) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("wavem5-core-\(UUID().uuidString).sxm")
        let scanTypeSection = scanType.map { ":SCANIT_TYPE:\n\($0)\n" } ?? ""
        let commentSection = comment.map { ":COMMENT:\n\($0)\n" } ?? ""
        let header = """
        :NANONIS_VERSION:
        2
        \(scanTypeSection):SCAN_DIR:
        \(scanDir)
        \(commentSection):SCAN_PIXELS:
        \(pixels)
        :DATA_INFO:
        Channel\tName\tUnit\tDirection
        \(channelRows.joined(separator: "\n"))
        :SCANIT_END:

        """
        var data = Data(header.utf8)
        if includeMarker {
            data.append(contentsOf: [0x1a, 0x04])
        }
        for sample in samples {
            let bits = sample.bitPattern
            data.append(UInt8((bits >> 24) & 0xff))
            data.append(UInt8((bits >> 16) & 0xff))
            data.append(UInt8((bits >> 8) & 0xff))
            data.append(UInt8(bits & 0xff))
        }
        try data.write(to: url)
        return url
    }
}

private func decodeSRGBPixels(from image: CGImage) throws -> [UInt8] {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let ok = bytes.withUnsafeMutableBytes { rawBuffer -> Bool in
        guard let context = CGContext(
            data: rawBuffer.baseAddress,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return false
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return true
    }
    #expect(ok)
    return bytes
}

// MARK: - Real examples/ Golden Fixtures (Core)

@Test
func realExamplesGraphSXMGoldenFixturesValidateHeadersDirectionsChannelsAndRender() throws {
    guard let examplesDir = WaveM5CoreFixtures.resolveExamplesDirectory() else {
        print("GoldenExamples Core SXM skipped: examples/ absent on disk.")
        return
    }
    let graphDir = examplesDir.appendingPathComponent("example-graph", isDirectory: true)
    print("GoldenExamples Core SXM running against \(graphDir.path)")

    let parser = SXMParser()
    let report = try parser.scanFolder(graphDir)
    #expect(report.issues.isEmpty)
    #expect(report.items.count == 6)

    let expectedDims: [String: (w: Int, h: Int, zCtrlOn: Bool, defaultCh: String)] = [
        "Au1110145.sxm": (112, 112, false, "OC_M1_Freq._Shift"),
        "Au1110191.sxm": (112, 112, false, "OC_M1_Freq._Shift"),
        "Au1110363.sxm": (112, 112, false, "OC_M1_Freq._Shift"),
        "Au1110365.sxm": (512, 512, true, "Z"),
        "Au1110410.sxm": (112, 112, false, "OC_M1_Freq._Shift"),
        "Au1110419.sxm": (112, 112, false, "OC_M1_Freq._Shift"),
    ]
    #expect(Set(report.items.map(\.filename)) == Set(expectedDims.keys))

    let expectedChannelNames = [
        "Z",
        "Current",
        "OC_D1_Amplitude",
        "OC_M1_Freq._Shift",
        "OC_M1_Excitation",
    ]

    for item in report.items {
        let expected = try #require(expectedDims[item.filename])
        #expect(item.pixels.width == expected.w)
        #expect(item.pixels.height == expected.h)
        #expect(item.scanDir == "down")
        #expect(!isUpwardScanDirection(item.scanDir))
        #expect(item.zControllerOn == expected.zCtrlOn)
        #expect(item.defaultChannel == expected.defaultCh)
        #expect(item.channels.map(\.name) == expectedChannelNames)
        #expect(item.channels.allSatisfy { $0.directions == [.fwd, .bwd] })
        #expect(item.recordedTime != nil)
        #expect(item.scanRange != nil)
        #expect(item.scanOffset != nil)
        #expect(item.scanAngle != nil)

        try parser.validateCompleteness(item.path)

        let defaultChannel = try #require(item.defaultChannel)
        let defaultMatrix = try parser.loadMatrix(
            item,
            key: MatrixKey(channel: defaultChannel, direction: .fwd)
        )
        #expect(defaultMatrix.width == expected.w)
        #expect(defaultMatrix.height == expected.h)
        #expect(defaultMatrix.values.count == expected.w * expected.h)

        let processing = defaultProcessing(for: defaultChannel)
        let palette = defaultPalette(for: defaultChannel)
        let rendered = try SXMRenderer.renderImage(
            matrix: defaultMatrix,
            options: RenderOptions(
                channel: defaultChannel,
                direction: .fwd,
                processing: processing,
                palette: palette
            )
        )
        #expect(rendered.width == expected.w)
        #expect(rendered.height == expected.h)
        #expect(rendered.colorSpace?.name == CGColorSpace.sRGB)

        let png = try SXMRenderer.pngData(
            matrix: defaultMatrix,
            options: RenderOptions(
                channel: defaultChannel,
                direction: .fwd,
                processing: processing,
                palette: palette
            )
        )
        #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        // Verify FrequencyShift channel loads and yields finite bounds across both scan directions.
        for direction in [ScanDirection.fwd, .bwd] {
            let freqMatrix = try parser.loadMatrix(
                item,
                key: MatrixKey(channel: "OC_M1_Freq._Shift", direction: direction)
            )
            let bounds = try #require(SXMRenderer.fastMinMax(freqMatrix))
            #expect(bounds.vmin.isFinite && bounds.vmax.isFinite)
            #expect(bounds.vmin < bounds.vmax)
        }
    }
}

@Test
func realExamplesRootSXMGoldenFixturesValidateAndRender() throws {
    guard let examplesDir = WaveM5CoreFixtures.resolveExamplesDirectory() else {
        print("GoldenExamples Root SXM skipped: examples/ absent on disk.")
        return
    }
    print("GoldenExamples Root SXM running against \(examplesDir.path)")

    let parser = SXMParser()
    let expectedRootFiles: [(name: String, w: Int, h: Int, zCtrlOn: Bool, defaultCh: String)] = [
        ("Au1110164.sxm", 512, 512, true, "Z"),
        ("Au1110185.sxm", 112, 112, false, "OC_M1_Freq._Shift"),
        ("Au1110188.sxm", 112, 112, false, "OC_M1_Freq._Shift"),
    ]

    for spec in expectedRootFiles {
        let url = examplesDir.appendingPathComponent(spec.name)
        try parser.validateCompleteness(url)
        let meta = try parser.loadMetadata(url)
        #expect(meta.filename == spec.name)
        #expect(meta.pixels.width == spec.w)
        #expect(meta.pixels.height == spec.h)
        #expect(meta.scanDir == "down")
        #expect(meta.zControllerOn == spec.zCtrlOn)
        #expect(meta.defaultChannel == spec.defaultCh)
        #expect(meta.channels.count == 5)

        let defaultMatrix = try parser.loadMatrix(
            meta,
            key: MatrixKey(channel: spec.defaultCh, direction: .fwd)
        )
        let image = try SXMRenderer.renderImage(
            matrix: defaultMatrix,
            options: RenderOptions(
                channel: spec.defaultCh,
                direction: .fwd,
                processing: defaultProcessing(for: spec.defaultCh),
                palette: defaultPalette(for: spec.defaultCh)
            )
        )
        #expect(image.width == spec.w)
        #expect(image.height == spec.h)

        let defaultBounds = try #require(SXMRenderer.fastMinMax(defaultMatrix))
        #expect(defaultBounds.vmin.isFinite && defaultBounds.vmax.isFinite)
        #expect(defaultBounds.vmin < defaultBounds.vmax)

        let freqMatrix = try parser.loadMatrix(
            meta,
            key: MatrixKey(channel: "OC_M1_Freq._Shift", direction: .fwd)
        )
        let bounds = try #require(SXMRenderer.fastMinMax(freqMatrix))
        #expect(bounds.vmin.isFinite && bounds.vmax.isFinite)
        if !spec.zCtrlOn {
            #expect(bounds.vmin < bounds.vmax)
        } else {
            #expect(bounds.vmin <= bounds.vmax)
        }
    }
}

@Test
func realExamplesGraphDATGoldenFixturesParseColumnsAndHydrateLazily() async throws {
    guard let examplesDir = WaveM5CoreFixtures.resolveExamplesDirectory() else {
        print("GoldenExamples DAT skipped: examples/ absent on disk.")
        return
    }
    let graphDir = examplesDir.appendingPathComponent("example-graph", isDirectory: true)
    let parser = SpectroscopyParser()

    let eagerReport = try parser.scanFolder(graphDir)
    #expect(eagerReport.issues.isEmpty)
    #expect(eagerReport.items.count == 18)

    let headerReport = try await parser.scanFolderHeaders(graphDir, maxConcurrency: 6)
    #expect(headerReport.issues.isEmpty)
    #expect(headerReport.items.count == 18)
    #expect(headerReport.items.map(\.filename) == eagerReport.items.map(\.filename))

    for (eager, headerOnly) in zip(eagerReport.items, headerReport.items) {
        #expect(!headerOnly.curve.isDataLoaded)
        #expect(headerOnly.curve.columns == eager.curve.columns)
        #expect(headerOnly.curve.columns.count == 11 || headerOnly.curve.columns.count == 6)
        #expect(headerOnly.position != nil)

        #expect(eager.curve.isDataLoaded)
        #expect(eager.curve.x.count >= 2)
        #expect(eager.curve.y.count == eager.curve.x.count)
        #expect(eager.curve.x.allSatisfy { $0.isFinite })
        #expect(eager.curve.y.allSatisfy { $0.isFinite })

        if eager.filename.contains("Bias-Spectroscopy") {
            #expect(eager.kind == .bias)
            #expect(eager.xLabel == "Bias calc (V)")
        } else {
            #expect(eager.kind == .z)
            #expect(eager.xLabel == "Z rel (m)")
        }

        let hydrated = try parser.loadCurveData(for: headerOnly)
        #expect(hydrated.isDataLoaded)
        #expect(hydrated.id == headerOnly.curve.id)
        #expect(hydrated.columns == eager.curve.columns)
        #expect(hydrated.x == eager.curve.x)
        #expect(hydrated.y == eager.curve.y)
    }
}

// MARK: - Edge-case Parsing, 64 KiB + UTF-8, Empty / Truncated / All-NaN & Pixel Rendering

@Test
func chunkBoundary64KiBWithMultibyteUTF8CommentAndUpwardBwdMatrixDecodeAccurately() throws {
    let chunkSize = 64 * 1024
    let utf8Comment = "Tip Δf 150 µV, step 2.5 Å — 原子台阶"
    let prefix = ":NANONIS_VERSION:\n2\n:SCAN_DIR:\nup\n:COMMENT:\n\(utf8Comment)\n"
    let suffix = """
    :SCAN_PIXELS:
    2 2
    :SCANIT_TYPE:
    FLOAT MSBFIRST
    :DATA_INFO:
    Channel\tName\tUnit\tDirection
    0\tZ\tm\tboth
    :SCANIT_END:

    """
    let prefixBytes = Array(prefix.utf8)
    let suffixBytes = Array(suffix.utf8)
    // Reserve 1 byte for '\n' separating comment padding from `:SCAN_PIXELS:`.
    let paddingCount = (chunkSize - 1) - prefixBytes.count - 1 - suffixBytes.count
    #expect(paddingCount > 0)

    var data = Data()
    data.append(contentsOf: prefixBytes)
    data.append(Data(repeating: UInt8(ascii: "x"), count: paddingCount))
    data.append(UInt8(ascii: "\n"))
    data.append(contentsOf: suffixBytes)
    #expect(data.count == chunkSize - 1)
    // Marker straddles byte 65,535 (chunk 1) and byte 65,536 (chunk 2).
    data.append(contentsOf: [0x1a, 0x04])

    let samples: [Float] = [
        1, 2, 3, 4,
        10, 20, 30, 40,
    ]
    for sample in samples {
        let bits = sample.bitPattern
        data.append(UInt8((bits >> 24) & 0xff))
        data.append(UInt8((bits >> 16) & 0xff))
        data.append(UInt8((bits >> 8) & 0xff))
        data.append(UInt8(bits & 0xff))
    }

    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("wavem5-64k-utf8-\(UUID().uuidString).sxm")
    try data.write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }

    let parser = SXMParser()
    try parser.validateCompleteness(url)
    let metadata = try parser.loadMetadata(url)
    let decodedComment = try #require(metadata.header["COMMENT"])
    #expect(decodedComment.hasPrefix(utf8Comment))
    #expect(decodedComment.count == utf8Comment.count + 1 + paddingCount)
    #expect(metadata.scanDir == "up")

    let fwd = try parser.loadMatrix(metadata, key: MatrixKey(channel: "Z", direction: .fwd))
    let bwd = try parser.loadMatrix(metadata, key: MatrixKey(channel: "Z", direction: .bwd))
    #expect(fwd.values == [3, 4, 1, 2])
    #expect(bwd.values == [40, 30, 20, 10])
}

@Test
func emptyZeroPixelAndTruncatedFilesAreRejectedExplicitly() throws {
    let parser = SXMParser()

    // 1. Empty 0-byte file -> markerNotFound.
    let emptyURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("wavem5-empty-\(UUID().uuidString).sxm")
    try Data().write(to: emptyURL)
    defer { try? FileManager.default.removeItem(at: emptyURL) }
    #expect(throws: SXMParserError.markerNotFound(emptyURL)) {
        _ = try parser.loadMetadata(emptyURL)
    }

    // 2. Truncated header missing [0x1a, 0x04] -> markerNotFound.
    let noMarkerURL = try WaveM5CoreFixtures.makeTempSXM(
        pixels: "2 2",
        samples: [],
        includeMarker: false
    )
    defer { try? FileManager.default.removeItem(at: noMarkerURL) }
    #expect(throws: SXMParserError.markerNotFound(noMarkerURL)) {
        _ = try parser.loadMetadata(noMarkerURL)
    }

    // 3. Zero-pixel "0 0" -> pixelDimensionsOutOfRange.
    let zeroPixelsURL = try WaveM5CoreFixtures.makeTempSXM(pixels: "0 0")
    defer { try? FileManager.default.removeItem(at: zeroPixelsURL) }
    #expect(
        throws: SXMParserError.pixelDimensionsOutOfRange(
            zeroPixelsURL,
            width: 0,
            height: 0,
            maximumDimension: SXMParser.maximumPixelDimension
        )
    ) {
        _ = try parser.loadMetadata(zeroPixelsURL)
    }

    // 4. Header + marker with 0 payload bytes -> shortData(..., availableBytes: 0).
    let zeroPayloadURL = try WaveM5CoreFixtures.makeTempSXM(pixels: "2 2", samples: [])
    defer { try? FileManager.default.removeItem(at: zeroPayloadURL) }
    let meta = try parser.loadMetadata(zeroPayloadURL)
    #expect(throws: SXMParserError.shortData(zeroPayloadURL, expectedBytes: 16, availableBytes: 0)) {
        try parser.validateCompleteness(zeroPayloadURL)
    }
    #expect(throws: SXMParserError.shortData(zeroPayloadURL, expectedBytes: 16, availableBytes: 0)) {
        _ = try parser.loadMatrix(meta, key: MatrixKey(channel: "Z", direction: .fwd))
    }
}

@Test
func allNaNAndEmptyMatricesHandleStatisticsScaleProcessingAndColorizeWithoutNaNPropagation() throws {
    let allNonFinite = Matrix(width: 2, height: 2, values: [.nan, .infinity, -.infinity, .nan])

    #expect(SXMRenderer.fastMinMax(allNonFinite) == nil)
    #expect(SXMRenderer.statistics(allNonFinite) == nil)
    #expect(SXMRenderer.histogram(allNonFinite) == nil)
    #expect(SXMRenderer.automaticScale(allNonFinite) == nil)

    for mode in ProcessingMode.allCases {
        let processed = SXMRenderer.processedMatrix(allNonFinite, processing: mode)
        #expect(processed.width == 2 && processed.height == 2)
        #expect(processed.values.count == 4)
        #expect(processed.values.allSatisfy { !$0.isFinite })
    }

    // Transparent missing values -> every pixel [0, 0, 0, 0].
    let transparentBytes = SXMRenderer.colorize(
        matrix: allNonFinite,
        palette: .coolwarm,
        vmin: nil,
        vmax: nil,
        invert: false,
        transparentMissingValues: true
    )
    #expect(transparentBytes == [UInt8](repeating: 0, count: 16))

    // Opaque missing values -> deterministic matte lut[0] pixel across both auto & constant spans.
    let opaqueCoolwarm = SXMRenderer.colorize(
        matrix: allNonFinite,
        palette: .coolwarm,
        vmin: nil,
        vmax: nil,
        invert: false,
        transparentMissingValues: false
    )
    let opaqueDegenerateSpan = SXMRenderer.colorize(
        matrix: allNonFinite,
        palette: .coolwarm,
        vmin: 5,
        vmax: 5,
        invert: false,
        transparentMissingValues: false
    )
    let expectedMatte: [UInt8] = [59, 76, 192, 255]
    for pixelIndex in 0..<4 {
        let slice = Array(opaqueCoolwarm[(pixelIndex * 4)..<(pixelIndex * 4 + 4)])
        let degenerateSlice = Array(opaqueDegenerateSpan[(pixelIndex * 4)..<(pixelIndex * 4 + 4)])
        #expect(slice == expectedMatte)
        #expect(degenerateSlice == expectedMatte)
    }

    // renderImage also renders safely without crashing or NaN leaks.
    let transparentCG = try SXMRenderer.renderImage(
        matrix: allNonFinite,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .coolwarm,
            transparentMissingValues: true
        )
    )
    let opaqueCG = try SXMRenderer.renderImage(
        matrix: allNonFinite,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .raw,
            palette: .coolwarm,
            transparentMissingValues: false
        )
    )
    #expect(try decodeSRGBPixels(from: transparentCG) == [UInt8](repeating: 0, count: 16))
    let decodedOpaque = try decodeSRGBPixels(from: opaqueCG)
    #expect(Array(decodedOpaque[0..<4]) == expectedMatte)

    // Empty 0x0 matrix returns [] from colorize and fails explicitly in renderImage.
    let emptyMatrix = Matrix(width: 0, height: 0, values: [])
    #expect(SXMRenderer.colorize(matrix: emptyMatrix, palette: .gray, vmin: nil, vmax: nil, invert: false).isEmpty)
    #expect(throws: SXMRenderError.imageCreationFailed) {
        _ = try SXMRenderer.renderImage(
            matrix: emptyMatrix,
            options: RenderOptions(channel: "Z", direction: .fwd, processing: .raw, palette: .gray)
        )
    }
}

@Test
func colorizePixelsAssertInvertMissingTransparencyAndOutputSizeDownsamplingAveraging() throws {
    // 1. Chromatic multi-stop palette pixel assertions for invert false vs true and NaN handling.
    // Coolwarm endpoints: 0 -> (59, 76, 192), 0.5 -> (221, 221, 221), 1.0 -> (180, 4, 38).
    let mixed = Matrix(width: 4, height: 1, values: [0.0, 0.5, .nan, 1.0])
    let normalOpaque = SXMRenderer.colorize(
        matrix: mixed,
        palette: .coolwarm,
        vmin: 0,
        vmax: 1,
        invert: false,
        transparentMissingValues: false
    )
    let invertedTransparent = SXMRenderer.colorize(
        matrix: mixed,
        palette: .coolwarm,
        vmin: 0,
        vmax: 1,
        invert: true,
        transparentMissingValues: true
    )

    // Normal opaque: pixel 0 = cool blue, pixel 1 = ~221 gray, pixel 2 (NaN) = opaque lut[0], pixel 3 = warm red.
    #expect(Array(normalOpaque[0..<4]) == [59, 76, 192, 255])
    #expect(abs(Int(normalOpaque[4]) - 221) <= 1)
    #expect(abs(Int(normalOpaque[5]) - 221) <= 1)
    #expect(abs(Int(normalOpaque[6]) - 221) <= 1)
    #expect(normalOpaque[7] == 255)
    #expect(Array(normalOpaque[8..<12]) == [59, 76, 192, 255])
    #expect(Array(normalOpaque[12..<16]) == [180, 4, 38, 255])

    // Inverted transparent: endpoints swap cleanly and NaN pixel is [0, 0, 0, 0].
    #expect(Array(invertedTransparent[0..<4]) == [180, 4, 38, 255])
    #expect(abs(Int(invertedTransparent[4]) - 221) <= 1)
    #expect(invertedTransparent[7] == 255)
    #expect(Array(invertedTransparent[8..<12]) == [0, 0, 0, 0])
    #expect(Array(invertedTransparent[12..<16]) == [59, 76, 192, 255])

    // Constant finite values + NaN: finite pixels use opaque midpoint (128,128,128,255); NaN pixel respects flag.
    let constantWithNaN = Matrix(width: 2, height: 1, values: [5.0, .nan])
    let constOpaque = SXMRenderer.colorize(
        matrix: constantWithNaN,
        palette: .gray,
        vmin: 5.0,
        vmax: 5.0,
        invert: false,
        transparentMissingValues: false
    )
    let constTransparent = SXMRenderer.colorize(
        matrix: constantWithNaN,
        palette: .gray,
        vmin: 5.0,
        vmax: 5.0,
        invert: false,
        transparentMissingValues: true
    )
    #expect(Array(constOpaque[0..<4]) == [128, 128, 128, 255])
    #expect(Array(constOpaque[4..<8]) == [0, 0, 0, 255])
    #expect(Array(constTransparent[0..<4]) == [128, 128, 128, 255])
    #expect(Array(constTransparent[4..<8]) == [0, 0, 0, 0])

    // 2. outputSize downsampling averages finite quadrant blocks cleanly (ignoring NaNs).
    var gridValues = [Float](repeating: 0, count: 16 * 16)
    for y in 0..<16 {
        for x in 0..<16 {
            switch (x < 8, y < 8) {
            case (true, true):
                gridValues[y * 16 + x] = 0
            case (false, true):
                gridValues[y * 16 + x] = 100
            case (true, false):
                // Half finite 50, half NaN -> block average must remain 50 (midpoint gray ~128).
                gridValues[y * 16 + x] = (x + y).isMultiple(of: 2) ? 50 : .nan
            case (false, false):
                // Alternating 25 and 75 -> block average must be 50 (midpoint gray ~128).
                gridValues[y * 16 + x] = (x + y).isMultiple(of: 2) ? 25 : 75
            }
        }
    }
    let downsampledCG = try SXMRenderer.renderImage(
        matrix: Matrix(width: 16, height: 16, values: gridValues),
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .raw,
            palette: .gray,
            vmin: 0,
            vmax: 100,
            outputSize: 4
        )
    )
    #expect(downsampledCG.width == 4)
    #expect(downsampledCG.height == 4)
    let pixels = try decodeSRGBPixels(from: downsampledCG)

    func pixelR(x: Int, y: Int) -> Int {
        Int(pixels[(y * 4 + x) * 4])
    }
    func pixelA(x: Int, y: Int) -> Int {
        Int(pixels[(y * 4 + x) * 4 + 3])
    }

    #expect(pixelR(x: 0, y: 0) <= 2 && pixelA(x: 0, y: 0) == 255)
    #expect(pixelR(x: 3, y: 0) >= 253 && pixelA(x: 3, y: 0) == 255)
    #expect(abs(pixelR(x: 0, y: 3) - 128) <= 3 && pixelA(x: 0, y: 3) == 255)
    #expect(abs(pixelR(x: 3, y: 3) - 128) <= 3 && pixelA(x: 3, y: 3) == 255)
}

@Test
func datAuxColumnNaNPreservesPrimaryCurveAndFiltersNonFinitePointsForGrouping() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("wavem5-dat-auxnan-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let datURL = dir.appendingPathComponent("aux_nan_curve.dat")
    let text = """
    Experiment\tBias Spectroscopy
    [DATA]
    Bias (V)\tCurrent (A)\tAux LockIn (V)
    -1.0\t-2.0e-11\tNaN
    -0.5\t-1.0e-11\t1.5
    0.0\t0.0\t-Inf
    0.5\t1.0e-11\tN/A
    1.0\t2.0e-11\t3.5
    """
    try Data(text.utf8).write(to: datURL)

    let parser = SpectroscopyParser()
    let eager = try parser.loadFile(datURL)
    let headerOnly = try parser.loadHeader(datURL)
    let hydrated = try parser.loadCurveData(for: headerOnly)
    #expect(hydrated.valuesByColumn["Bias (V)"] == eager.curve.valuesByColumn["Bias (V)"])

    let sxm = SXMMetadata(
        path: dir.appendingPathComponent("scan.sxm"),
        filename: "scan.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: .distantPast,
        pixels: (2, 2),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: "down",
        zControllerOn: true,
        channels: [],
        defaultChannel: nil
    )
    let group = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [eager]).first)

    let primarySeries = try #require(
        group.columnSeries(for: eager, xColumn: "Bias (V)", yColumn: "Current (A)")
    )
    #expect(primarySeries.x == [-1.0, -0.5, 0.0, 0.5, 1.0])
    #expect(primarySeries.y == [-2.0e-11, -1.0e-11, 0.0, 1.0e-11, 2.0e-11])

    let auxSeries = try #require(
        group.columnSeries(for: eager, xColumn: "Bias (V)", yColumn: "Aux LockIn (V)")
    )
    #expect(auxSeries.y.count == 5)
    #expect(auxSeries.y[0].isNaN && auxSeries.y[2].isNaN && auxSeries.y[3].isNaN)

    let filteredAux = try #require(
        group.points(for: eager, xColumn: "Bias (V)", yColumn: "Aux LockIn (V)")
    )
    #expect(filteredAux.map(\.x) == [-0.5, 1.0])
    #expect(filteredAux.map(\.y) == [1.5, 3.5])
}
