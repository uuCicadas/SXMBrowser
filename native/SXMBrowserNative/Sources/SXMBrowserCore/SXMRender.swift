import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum SXMRenderError: LocalizedError {
    case missingMatrix
    case imageCreationFailed

    public var errorDescription: String? {
        switch self {
        case .missingMatrix: "Selected matrix is not available."
        case .imageCreationFailed: "Could not create image."
        }
    }
}

public enum SXMRenderer {
    fileprivate static let sRGBColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public static func processedMatrix(_ matrix: Matrix, processing: ProcessingMode) -> Matrix {
        try! processedMatrix(
            matrix,
            processing: processing,
            cancellation: .none
        )
    }

    public static func processedMatrix(
        _ matrix: Matrix,
        processing: ProcessingMode,
        cancellation: CancellationCheckpoint
    ) throws -> Matrix {
        try cancellation.check()
        switch processing {
        case .raw:
            return matrix
        case .lineMean:
            return try lineMeanSubtract(matrix, cancellation: cancellation)
        case .lineSlope:
            return try lineSlopeSubtract(matrix, cancellation: cancellation)
        case .lineLinear:
            return try lineLinearFit(matrix, cancellation: cancellation)
        case .lineDerivative:
            return try lineDifferentiate(matrix, cancellation: cancellation)
        case .planeLinear:
            return try planeLinearFit(matrix, cancellation: cancellation)
        case .gwyddionMeanPlane:
            return try gwyddionMeanPlaneLevel(matrix, cancellation: cancellation)
        }
    }

    public static func statistics(_ matrix: Matrix) -> MatrixStatistics? {
        try! statistics(matrix, cancellation: .none)
    }

    public static func statistics(
        _ matrix: Matrix,
        cancellation: CancellationCheckpoint
    ) throws -> MatrixStatistics? {
        try cancellation.check()
        let totalCount = matrix.values.count
        guard totalCount > 0 else { return nil }

        let finiteBuffer = UnsafeMutableBufferPointer<Float>.allocate(capacity: totalCount)
        defer { finiteBuffer.deallocate() }
        guard let finiteBase = finiteBuffer.baseAddress else { return nil }

        var finiteCount = 0
        var countDouble = 0.0
        var mean = 0.0
        var sumOfSquaredDeviations = 0.0
        var minVal = Float.infinity
        var maxVal = -Float.infinity

        try matrix.values.withUnsafeBufferPointer { valuesBuffer in
            guard let valuesBase = valuesBuffer.baseAddress else { return }
            for index in 0..<totalCount {
                if index.isMultiple(of: 4_096) {
                    try cancellation.check()
                }
                let sample = valuesBase[index]
                guard sample.isFinite else { continue }
                finiteBase[finiteCount] = sample
                finiteCount += 1
                if sample < minVal { minVal = sample }
                if sample > maxVal { maxVal = sample }

                countDouble += 1.0
                let value = Double(sample)
                let delta = value - mean
                mean += delta / countDouble
                let adjustedDelta = value - mean
                sumOfSquaredDeviations += delta * adjustedDelta
            }
        }
        guard finiteCount > 0 else { return nil }

        try cancellation.check()
        let variance = max(0, sumOfSquaredDeviations / countDouble)
        let p1: Double
        let p99: Double
        if finiteCount == 1 {
            let only = Double(finiteBase[0])
            p1 = only
            p99 = only
        } else {
            let pos1 = (1.0 / 100.0) * Double(finiteCount - 1)
            let lo1 = Int(floor(pos1))
            let hi1 = Int(ceil(pos1))
            let lo1Val = try quickSelectKth(
                finiteBuffer,
                rangeStart: 0,
                rangeEnd: finiteCount - 1,
                targetIndex: lo1,
                cancellation: cancellation
            )
            if hi1 == lo1 {
                p1 = Double(lo1Val)
            } else {
                let hi1Val = try selectMinimum(
                    in: finiteBuffer,
                    rangeStart: hi1,
                    rangeEnd: finiteCount - 1,
                    cancellation: cancellation
                )
                let t1 = pos1 - Double(lo1)
                p1 = Double(lo1Val) * (1 - t1) + Double(hi1Val) * t1
            }

            let pos99 = (99.0 / 100.0) * Double(finiteCount - 1)
            let lo99 = Int(floor(pos99))
            let hi99 = Int(ceil(pos99))
            let lo99Val: Float
            if lo99 == lo1 {
                lo99Val = lo1Val
            } else if lo99 == hi1 {
                lo99Val = finiteBase[hi1]
            } else {
                lo99Val = try quickSelectKth(
                    finiteBuffer,
                    rangeStart: hi1 + 1,
                    rangeEnd: finiteCount - 1,
                    targetIndex: lo99,
                    cancellation: cancellation
                )
            }

            if hi99 == lo99 {
                p99 = Double(lo99Val)
            } else if hi99 == hi1 {
                let t99 = pos99 - Double(lo99)
                p99 = Double(lo99Val) * (1 - t99) + Double(finiteBase[hi1]) * t99
            } else {
                let hi99Val = try selectMinimum(
                    in: finiteBuffer,
                    rangeStart: lo99 + 1,
                    rangeEnd: finiteCount - 1,
                    cancellation: cancellation
                )
                let t99 = pos99 - Double(lo99)
                p99 = Double(lo99Val) * (1 - t99) + Double(hi99Val) * t99
            }
        }

        return MatrixStatistics(
            count: finiteCount,
            min: Double(minVal),
            max: Double(maxVal),
            p1: p1,
            p99: p99,
            mean: mean,
            std: sqrt(variance)
        )
    }

    public static func histogram(
        _ matrix: Matrix,
        statistics: MatrixStatistics,
        bins requestedBins: Int = 256
    ) -> HistogramDistribution {
        try! histogram(
            matrix,
            statistics: statistics,
            bins: requestedBins,
            cancellation: .none
        )
    }

    public static func histogram(
        _ matrix: Matrix,
        statistics: MatrixStatistics,
        bins requestedBins: Int = 256,
        cancellation: CancellationCheckpoint
    ) throws -> HistogramDistribution {
        try cancellation.check()
        let bins = max(16, min(2048, requestedBins))
        if statistics.max == statistics.min {
            var hist = [Int](repeating: 0, count: bins)
            var finiteCount = 0
            for (index, sample) in matrix.values.enumerated() {
                if index.isMultiple(of: 4_096) {
                    try cancellation.check()
                }
                if sample.isFinite {
                    finiteCount += 1
                }
            }
            hist[bins / 2] = finiteCount
            return HistogramDistribution(
                bins: bins,
                counts: hist,
                edges: [Double](
                    repeating: statistics.min,
                    count: bins + 1
                )
            )
        }

        let width = (statistics.max - statistics.min) / Double(bins)
        var hist = [Int](repeating: 0, count: bins)
        for (index, sample) in matrix.values.enumerated() {
            if index.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            guard sample.isFinite else { continue }
            let value = Double(sample)
            let idx = min(
                bins - 1,
                max(0, Int((value - statistics.min) / width))
            )
            hist[idx] += 1
        }
        try cancellation.check()
        let edges = (0...bins).map {
            statistics.min + Double($0) * width
        }

        return HistogramDistribution(
            bins: bins,
            counts: hist,
            edges: edges
        )
    }

    public static func histogram(
        _ matrix: Matrix,
        bins requestedBins: Int = 256
    ) -> HistogramStats? {
        try! histogram(
            matrix,
            bins: requestedBins,
            cancellation: .none
        )
    }

    public static func histogram(
        _ matrix: Matrix,
        bins requestedBins: Int = 256,
        cancellation: CancellationCheckpoint
    ) throws -> HistogramStats? {
        guard let statistics = try statistics(
            matrix,
            cancellation: cancellation
        ) else {
            return nil
        }
        return HistogramStats(
            statistics: statistics,
            distribution: try histogram(
                matrix,
                statistics: statistics,
                bins: requestedBins,
                cancellation: cancellation
            )
        )
    }

    public static func renderImage(
        matrix: Matrix,
        options: RenderOptions,
        cancellation: CancellationCheckpoint = .none
    ) throws -> CGImage {
        let processed = try processedMatrix(
            matrix,
            processing: options.processing,
            cancellation: cancellation
        )
        return try renderProcessedImage(
            matrix: processed,
            options: options,
            cancellation: cancellation
        )
    }

    public static func renderProcessedImage(
        matrix: Matrix,
        options: RenderOptions,
        cancellation: CancellationCheckpoint = .none
    ) throws -> CGImage {
        try renderProcessedCGImage(
            matrix: matrix,
            options: options,
            cancellation: cancellation
        )
    }

    public static func pngData(
        matrix: Matrix,
        options: RenderOptions,
        cancellation: CancellationCheckpoint = .none
    ) throws -> Data {
        let processed = try processedMatrix(
            matrix,
            processing: options.processing,
            cancellation: cancellation
        )
        let cgImage = try renderProcessedCGImage(
            matrix: processed,
            options: options,
            cancellation: cancellation
        )
        try cancellation.check()
        guard let mutableData = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(
                  mutableData,
                  UTType.png.identifier as CFString,
                  1,
                  nil
              ) else {
            throw SXMRenderError.imageCreationFailed
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw SXMRenderError.imageCreationFailed
        }
        try cancellation.check()
        return mutableData as Data
    }

    private static func renderProcessedCGImage(
        matrix: Matrix,
        options: RenderOptions,
        cancellation: CancellationCheckpoint
    ) throws -> CGImage {
        var resolvedMin = options.vmin
        var resolvedMax = options.vmax
        var targetMatrix = matrix

        if let outputSize = options.outputSize,
           outputSize > 0,
           max(matrix.width, matrix.height) > outputSize * 2 {
            if resolvedMin == nil || resolvedMax == nil {
                let auto = try automaticScale(matrix, cancellation: cancellation)
                resolvedMin = resolvedMin ?? auto?.vmin
                resolvedMax = resolvedMax ?? auto?.vmax
            }
            targetMatrix = try downsampleMatrix(
                matrix,
                maxSide: outputSize * 2,
                cancellation: cancellation
            )
        }

        let (pixelCount, pixelOverflow) = targetMatrix.width.multipliedReportingOverflow(
            by: targetMatrix.height
        )
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow,
              !byteOverflow,
              targetMatrix.width > 0,
              targetMatrix.height > 0,
              byteCount > 0 else {
            throw SXMRenderError.imageCreationFailed
        }

        let rawBuffer = UnsafeMutableRawPointer.allocate(
            byteCount: byteCount,
            alignment: MemoryLayout<UInt32>.alignment
        )
        do {
            try colorizeIntoBuffer(
                matrix: targetMatrix,
                palette: options.palette,
                vmin: resolvedMin,
                vmax: resolvedMax,
                invert: options.invert,
                transparentMissingValues: options.transparentMissingValues,
                destinationRaw: rawBuffer,
                pixelCount: pixelCount,
                cancellation: cancellation
            )
            try cancellation.check()
        } catch {
            rawBuffer.deallocate()
            throw error
        }

        guard let cgImage = makeCGImage(
            ownedRGBABuffer: rawBuffer,
            byteCount: byteCount,
            width: targetMatrix.width,
            height: targetMatrix.height
        ) else {
            throw SXMRenderError.imageCreationFailed
        }
        try cancellation.check()
        if let outputSize = options.outputSize {
            return try resizedCGImage(
                cgImage,
                maxSide: outputSize,
                cancellation: cancellation
            )
        }
        return cgImage
    }

    public static func fastMinMax(_ matrix: Matrix) -> (vmin: Double, vmax: Double)? {
        try! fastMinMax(matrix, cancellation: .none)
    }

    public static func fastMinMax(
        _ matrix: Matrix,
        cancellation: CancellationCheckpoint
    ) throws -> (vmin: Double, vmax: Double)? {
        try cancellation.check()
        var minVal = Float.infinity
        var maxVal = -Float.infinity

        try matrix.values.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let count = buffer.count
            var start = 0
            while start < count {
                try cancellation.check()
                let end = min(count, start + 4_096)
                for index in start..<end {
                    let sample = base[index]
                    if sample.isFinite {
                        if sample < minVal { minVal = sample }
                        if sample > maxVal { maxVal = sample }
                    }
                }
                start = end
            }
        }

        guard minVal <= maxVal else { return nil }
        try cancellation.check()
        return (Double(minVal), Double(maxVal))
    }

    public static func automaticScale(_ matrix: Matrix) -> (vmin: Double, vmax: Double)? {
        try! automaticScale(matrix, cancellation: .none)
    }

    public static func automaticScale(
        _ matrix: Matrix,
        cancellation: CancellationCheckpoint
    ) throws -> (vmin: Double, vmax: Double)? {
        try fastMinMax(matrix, cancellation: cancellation)
    }

    public static func automaticScale(
        _ statistics: MatrixStatistics
    ) -> (vmin: Double, vmax: Double) {
        (statistics.min, statistics.max)
    }

    public static func colorize(
        matrix: Matrix,
        palette: PaletteName,
        vmin: Double?,
        vmax: Double?,
        invert: Bool,
        transparentMissingValues: Bool = false
    ) -> [UInt8] {
        try! colorize(
            matrix: matrix,
            palette: palette,
            vmin: vmin,
            vmax: vmax,
            invert: invert,
            transparentMissingValues: transparentMissingValues,
            cancellation: .none
        )
    }

    public static func colorize(
        matrix: Matrix,
        palette: PaletteName,
        vmin: Double?,
        vmax: Double?,
        invert: Bool,
        transparentMissingValues: Bool = false,
        cancellation: CancellationCheckpoint
    ) throws -> [UInt8] {
        let (pixelCount, pixelOverflow) = matrix.width.multipliedReportingOverflow(
            by: matrix.height
        )
        let (byteCount, byteOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !pixelOverflow, !byteOverflow, pixelCount > 0 else {
            try cancellation.check()
            return []
        }

        var colorizeError: Error?
        let rgba = [UInt8](unsafeUninitializedCapacity: byteCount) { buffer, initializedCount in
            initializedCount = 0
            guard let base = buffer.baseAddress else { return }
            do {
                try colorizeIntoBuffer(
                    matrix: matrix,
                    palette: palette,
                    vmin: vmin,
                    vmax: vmax,
                    invert: invert,
                    transparentMissingValues: transparentMissingValues,
                    destinationRaw: UnsafeMutableRawPointer(base),
                    pixelCount: pixelCount,
                    cancellation: cancellation
                )
                initializedCount = byteCount
            } catch {
                colorizeError = error
            }
        }
        if let colorizeError {
            throw colorizeError
        }
        return rgba
    }

    private static func colorizeIntoBuffer(
        matrix: Matrix,
        palette: PaletteName,
        vmin: Double?,
        vmax: Double?,
        invert: Bool,
        transparentMissingValues: Bool,
        destinationRaw: UnsafeMutableRawPointer,
        pixelCount: Int,
        cancellation: CancellationCheckpoint
    ) throws {
        let auto = try (vmin == nil || vmax == nil)
            ? automaticScale(matrix, cancellation: cancellation)
            : nil
        let lo = vmin ?? auto?.vmin ?? 0
        let hi = vmax ?? auto?.vmax ?? 1
        let hasSpan = lo.isFinite && hi.isFinite && hi > lo

        try cancellation.check()
        let lookup = PaletteStore.shared.lookup(for: palette)
        let lut = invert ? lookup.invertedRGBA8888LUT : lookup.normalRGBA8888LUT
        let maxLUTIndexInt = PaletteLookup.lutEntryCount - 1
        let missingPixel: UInt32 = transparentMissingValues ? 0x0000_0000 : lut[0]
        let count = min(matrix.values.count, pixelCount)

        if !hasSpan {
            let constantPixel = lookup.packedColor(at: 0.5)
            try matrix.values.withUnsafeBufferPointer { valuesBuffer in
                guard let valuesBase = valuesBuffer.baseAddress else { return }
                var idx = 0
                while idx < count {
                    try cancellation.check()
                    let end = min(count, idx + 4_096)
                    for i in idx..<end {
                        let pixel = valuesBase[i].isFinite ? constantPixel : missingPixel
                        destinationRaw.storeBytes(of: pixel, toByteOffset: i &* 4, as: UInt32.self)
                    }
                    idx = end
                }
            }
            for i in count..<pixelCount {
                destinationRaw.storeBytes(of: missingPixel, toByteOffset: i &* 4, as: UInt32.self)
            }
            try cancellation.check()
            return
        }

        let span = hi - lo
        let maxLUTIndexDouble = Double(maxLUTIndexInt)
        var scaleDouble = maxLUTIndexDouble / span
        var offsetDouble = (-lo / span) * maxLUTIndexDouble + 0.5
        var scaleFloat = Float(scaleDouble)
        var offsetFloat = Float(offsetDouble)
        let useFloatVDSP = scaleFloat.isFinite
            && offsetFloat.isFinite
            && abs(offsetDouble) <= 65_536.0
            && abs(lo) <= 1e30
            && abs(hi) <= 1e30
        let useDoubleVDSP = !useFloatVDSP && scaleDouble.isFinite && offsetDouble.isFinite

        let chunkSize = 4_096
        var floatScratch = [Float](repeating: 0, count: useFloatVDSP ? chunkSize : 0)
        var doubleScratch = [Double](repeating: 0, count: useDoubleVDSP ? chunkSize : 0)
        var indexScratch = [UInt32](repeating: 0, count: (useFloatVDSP || useDoubleVDSP) ? chunkSize : 0)
        var clipLowFloat: Float = 0
        var clipHighFloat = Float(maxLUTIndexInt)
        var clipLowDouble: Double = 0
        var clipHighDouble = maxLUTIndexDouble

        try matrix.values.withUnsafeBufferPointer { valuesBuffer in
            try lut.withUnsafeBufferPointer { lutBuffer in
                guard let valuesBase = valuesBuffer.baseAddress,
                      let lutBase = lutBuffer.baseAddress else { return }

                if useFloatVDSP {
                    try floatScratch.withUnsafeMutableBufferPointer { floatBuf in
                        try indexScratch.withUnsafeMutableBufferPointer { indexBuf in
                            guard let floatPtr = floatBuf.baseAddress,
                                  let indexPtr = indexBuf.baseAddress else { return }
                            var start = 0
                            while start < count {
                                try cancellation.check()
                                let chunkCount = min(chunkSize, count - start)
                                let n = vDSP_Length(chunkCount)
                                vDSP_vsmsa(
                                    valuesBase.advanced(by: start),
                                    1,
                                    &scaleFloat,
                                    &offsetFloat,
                                    floatPtr,
                                    1,
                                    n
                                )
                                vDSP_vclip(
                                    floatPtr,
                                    1,
                                    &clipLowFloat,
                                    &clipHighFloat,
                                    floatPtr,
                                    1,
                                    n
                                )
                                vDSP_vfixu32(
                                    floatPtr,
                                    1,
                                    indexPtr,
                                    1,
                                    n
                                )
                                for i in 0..<chunkCount {
                                    let value = valuesBase[start + i]
                                    let pixel: UInt32
                                    if value.isFinite {
                                        let lutIndex = min(maxLUTIndexInt, Int(indexPtr[i]))
                                        pixel = lutBase[lutIndex]
                                    } else {
                                        pixel = missingPixel
                                    }
                                    destinationRaw.storeBytes(
                                        of: pixel,
                                        toByteOffset: (start + i) &* 4,
                                        as: UInt32.self
                                    )
                                }
                                start += chunkCount
                            }
                        }
                    }
                } else if useDoubleVDSP {
                    try doubleScratch.withUnsafeMutableBufferPointer { doubleBuf in
                        try indexScratch.withUnsafeMutableBufferPointer { indexBuf in
                            guard let doublePtr = doubleBuf.baseAddress,
                                  let indexPtr = indexBuf.baseAddress else { return }
                            var start = 0
                            while start < count {
                                try cancellation.check()
                                let chunkCount = min(chunkSize, count - start)
                                let n = vDSP_Length(chunkCount)
                                vDSP_vspdp(
                                    valuesBase.advanced(by: start),
                                    1,
                                    doublePtr,
                                    1,
                                    n
                                )
                                vDSP_vsmsaD(
                                    doublePtr,
                                    1,
                                    &scaleDouble,
                                    &offsetDouble,
                                    doublePtr,
                                    1,
                                    n
                                )
                                vDSP_vclipD(
                                    doublePtr,
                                    1,
                                    &clipLowDouble,
                                    &clipHighDouble,
                                    doublePtr,
                                    1,
                                    n
                                )
                                vDSP_vfixu32D(
                                    doublePtr,
                                    1,
                                    indexPtr,
                                    1,
                                    n
                                )
                                for i in 0..<chunkCount {
                                    let value = valuesBase[start + i]
                                    let pixel: UInt32
                                    if value.isFinite {
                                        let lutIndex = min(maxLUTIndexInt, Int(indexPtr[i]))
                                        pixel = lutBase[lutIndex]
                                    } else {
                                        pixel = missingPixel
                                    }
                                    destinationRaw.storeBytes(
                                        of: pixel,
                                        toByteOffset: (start + i) &* 4,
                                        as: UInt32.self
                                    )
                                }
                                start += chunkCount
                            }
                        }
                    }
                } else {
                    var idx = 0
                    while idx < count {
                        try cancellation.check()
                        let end = min(count, idx + chunkSize)
                        for i in idx..<end {
                            let value = valuesBase[i]
                            let pixel: UInt32
                            if value.isFinite {
                                let scaled = min(1, max(0, (Double(value) - lo) / span))
                                let lutIndex = min(maxLUTIndexInt, max(0, Int(scaled * maxLUTIndexDouble + 0.5)))
                                pixel = lutBase[lutIndex]
                            } else {
                                pixel = missingPixel
                            }
                            destinationRaw.storeBytes(
                                of: pixel,
                                toByteOffset: i &* 4,
                                as: UInt32.self
                            )
                        }
                        idx = end
                    }
                }
            }
        }

        for i in count..<pixelCount {
            destinationRaw.storeBytes(of: missingPixel, toByteOffset: i &* 4, as: UInt32.self)
        }
        try cancellation.check()
    }
}

private func lineMeanSubtract(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    var output = matrix
    for y in 0..<matrix.height {
        try cancellation.check()
        var referenceHeight: Double?
        var sumDZ = 0.0
        var count = 0.0
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let value = matrix[x, y]
            guard value.isFinite else { continue }
            let z = Double(value)
            if referenceHeight == nil { referenceHeight = z }
            sumDZ += z - referenceHeight!
            count += 1
        }
        guard count > 0, let referenceHeight else { continue }
        let meanOffset = sumDZ / count
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let value = matrix[x, y]
            guard value.isFinite else { continue }
            // Keep subtraction in Double relative to referenceHeight so small
            // residuals are not erased above a large constant offset.
            output[x, y] = Float((Double(value) - referenceHeight) - meanOffset)
        }
    }
    return output
}

private struct RowLinearRegression {
    let slope: Double
    let meanX: Double
    let referenceHeight: Double
    let meanDZ: Double
}

private func rowLinearRegression(
    matrix: Matrix,
    row y: Int,
    cancellation: CancellationCheckpoint
) throws -> RowLinearRegression? {
    var referenceHeight: Double?
    var valid = 0.0
    var sumX = 0.0
    var sumDZ = 0.0
    for x in 0..<matrix.width {
        if x.isMultiple(of: 4_096) {
            try cancellation.check()
        }
        let value = matrix[x, y]
        guard value.isFinite else { continue }
        let z = Double(value)
        if referenceHeight == nil { referenceHeight = z }
        valid += 1
        sumX += Double(x)
        sumDZ += z - referenceHeight!
    }
    guard valid >= 2, let referenceHeight else { return nil }
    let meanX = sumX / valid
    let meanDZ = sumDZ / valid

    // Center both coordinates and heights before accumulating normal sums to
    // prevent catastrophic cancellation above large baseline offsets.
    var sxx = 0.0
    var sxz = 0.0
    for x in 0..<matrix.width {
        if x.isMultiple(of: 4_096) {
            try cancellation.check()
        }
        let value = matrix[x, y]
        guard value.isFinite else { continue }
        let dx = Double(x) - meanX
        let dz = (Double(value) - referenceHeight) - meanDZ
        sxx += dx * dx
        sxz += dx * dz
    }
    guard sxx > 0 else { return nil }
    return RowLinearRegression(
        slope: sxz / sxx,
        meanX: meanX,
        referenceHeight: referenceHeight,
        meanDZ: meanDZ
    )
}

private func subtractRowLinearFit(
    _ matrix: Matrix,
    preserveMean: Bool,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    var output = matrix

    for y in 0..<matrix.height {
        try cancellation.check()
        guard let fit = try rowLinearRegression(
            matrix: matrix,
            row: y,
            cancellation: cancellation
        ) else {
            continue
        }
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let value = matrix[x, y]
            guard value.isFinite else { continue }
            let tilt = fit.slope * (Double(x) - fit.meanX)
            if preserveMean {
                // Keep subtraction in Double so slope removal preserves the
                // row mean without Float pre-rounding error.
                output[x, y] = Float(Double(value) - tilt)
            } else {
                // Subtract relative to referenceHeight in Double so small residuals
                // are not rounded away above a large constant offset.
                output[x, y] = Float((Double(value) - fit.referenceHeight) - (fit.meanDZ + tilt))
            }
        }
    }
    return output
}

/// Removes each scan line's least-squares slope and intercept using finite samples.
private func lineLinearFit(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    try subtractRowLinearFit(matrix, preserveMean: false, cancellation: cancellation)
}

/// Removes each scan line's least-squares slope while preserving its finite mean.
private func lineSlopeSubtract(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    try subtractRowLinearFit(matrix, preserveMean: true, cancellation: cancellation)
}

private func lineDifferentiate(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    var output = matrix

    for y in 0..<matrix.height {
        try cancellation.check()
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let current = matrix[x, y]
            guard current.isFinite else { continue }
            let left = x > 0 ? matrix[x - 1, y] : .nan
            let right = x + 1 < matrix.width ? matrix[x + 1, y] : .nan
            if left.isFinite && right.isFinite {
                output[x, y] = Float((Double(right) - Double(left)) * 0.5)
            } else if right.isFinite {
                output[x, y] = Float(Double(right) - Double(current))
            } else if left.isFinite {
                output[x, y] = Float(Double(current) - Double(left))
            } else {
                output[x, y] = 0
            }
        }
    }
    return output
}

private struct PlaneLinearRegression {
    let xScale: Double
    let yScale: Double
    let referenceHeight: Double
    let meanX: Double
    let meanY: Double
    let meanDZ: Double
    let slopeX: Double
    let slopeY: Double
}

/// Fits one ordinary least-squares plane z = a + bx*x + by*y over finite samples.
/// A unique plane requires at least three non-collinear finite samples.
private func fitPlaneRegression(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> PlaneLinearRegression? {
    // Normalize coordinates and remove a reference height before accumulating.
    // Centering avoids subtracting large, nearly equal normal-equation terms.
    let xScale = Double(max(1, matrix.width - 1))
    let yScale = Double(max(1, matrix.height - 1))
    var referenceHeight: Double?
    var count = 0.0
    var sumX = 0.0
    var sumY = 0.0
    var sumZ = 0.0
    for y in 0..<matrix.height {
        try cancellation.check()
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let value = matrix[x, y]
            guard value.isFinite else { continue }
            let z = Double(value)
            if referenceHeight == nil { referenceHeight = z }
            count += 1
            sumX += Double(x) / xScale
            sumY += Double(y) / yScale
            sumZ += z - referenceHeight!
        }
    }
    guard count >= 3, let referenceHeight else { return nil }
    let meanX = sumX / count
    let meanY = sumY / count
    let meanDZ = sumZ / count

    var xx = 0.0
    var xy = 0.0
    var yy = 0.0
    var xz = 0.0
    var yz = 0.0
    for y in 0..<matrix.height {
        try cancellation.check()
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let value = matrix[x, y]
            guard value.isFinite else { continue }
            let dx = Double(x) / xScale - meanX
            let dy = Double(y) / yScale - meanY
            let dz = (Double(value) - referenceHeight) - meanDZ
            xx += dx * dx
            xy += dx * dy
            yy += dy * dy
            xz += dx * dz
            yz += dy * dz
        }
    }
    let determinant = xx * yy - xy * xy
    // Relative rank check covers single rows, columns, and arbitrary collinear
    // masks without a height-unit-dependent absolute pivot threshold.
    guard xx > 0, yy > 0,
          determinant > 64 * Double.ulpOfOne * xx * yy else { return nil }
    let slopeX = (xz * yy - yz * xy) / determinant
    let slopeY = (yz * xx - xz * xy) / determinant
    return PlaneLinearRegression(
        xScale: xScale,
        yScale: yScale,
        referenceHeight: referenceHeight,
        meanX: meanX,
        meanY: meanY,
        meanDZ: meanDZ,
        slopeX: slopeX,
        slopeY: slopeY
    )
}

private func subtractFittedPlane(
    _ matrix: Matrix,
    preserveMean: Bool,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    guard let fit = try fitPlaneRegression(matrix, cancellation: cancellation) else {
        return matrix
    }

    var output = matrix
    for y in 0..<matrix.height {
        try cancellation.check()
        let dy = Double(y) / fit.yScale - fit.meanY
        for x in 0..<matrix.width {
            if x.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            let value = matrix[x, y]
            guard value.isFinite else { continue }
            let tilt = fit.slopeX * (Double(x) / fit.xScale - fit.meanX) + fit.slopeY * dy
            if preserveMean {
                // Gwyddion "Level data by mean plane subtraction": remove the
                // fitted plane tilt around the finite sample centroid (meanX, meanY)
                // so the original finite mean height is preserved.
                output[x, y] = Float(Double(value) - tilt)
            } else {
                // Keep the subtraction in Double: converting the fitted plane to
                // Float first can erase small residuals above a large baseline.
                output[x, y] = Float((Double(value) - fit.referenceHeight) - (fit.meanDZ + tilt))
            }
        }
    }
    return output
}

/// Removes one least-squares plane z = ax + by + c across all finite pixels,
/// zeroing the finite mean height. Leaves underdetermined geometries unchanged.
private func planeLinearFit(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    try subtractFittedPlane(matrix, preserveMean: false, cancellation: cancellation)
}

/// Gwyddion "Level data by mean plane subtraction": fits the OLS plane over
/// finite pixels and subtracts the tilt centered at (meanX, meanY), preserving meanZ.
private func gwyddionMeanPlaneLevel(
    _ matrix: Matrix,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    try subtractFittedPlane(matrix, preserveMean: true, cancellation: cancellation)
}

private func quickSelectKth(
    _ buffer: UnsafeMutableBufferPointer<Float>,
    rangeStart: Int,
    rangeEnd: Int,
    targetIndex: Int,
    cancellation: CancellationCheckpoint
) throws -> Float {
    var left = rangeStart
    var right = rangeEnd
    var opsSinceCancelCheck = 0

    while left < right {
        try cancellation.check()
        opsSinceCancelCheck = 0

        let mid = left + ((right - left) >> 1)
        if buffer[mid] < buffer[left] {
            buffer.swapAt(left, mid)
        }
        if buffer[right] < buffer[left] {
            buffer.swapAt(left, right)
        }
        if buffer[mid] < buffer[right] {
            buffer.swapAt(mid, right)
        }
        let pivot = buffer[right]

        var lt = left
        var index = left
        var gt = right

        while index <= gt {
            if opsSinceCancelCheck >= 4_096 {
                try cancellation.check()
                opsSinceCancelCheck = 0
            }
            opsSinceCancelCheck += 1

            let value = buffer[index]
            if value < pivot {
                if index != lt {
                    buffer.swapAt(lt, index)
                }
                lt += 1
                index += 1
            } else if value > pivot {
                if index != gt {
                    buffer.swapAt(index, gt)
                }
                gt -= 1
            } else {
                index += 1
            }
        }

        if targetIndex < lt {
            right = lt - 1
        } else if targetIndex > gt {
            left = gt + 1
        } else {
            return pivot
        }
    }
    return buffer[left]
}

private func selectMinimum(
    in buffer: UnsafeMutableBufferPointer<Float>,
    rangeStart: Int,
    rangeEnd: Int,
    cancellation: CancellationCheckpoint
) throws -> Float {
    var minIndex = rangeStart
    var minValue = buffer[rangeStart]
    var index = rangeStart + 1
    var opsSinceCancelCheck = 0
    while index <= rangeEnd {
        if opsSinceCancelCheck >= 4_096 {
            try cancellation.check()
            opsSinceCancelCheck = 0
        }
        opsSinceCancelCheck += 1
        let value = buffer[index]
        if value < minValue {
            minValue = value
            minIndex = index
        }
        index += 1
    }
    if minIndex != rangeStart {
        buffer.swapAt(rangeStart, minIndex)
    }
    return minValue
}

private func releaseOwnedRGBABuffer(
    info: UnsafeMutableRawPointer?,
    data: UnsafeRawPointer,
    size: Int
) {
    info?.deallocate()
}

private func makeCGImage(
    ownedRGBABuffer: UnsafeMutableRawPointer,
    byteCount: Int,
    width: Int,
    height: Int
) -> CGImage? {
    guard width > 0, height > 0, byteCount > 0,
          let provider = CGDataProvider(
              dataInfo: ownedRGBABuffer,
              data: ownedRGBABuffer,
              size: byteCount,
              releaseData: releaseOwnedRGBABuffer
          ) else {
        ownedRGBABuffer.deallocate()
        return nil
    }
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: width * 4,
        space: SXMRenderer.sRGBColorSpace,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: true,
        intent: .defaultIntent
    )
}

private func downsampleMatrix(
    _ matrix: Matrix,
    maxSide: Int,
    cancellation: CancellationCheckpoint
) throws -> Matrix {
    let clampedMax = max(1, maxSide)
    let longest = max(matrix.width, matrix.height)
    guard longest > clampedMax else { return matrix }

    let scale = Double(clampedMax) / Double(longest)
    let targetWidth = max(1, Int((Double(matrix.width) * scale).rounded()))
    let targetHeight = max(1, Int((Double(matrix.height) * scale).rounded()))
    var output = [Float](repeating: .nan, count: targetWidth * targetHeight)

    for dy in 0..<targetHeight {
        try cancellation.check()
        let srcYStart = (dy * matrix.height) / targetHeight
        let srcYEnd = max(srcYStart + 1, ((dy + 1) * matrix.height) / targetHeight)
        for dx in 0..<targetWidth {
            let srcXStart = (dx * matrix.width) / targetWidth
            let srcXEnd = max(srcXStart + 1, ((dx + 1) * matrix.width) / targetWidth)
            var sum = 0.0
            var count = 0
            for sy in srcYStart..<min(matrix.height, srcYEnd) {
                let rowOffset = sy * matrix.width
                for sx in srcXStart..<min(matrix.width, srcXEnd) {
                    let value = matrix.values[rowOffset + sx]
                    if value.isFinite {
                        sum += Double(value)
                        count += 1
                    }
                }
            }
            if count > 0 {
                output[dy * targetWidth + dx] = Float(sum / Double(count))
            }
        }
    }
    try cancellation.check()
    return Matrix(width: targetWidth, height: targetHeight, values: output)
}

private func resizedCGImage(
    _ image: CGImage,
    maxSide: Int,
    cancellation: CancellationCheckpoint
) throws -> CGImage {
    try cancellation.check()
    let clampedMax = max(1, maxSide)
    let longest = max(image.width, image.height)
    guard longest > clampedMax else { return image }

    let scale = Double(clampedMax) / Double(longest)
    let targetWidth = max(1, Int((Double(image.width) * scale).rounded()))
    let targetHeight = max(1, Int((Double(image.height) * scale).rounded()))

    guard let context = CGContext(
        data: nil,
        width: targetWidth,
        height: targetHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: SXMRenderer.sRGBColorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw SXMRenderError.imageCreationFailed
    }
    context.interpolationQuality = CGInterpolationQuality.high
    context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
    try cancellation.check()
    guard let resized = context.makeImage() else {
        throw SXMRenderError.imageCreationFailed
    }
    return resized
}
