import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import SXMBrowserCore

@Test
func constantMatrixPreservesPhysicalStatistics() throws {
    let matrix = Matrix(
        width: 2,
        height: 2,
        values: [7.25, 7.25, 7.25, 7.25]
    )
    let stats = try #require(SXMRenderer.histogram(matrix, bins: 64))

    #expect(stats.count == 4)
    #expect(stats.min == 7.25)
    #expect(stats.max == 7.25)
    #expect(stats.p1 == 7.25)
    #expect(stats.p99 == 7.25)
    #expect(stats.mean == 7.25)
    #expect(stats.std == 0)
    #expect(stats.hist.reduce(0, +) == 4)
    #expect(stats.hist[32] == 4)
    #expect(stats.edges.allSatisfy { $0 == 7.25 })
}

@Test
func nanoscaleConstantDoesNotGainArtificialRange() throws {
    let constant: Float = 1e-9
    let matrix = Matrix(
        width: 2,
        height: 1,
        values: [constant, constant]
    )
    let stats = try #require(SXMRenderer.histogram(matrix))
    let scale = try #require(SXMRenderer.automaticScale(matrix))

    #expect(stats.min == Double(constant))
    #expect(stats.max == Double(constant))
    #expect(scale.vmin == Double(constant))
    #expect(scale.vmax == Double(constant))
}

@Test
func constantGrayImageUsesPaletteMidpoint() {
    let matrix = Matrix(width: 2, height: 1, values: [3, 3])
    let scale = SXMRenderer.automaticScale(matrix)
    #expect(scale?.vmin == 3)
    #expect(scale?.vmax == 3)

    let automatic = SXMRenderer.colorize(
        matrix: matrix,
        palette: .gray,
        vmin: nil,
        vmax: nil,
        invert: false
    )
    let explicit = SXMRenderer.colorize(
        matrix: matrix,
        palette: .gray,
        vmin: 3,
        vmax: 3,
        invert: false
    )
    let inverted = SXMRenderer.colorize(
        matrix: matrix,
        palette: .gray,
        vmin: nil,
        vmax: nil,
        invert: true
    )
    let expected: [UInt8] = [
        128, 128, 128, 255,
        128, 128, 128, 255,
    ]

    #expect(automatic == expected)
    #expect(explicit == expected)
    #expect(inverted == expected)
}

@Test
func nonconstantGrayImageStillUsesBothEndpoints() {
    let matrix = Matrix(width: 2, height: 1, values: [0, 10])
    let rgba = SXMRenderer.colorize(
        matrix: matrix,
        palette: .gray,
        vmin: 0,
        vmax: 10,
        invert: false
    )

    #expect(
        rgba == [
            0, 0, 0, 255,
            255, 255, 255, 255,
        ]
    )
}

@Test
func allNaNMatrixHasNoStatisticsOrAutomaticScale() {
    let matrix = Matrix(width: 2, height: 1, values: [.nan, .nan])

    #expect(SXMRenderer.histogram(matrix) == nil)
    #expect(SXMRenderer.automaticScale(matrix) == nil)
}

@Test
func renderedImagesAndPNGExportUseExplicitSRGBAndBackgroundSafeDownsampling() async throws {
    let matrix = Matrix(
        width: 256,
        height: 128,
        values: (0..<(256 * 128)).map(Float.init)
    )

    let fullCG = try SXMRenderer.renderImage(
        matrix: matrix,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .raw,
            palette: .duskViolet
        )
    )
    #expect(fullCG.colorSpace?.name == CGColorSpace.sRGB)

    let thumbDims: (width: Int, height: Int, colorSpaceName: String?) = try await Task.detached {
        let thumb = try SXMRenderer.renderImage(
            matrix: matrix,
            options: RenderOptions(
                channel: "Z",
                direction: .fwd,
                processing: .raw,
                palette: .duskViolet,
                outputSize: 64
            )
        )
        return (thumb.width, thumb.height, thumb.colorSpace?.name as String?)
    }.value

    #expect(thumbDims.width == 64)
    #expect(thumbDims.height == 32)
    #expect(thumbDims.colorSpaceName == (CGColorSpace.sRGB as String))

    let png = try SXMRenderer.pngData(
        matrix: matrix,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .raw,
            palette: .duskViolet
        )
    )
    let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
    let decodedCG = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(decodedCG.colorSpace?.name == CGColorSpace.sRGB)
}

@Test
func colorizeMissingValuesTransparencyRespectsFlag() {
    let matrix = Matrix(width: 2, height: 1, values: [Float.nan, 1.0])

    let opaqueRGBA = SXMRenderer.colorize(
        matrix: matrix,
        palette: .duskViolet,
        vmin: 0,
        vmax: 1,
        invert: false
    )
    #expect(opaqueRGBA[3] == 255)
    #expect(opaqueRGBA[7] == 255)

    let transparentRGBA = SXMRenderer.colorize(
        matrix: matrix,
        palette: .duskViolet,
        vmin: 0,
        vmax: 1,
        invert: false,
        transparentMissingValues: true
    )
    #expect(transparentRGBA[0] == 0)
    #expect(transparentRGBA[1] == 0)
    #expect(transparentRGBA[2] == 0)
    #expect(transparentRGBA[3] == 0)
    #expect(transparentRGBA[7] == 255)
}

@Test
func colorizeHighBaselineMatrixPreservesDynamicRangeAndZeroCopyCGImageByteOrder() throws {
    let matrix = Matrix(
        width: 3,
        height: 1,
        values: [10_000_000, 10_000_001, 10_000_002]
    )
    let rgba = SXMRenderer.colorize(
        matrix: matrix,
        palette: .gray,
        vmin: 10_000_000,
        vmax: 10_000_002,
        invert: false
    )
    #expect(Array(rgba[0..<4]) == [0, 0, 0, 255])
    #expect(abs(Int(rgba[4]) - 128) <= 1)
    #expect(Array(rgba[8..<12]) == [255, 255, 255, 255])

    let colorMatrix = Matrix(width: 2, height: 1, values: [0, 1])
    let cgImage = try SXMRenderer.renderProcessedImage(
        matrix: colorMatrix,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .raw,
            palette: .coolwarm,
            vmin: 0,
            vmax: 1
        )
    )
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let context = try #require(CGContext(
        data: nil,
        width: 2,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 8,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 2, height: 1))
    let raw = try #require(context.data).assumingMemoryBound(to: UInt8.self)
    // Coolwarm start (59, 76, 192, 255) -> end (180, 4, 38, 255)
    #expect(raw[0] == 59 && raw[1] == 76 && raw[2] == 192 && raw[3] == 255)
    #expect(raw[4] == 180 && raw[5] == 4 && raw[6] == 38 && raw[7] == 255)
}

@Test
func processingModePreservesLegacyRawValuesAndExposesDisplayCases() throws {
    let expectedRawValues: [(ProcessingMode, String)] = [
        (.raw, "raw"),
        (.lineMean, "lineMean"),
        (.lineSlope, "lineSlope"),
        (.lineLinear, "lineLinear"),
        (.lineDerivative, "lineDerivative"),
        (.planeLinear, "planeLinear"),
        (.gwyddionMeanPlane, "gwyddionMeanPlane"),
    ]
    for (mode, raw) in expectedRawValues {
        #expect(mode.rawValue == raw)
        let data = try JSONEncoder().encode(mode)
        let decoded = try JSONDecoder().decode(ProcessingMode.self, from: data)
        #expect(decoded == mode)
    }

    #expect(ProcessingMode.displayCases == [.raw, .gwyddionMeanPlane, .planeLinear, .lineLinear])
    #expect(ProcessingMode.gwyddionMeanPlane.label == "Mean plane (Gwyddion)")
}

@Test
func colorizeHandlesGwyddionMeanPlaneHighBaselineTinySpanAndExtremeOutliers() throws {
    // Mimics Au1110164 Z after Gwyddion mean plane subtraction:
    // ~ -95 nm offset with ~ 0.35 nm peak-to-peak dynamic range.
    let baseline: Double = -9.5e-8
    let matrix = Matrix(
        width: 3,
        height: 2,
        values: [
            Float(baseline - 1.5e-10), Float(baseline), Float(baseline + 1.5e-10),
            Float(baseline - 0.5e-10), .nan, Float(baseline + 0.5e-10),
        ]
    )
    let rgba = SXMRenderer.colorize(
        matrix: matrix,
        palette: .gray,
        vmin: nil,
        vmax: nil,
        invert: false,
        transparentMissingValues: true
    )
    #expect(Array(rgba[0..<4]) == [0, 0, 0, 255])
    #expect(abs(Int(rgba[4]) - 128) <= 2)
    #expect(Array(rgba[8..<12]) == [255, 255, 255, 255])
    #expect(Array(rgba[16..<20]) == [0, 0, 0, 0])

    // Tiny span (triggers double vDSP path) & extreme finite outliers (float vDSP clip safety).
    let tinySpan = Matrix(width: 2, height: 1, values: [1e-35, 2e-35])
    let tinyRGBA = SXMRenderer.colorize(matrix: tinySpan, palette: .gray, vmin: nil, vmax: nil, invert: false)
    #expect(Array(tinyRGBA[0..<4]) == [0, 0, 0, 255])
    #expect(Array(tinyRGBA[4..<8]) == [255, 255, 255, 255])

    let extreme = Matrix(
        width: 4,
        height: 1,
        values: [-Float.greatestFiniteMagnitude, 0.5, Float.greatestFiniteMagnitude, .nan]
    )
    let extremeRGBA = SXMRenderer.colorize(
        matrix: extreme,
        palette: .gray,
        vmin: 0,
        vmax: 1,
        invert: false,
        transparentMissingValues: true
    )
    #expect(Array(extremeRGBA[0..<4]) == [0, 0, 0, 255])
    #expect(abs(Int(extremeRGBA[4]) - 128) <= 1)
    #expect(Array(extremeRGBA[8..<12]) == [255, 255, 255, 255])
    #expect(Array(extremeRGBA[12..<16]) == [0, 0, 0, 0])

    let cg = try SXMRenderer.renderImage(
        matrix: matrix,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .gwyddionMeanPlane,
            palette: .duskViolet
        )
    )
    #expect(cg.width == 3 && cg.height == 2)
}
