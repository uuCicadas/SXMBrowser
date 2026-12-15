import Testing
@testable import SXMBrowserCore

@Test
func lineLinearFitRemovesIndependentRowBackgroundsAndPreservesStructure() {
    // This structure is orthogonal to both a constant and a linear ramp.
    let structure: [Float] = [1, -2, 2, -2, 1]
    let first = structure.enumerated().map { index, value in
        Float(10 + 3 * index) + value
    }
    let second = structure.enumerated().map { index, value in
        Float(-7 - 2 * index) + 2 * value
    }
    let matrix = Matrix(width: 5, height: 2, values: first + second)

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineLinear)

    #expect(result.width == matrix.width)
    #expect(result.height == matrix.height)
    #expect(result.values == structure + structure.map { 2 * $0 })
    #expect(matrix.values == first + second)
}

@Test
func lineLinearFitUsesOriginalPositionsAcrossNonFiniteGaps() {
    // The finite samples are at x = 0, 1, 3, 6. Their residuals have zero
    // mean and zero dot product with x, so the fitted line is 2 + 3*x.
    let matrix = Matrix(
        width: 7,
        height: 1,
        values: [3, 5, .nan, 9, .infinity, -.infinity, 21]
    )

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineLinear)

    #expect(result[0, 0] == 1)
    #expect(result[1, 0] == 0)
    #expect(result[2, 0].isNaN)
    #expect(result[3, 0] == -2)
    #expect(result[4, 0] == .infinity)
    #expect(result[5, 0] == -.infinity)
    #expect(result[6, 0] == 1)
}

@Test
func lineLinearFitLeavesUnderdeterminedRowsUnchanged() {
    let matrix = Matrix(
        width: 3,
        height: 3,
        values: [
            .nan, .infinity, -.infinity,
            .nan, 7, .infinity,
            5, .nan, 9,
        ]
    )

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineLinear)

    #expect(result[0, 0].isNaN)
    #expect(result[1, 0] == .infinity)
    #expect(result[2, 0] == -.infinity)
    #expect(result[0, 1].isNaN)
    #expect(result[1, 1] == 7)
    #expect(result[2, 1] == .infinity)
    #expect(result[0, 2] == 0)
    #expect(result[1, 2].isNaN)
    #expect(result[2, 2] == 0)

    let singleColumn = Matrix(width: 1, height: 2, values: [5, -9])
    let singleColumnResult = SXMRenderer.processedMatrix(singleColumn, processing: .lineLinear)
    #expect(singleColumnResult.values == singleColumn.values)
}

@Test
func lineLinearFitPreservesSmallResidualsAboveLargeOffsets() {
    let matrix = Matrix(
        width: 4,
        height: 2,
        values: [0, 1, 4, 6, 10_000_000, 10_000_001, 10_000_004, 10_000_006]
    )
    // Both rows have slope 2.1; their intercepts differ by exactly 10,000,000.
    let expected: [Float] = [0.4, -0.7, 0.2, 0.1]

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineLinear)

    for y in 0..<2 {
        for x in 0..<4 {
            #expect(abs(result[x, y] - expected[x]) < 0.000_001)
        }
    }
}

@Test
func lineLinearFitRetainsNanoscaleResidualPrecision() {
    let matrix = Matrix(
        width: 4,
        height: 1,
        values: [1e-7, 1.00003e-7, 1.00009e-7, 1.00010e-7]
    )
    // Exact residual projection for x = 0...3, expressed as integer weights
    // to keep the reference independent of the renderer's fitted coefficients.
    let weights = [
        [3, -4, -1, 2],
        [-4, 7, -2, -1],
        [-1, -2, 7, -4],
        [2, -1, -4, 3],
    ]
    let baseline = Double(matrix.values[0])
    let centered = matrix.values.map { Double($0) - baseline }
    let expected = weights.map { row in
        zip(row, centered).reduce(0.0) { $0 + Double($1.0) * $1.1 } / 10
    }

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineLinear)

    for x in 0..<4 {
        #expect(abs(Double(result[x, 0]) - expected[x]) < 1e-18)
    }
}

@Test
func lineMeanSubtractPreservesSmallResidualsAboveLargeOffsetsAndNonFiniteBits() {
    let matrix = Matrix(
        width: 4,
        height: 3,
        values: [
            10_000_000, 10_000_001, 10_000_002, 10_000_003,
            .nan, 10_000_000, .infinity, 10_000_002,
            .nan, .infinity, -.infinity, .nan,
        ]
    )

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineMean)

    #expect(result[0, 0] == -1.5)
    #expect(result[1, 0] == -0.5)
    #expect(result[2, 0] == 0.5)
    #expect(result[3, 0] == 1.5)

    #expect(result[0, 1].isNaN)
    #expect(result[1, 1] == -1.0)
    #expect(result[2, 1] == .infinity)
    #expect(result[3, 1] == 1.0)

    for x in 0..<4 {
        #expect(result[x, 2].bitPattern == matrix[x, 2].bitPattern)
    }
}

@Test
func lineLinearFitAndSlopeAvoidCatastrophicCancellationOnShiftedLargeOffsetWindow() {
    // Place valid samples at x = 4096...4099 after NaN gap so uncentered
    // normal sums (valid * sxy - sx * sy) would suffer severe cancellation.
    let prefix = [Float](repeating: .nan, count: 4_096)
    let baseline = 1.0e7
    let window: [Float] = [
        Float(baseline + 0),
        Float(baseline + 1),
        Float(baseline + 4),
        Float(baseline + 6),
    ]
    let matrix = Matrix(width: 4_100, height: 1, values: prefix + window)

    let linear = SXMRenderer.processedMatrix(matrix, processing: .lineLinear)
    let expectedResiduals: [Float] = [0.4, -0.7, 0.2, 0.1]
    for offset in 0..<4 {
        #expect(abs(linear[4_096 + offset, 0] - expectedResiduals[offset]) < 1e-5)
    }
    for x in 0..<4_096 {
        #expect(linear[x, 0].isNaN)
    }

    // Orthogonality of finite residuals to 1 and x.
    var sum = 0.0
    var xMoment = 0.0
    for offset in 0..<4 {
        let r = Double(linear[4_096 + offset, 0])
        sum += r
        xMoment += Double(4_096 + offset) * r
    }
    #expect(abs(sum) < 1e-5)
    #expect(abs(xMoment) < 1e-2)

    // lineSlope must preserve the finite mean of the shifted window while removing slope 2.1.
    let slopeRemoved = SXMRenderer.processedMatrix(matrix, processing: .lineSlope)
    let origMean = window.map(Double.init).reduce(0, +) / 4.0
    let slopeMean = (0..<4).map { Double(slopeRemoved[4_096 + $0, 0]) }.reduce(0, +) / 4.0
    #expect(abs(slopeMean - origMean) < 1.0)
    for offset in 0..<4 {
        let expected = Float(origMean) + expectedResiduals[offset]
        #expect(abs(slopeRemoved[4_096 + offset, 0] - expected) <= 1.0)
    }
}

@Test
func lineSlopeSubtractPreservesRowMeanAndDoublePrecisionAndHandlesUnderdeterminedRows() {
    // Use nanoscale baseline + tilt where Float pre-rounding of tilt would bias residuals.
    let baseline = 1e-6
    let structure: [Double] = [1e-10, -2e-10, 2e-10, -2e-10, 1e-10]
    let values = (0..<5).map { x in
        Float(baseline + 3e-10 * Double(x - 2) + structure[x])
    }
    let underdetermined: [Float] = [.nan, 5.0, .infinity, -.infinity, .nan]
    let matrix = Matrix(width: 5, height: 2, values: values + underdetermined)

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineSlope)
    let expectedMean = values.map(Double.init).reduce(0, +) / 5.0

    for x in 0..<5 {
        #expect(abs(Double(result[x, 0]) - (expectedMean + structure[x])) < 1e-13)
        #expect(result[x, 1].bitPattern == underdetermined[x].bitPattern)
    }
}

@Test
func lineDifferentiateHandlesEdgesNaNGapsIsolatedPixelsAndLargeRange() {
    let matrix = Matrix(
        width: 6,
        height: 2,
        values: [
            0, 2, .nan, 10, .infinity, 42,
            -3e38, 3e38, -3e38, .nan, 1, 4,
        ]
    )

    let result = SXMRenderer.processedMatrix(matrix, processing: .lineDerivative)

    // Row 0: [0, 2, NaN, 10, +inf, 42]
    // x=0: right-current = 2; x=1: current-left = 2; x=2: NaN preserved;
    // x=3: isolated finite -> 0; x=4: +inf preserved; x=5: isolated finite -> 0.
    #expect(result[0, 0] == 2)
    #expect(result[1, 0] == 2)
    #expect(result[2, 0].bitPattern == matrix[2, 0].bitPattern)
    #expect(result[3, 0] == 0)
    #expect(result[4, 0].bitPattern == matrix[4, 0].bitPattern)
    #expect(result[5, 0] == 0)

    // Row 1: x=1 has left=-3e38, right=-3e38 -> (right-left)/2 = 0;
    // x=0: right-current would overflow Float32 to +inf;
    // x=2: current-left = -6e38 -> -inf; x=4: 4-1=3; x=5: 4-1=3.
    #expect(result[1, 1] == 0)
    #expect(result[3, 1].bitPattern == matrix[3, 1].bitPattern)
    #expect(result[4, 1] == 3)
    #expect(result[5, 1] == 3)

    // Width 1 finite pixel -> 0.
    let single = Matrix(width: 1, height: 2, values: [99.5, .nan])
    let singleResult = SXMRenderer.processedMatrix(single, processing: .lineDerivative)
    #expect(singleResult[0, 0] == 0)
    #expect(singleResult[0, 1].isNaN)
}
