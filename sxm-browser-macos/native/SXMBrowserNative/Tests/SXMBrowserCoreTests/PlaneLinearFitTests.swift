import Foundation
import Testing
@testable import SXMBrowserCore

@Test
func planeLinearFitRemovesOneGlobalPlaneAndPreservesStructure() {
    // Both profiles have zero mean and zero linear component. The y profile
    // must survive a global plane fit, unlike independent per-row corrections.
    let xStructure: [Float] = [1, -2, 2, -2, 1]
    let yStructure: [Float] = [1, -2, 1]
    var values: [Float] = []
    var expected: [Float] = []
    for y in 0..<3 {
        for x in 0..<5 {
            let structure = xStructure[x] + yStructure[y]
            expected.append(structure)
            values.append(Float(10 + 3 * x - 4 * y) + structure)
        }
    }
    let matrix = Matrix(width: 5, height: 3, values: values)

    let result = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)

    #expect(result.width == 5)
    #expect(result.height == 3)
    for (actual, wanted) in zip(result.values, expected) {
        #expect(abs(actual - wanted) < 0.000_001)
    }
    #expect(matrix.values == values)
}

@Test
func planeLinearFitUsesOriginalCoordinatesAcrossNonFiniteGaps() {
    // Finite residuals [1, -1, 0, -1, 1] are orthogonal to 1, x, and y.
    // The underlying plane is 2 + 3*x - 2*y.
    let matrix = Matrix(
        width: 4,
        height: 3,
        values: [
            3, .nan, .infinity, 10,
            -.infinity, 3, .nan, .nan,
            -3, .nan, .nan, 8,
        ]
    )

    let result = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)

    for (index, residual) in [(0, 1.0), (3, -1.0), (5, 0.0), (8, -1.0), (11, 1.0)] {
        #expect(abs(Double(result.values[index]) - residual) < 0.000_001)
    }
    for index in matrix.values.indices where !matrix.values[index].isFinite {
        #expect(result.values[index].bitPattern == matrix.values[index].bitPattern)
    }
}

@Test
func planeLinearFitPreservesSmallResidualsAboveLargeOffsets() {
    // Independent reference: each row's slope is 2.1 and x intercept is -0.4.
    // The y slope is 10. The old Float-before-subtraction lost these residuals.
    let matrix = Matrix(
        width: 4,
        height: 2,
        values: [
            10_000_000, 10_000_001, 10_000_004, 10_000_006,
            10_000_010, 10_000_011, 10_000_014, 10_000_016,
        ]
    )
    let expected: [Float] = [0.4, -0.7, 0.2, 0.1]

    let result = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)

    for y in 0..<2 {
        for x in 0..<4 {
            #expect(abs(result[x, y] - expected[x]) < 0.000_001)
        }
    }
}

@Test
func planeLinearFitRetainsNanoscaleResidualPrecision() {
    let matrix = Matrix(
        width: 2,
        height: 2,
        values: [1e-7, 1.00003e-7, 1.00009e-7, 1.00010e-7]
    )
    // On a 2x2 grid the residual subspace is exactly [1, -1, -1, 1].
    let z = matrix.values.map(Double.init)
    let residual = ((z[3] - z[2]) - (z[1] - z[0])) / 4
    let expected = [residual, -residual, -residual, residual]

    let result = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)

    for (actual, wanted) in zip(result.values, expected) {
        #expect(abs(Double(actual) - wanted) < 1e-18)
    }
}

@Test
func planeLinearFitLeavesUnderdeterminedGeometryUnchanged() {
    let cases = [
        Matrix(width: 4, height: 1, values: [1, 4, 5, 9]),
        Matrix(width: 1, height: 4, values: [1, 4, 5, 9]),
        Matrix(width: 2, height: 2, values: [1, .nan, .infinity, 9]),
        Matrix(width: 2, height: 2, values: [.nan, .infinity, -.infinity, .nan]),
        Matrix(width: 3, height: 3, values: [1, .nan, .nan, .nan, 4, .nan, .nan, .nan, 9]),
    ]

    for matrix in cases {
        let result = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)
        #expect(result.values.map(\.bitPattern) == matrix.values.map(\.bitPattern))
    }
}

@Test
func planeLinearFitResidualIsOrthogonalToAllPlaneComponents() {
    let matrix = Matrix(
        width: 4,
        height: 3,
        values: [2, 8, 3, .nan, 1, .nan, 6, 13, -2, 5, 3, 7]
    )
    let result = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)
    var constantMoment = 0.0
    var xMoment = 0.0
    var yMoment = 0.0
    for y in 0..<matrix.height {
        for x in 0..<matrix.width where result[x, y].isFinite {
            let residual = Double(result[x, y])
            constantMoment += residual
            xMoment += Double(x) * residual
            yMoment += Double(y) * residual
        }
    }
    // These are the least-squares optimality conditions, independent of the
    // particular coefficient-solving method used in the implementation.
    #expect(abs(constantMoment) < 0.000_002)
    #expect(abs(xMoment) < 0.000_004)
    #expect(abs(yMoment) < 0.000_004)
}

@Test
func gwyddionMeanPlaneRemovesTiltPreservesMeanHeightAndIsOrthogonalToTilt() throws {
    let xStructure: [Float] = [1, -2, 2, -2, 1]
    let yStructure: [Float] = [1, -2, 1]
    var values: [Float] = []
    var expectedResidual: [Float] = []
    for y in 0..<3 {
        for x in 0..<5 {
            let structure = xStructure[x] + yStructure[y]
            expectedResidual.append(structure)
            values.append(Float(100 + 3 * x - 4 * y) + structure)
        }
    }
    let matrix = Matrix(width: 5, height: 3, values: values)
    let origStats = try #require(SXMRenderer.statistics(matrix))

    let gwyddion = SXMRenderer.processedMatrix(matrix, processing: .gwyddionMeanPlane)
    let planeLinear = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)
    let gwyddionStats = try #require(SXMRenderer.statistics(gwyddion))
    let planeStats = try #require(SXMRenderer.statistics(planeLinear))

    // Original mean is 100 + 3*2 - 4*1 = 102.
    #expect(abs(origStats.mean - 102.0) < 1e-6)
    #expect(abs(gwyddionStats.mean - origStats.mean) < 1e-5)
    #expect(abs(planeStats.mean) < 1e-5)
    #expect(abs(gwyddionStats.std - planeStats.std) < 1e-5)

    for (actual, wantedResidual) in zip(gwyddion.values, expectedResidual) {
        #expect(abs(Double(actual) - (origStats.mean + Double(wantedResidual))) < 1e-5)
    }

    // Centered residual (out - mean) must be orthogonal to 1, x, and y.
    var constantMoment = 0.0
    var xMoment = 0.0
    var yMoment = 0.0
    for y in 0..<gwyddion.height {
        for x in 0..<gwyddion.width {
            let centered = Double(gwyddion[x, y]) - gwyddionStats.mean
            constantMoment += centered
            xMoment += Double(x) * centered
            yMoment += Double(y) * centered
        }
    }
    #expect(abs(constantMoment) < 1e-4)
    #expect(abs(xMoment) < 1e-4)
    #expect(abs(yMoment) < 1e-4)
}

@Test
func gwyddionMeanPlanePreservesConstantFieldsAndMatchesPlaneLinearPlusMeanAcrossNaNGaps() throws {
    let constant = Matrix(width: 4, height: 3, values: Array(repeating: -1.138217e-7, count: 12))
    let constantGwyddion = SXMRenderer.processedMatrix(constant, processing: .gwyddionMeanPlane)
    let constantPlane = SXMRenderer.processedMatrix(constant, processing: .planeLinear)
    #expect(constantGwyddion.values == constant.values)
    #expect(constantPlane.values == Array(repeating: Float(0), count: 12))

    // Non-finite values at irregular coordinates + partial scan rows.
    let gapped = Matrix(
        width: 4,
        height: 4,
        values: [
            3, .nan, .infinity, 10,
            -.infinity, 3, .nan, 9,
            -3, 1, .nan, 8,
            .nan, .nan, .nan, .nan,
        ]
    )
    let origStats = try #require(SXMRenderer.statistics(gapped))
    let gwyddion = SXMRenderer.processedMatrix(gapped, processing: .gwyddionMeanPlane)
    let planeLinear = SXMRenderer.processedMatrix(gapped, processing: .planeLinear)
    let gwyddionStats = try #require(SXMRenderer.statistics(gwyddion))

    #expect(abs(gwyddionStats.mean - origStats.mean) < 1e-5)
    for index in gapped.values.indices {
        if gapped.values[index].isFinite {
            let shifted = Double(gwyddion.values[index]) - origStats.mean
            #expect(abs(shifted - Double(planeLinear.values[index])) < 1e-5)
        } else {
            #expect(gwyddion.values[index].bitPattern == gapped.values[index].bitPattern)
        }
    }
}

@Test
func gwyddionMeanPlanePreservesNanoscalePrecisionAndLeavesUnderdeterminedUnchanged() throws {
    // Realistic Au(111) STM topography scale: -95 nm baseline + tilt + sub-nm structure.
    let xStructure: [Double] = [1e-10, -2e-10, 2e-10, -2e-10, 1e-10]
    let yStructure: [Double] = [5e-11, -1e-10, 5e-11]
    var values: [Float] = []
    for y in 0..<3 {
        for x in 0..<5 {
            let val = -9.5e-8 + 8e-13 * Double(x) - 6e-13 * Double(y) + xStructure[x] + yStructure[y]
            values.append(Float(val))
        }
    }
    let matrix = Matrix(width: 5, height: 3, values: values)
    let origStats = try #require(SXMRenderer.statistics(matrix))
    let gwyddion = SXMRenderer.processedMatrix(matrix, processing: .gwyddionMeanPlane)
    let gwyddionStats = try #require(SXMRenderer.statistics(gwyddion))

    #expect(abs(gwyddionStats.mean - origStats.mean) < 1e-14)
    for y in 0..<3 {
        for x in 0..<5 {
            let expected = origStats.mean + xStructure[x] + yStructure[y]
            #expect(abs(Double(gwyddion[x, y]) - expected) < 1e-13)
        }
    }

    let underdetermined = [
        Matrix(width: 4, height: 1, values: [1, 4, 5, 9]),
        Matrix(width: 1, height: 4, values: [1, 4, 5, 9]),
        Matrix(width: 2, height: 2, values: [1, .nan, .infinity, 9]),
        Matrix(width: 2, height: 2, values: [.nan, .infinity, -.infinity, .nan]),
        Matrix(width: 3, height: 3, values: [1, .nan, .nan, .nan, 4, .nan, .nan, .nan, 9]),
    ]
    for m in underdetermined {
        let result = SXMRenderer.processedMatrix(m, processing: .gwyddionMeanPlane)
        #expect(result.values.map(\.bitPattern) == m.values.map(\.bitPattern))
    }
}

@Test
func gwyddionMeanPlaneHandlesUpwardAndDownwardAbortedPartialSXMScans() throws {
    for scanDir in ["down", "up"] {
        let width = 6
        let height = 6
        var rawSamples: [Float] = []
        // First 4 scanned rows have tilt + zero-mean wave; last 2 rows aborted (NaN).
        for sy in 0..<height {
            for sx in 0..<width {
                if sy < 4 {
                    let wave = (sx % 2 == 0 ? 1e-10 : -1e-10)
                    rawSamples.append(Float(-7.4e-8 + 2e-11 * Double(sx) - 3e-11 * Double(sy) + wave))
                } else {
                    rawSamples.append(.nan)
                }
            }
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gwyddion-partial-\(scanDir)-\(UUID().uuidString).sxm")
        let header = """
        :NANONIS_VERSION:
        2
        :SCANIT_TYPE:
        FLOAT MSBFIRST
        :SCAN_DIR:
        \(scanDir)
        :SCAN_PIXELS:
        \(width) \(height)
        :DATA_INFO:
        Channel\tName\tUnit\tDirection
        0\tZ\tm\tforward
        :SCANIT_END:

        """
        var data = Data(header.utf8)
        data.append(contentsOf: [0x1a, 0x04])
        for sample in rawSamples {
            let bits = sample.bitPattern
            data.append(UInt8((bits >> 24) & 0xff))
            data.append(UInt8((bits >> 16) & 0xff))
            data.append(UInt8((bits >> 8) & 0xff))
            data.append(UInt8(bits & 0xff))
        }
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let parser = SXMParser()
        let metadata = try parser.loadMetadata(url)
        let matrix = try parser.loadMatrix(metadata, key: MatrixKey(channel: "Z", direction: .fwd))
        let rawStats = try #require(SXMRenderer.statistics(matrix))
        let gwyddion = SXMRenderer.processedMatrix(matrix, processing: .gwyddionMeanPlane)
        let plane = SXMRenderer.processedMatrix(matrix, processing: .planeLinear)
        let gwStats = try #require(SXMRenderer.statistics(gwyddion))
        let plStats = try #require(SXMRenderer.statistics(plane))

        #expect(gwStats.count == 24)
        #expect(abs(gwStats.mean - rawStats.mean) < 1e-14)
        #expect(abs(plStats.mean) < 1e-15)
        #expect(abs(gwStats.std - plStats.std) < 1e-15)
        for index in matrix.values.indices where !matrix.values[index].isFinite {
            #expect(gwyddion.values[index].isNaN)
        }
    }
}
