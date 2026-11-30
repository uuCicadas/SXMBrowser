import CoreGraphics
import Foundation
import SXMBrowserCore
import Testing
@testable import SXMBrowserAppCore

private func makeTestCGImage(width: Int, height: Int = 1) -> CGImage {
    let resolvedWidth = max(1, width)
    let resolvedHeight = max(1, height)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil,
        width: resolvedWidth,
        height: resolvedHeight,
        bitsPerComponent: 8,
        bytesPerRow: resolvedWidth * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return context.makeImage()!
}

private enum TestCoordinatorError: Error, LocalizedError, Sendable {
    case stage(RenderFailureStage)

    var errorDescription: String? {
        switch self {
        case .stage(let stage):
            "Injected \(stage.rawValue) failure"
        }
    }
}

private enum GateCancellationMode: Equatable, Sendable {
    case cooperative
    case ignore
}

private struct GateCall<Input: Sendable>: Sendable {
    let id: Int
    let input: Input
}

private actor SuspensionGate<Input: Sendable, Output: Sendable> {
    nonisolated let starts: AsyncStream<GateCall<Input>>

    private let startContinuation:
        AsyncStream<GateCall<Input>>.Continuation
    private let cancellationMode: GateCancellationMode
    private var nextID = 0
    private var pending: [
        Int: CheckedContinuation<
            Result<Output, any Error>,
            Never
        >
    ] = [:]
    private var cancelledBeforeInstall: Set<Int> = []

    init(
        cancellationMode: GateCancellationMode = .cooperative
    ) {
        let pair = AsyncStream<GateCall<Input>>.makeStream()
        starts = pair.stream
        startContinuation = pair.continuation
        self.cancellationMode = cancellationMode
    }

    func invoke(_ input: Input) async throws -> Output {
        let id = nextID
        nextID += 1
        startContinuation.yield(GateCall(id: id, input: input))

        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancellationMode == .cooperative,
                   cancelledBeforeInstall.remove(id) != nil {
                    continuation.resume(
                        returning:
                            Result<Output, any Error>.failure(
                                CancellationError()
                            )
                    )
                    return
                }
                pending[id] = continuation
            }
        } onCancel: {
            Task {
                await self.cancel(id: id)
            }
        }
        return try result.get()
    }

    func succeed(id: Int, with output: Output) {
        pending.removeValue(forKey: id)?
            .resume(returning: .success(output))
    }

    func fail(
        id: Int,
        with error: TestCoordinatorError
    ) {
        pending.removeValue(forKey: id)?
            .resume(returning: .failure(error))
    }

    func cancelAll() {
        let continuations = Array(pending.values)
        pending.removeAll()
        cancelledBeforeInstall.removeAll()
        for continuation in continuations {
            continuation.resume(
                returning:
                    Result<Output, any Error>.failure(
                        CancellationError()
                    )
            )
        }
        startContinuation.finish()
    }

    private func cancel(id: Int) {
        guard cancellationMode == .cooperative else { return }
        if let continuation = pending.removeValue(forKey: id) {
            continuation.resume(
                returning:
                    Result<Output, any Error>.failure(
                        CancellationError()
                    )
            )
        } else {
            cancelledBeforeInstall.insert(id)
        }
    }
}

private struct MatrixReadCall: Sendable {
    let metadata: SXMMetadata
    let key: MatrixKey
}

private actor TestMatrixReader: SXMMatrixReading {
    private let gate:
        SuspensionGate<MatrixReadCall, Matrix>?
    private let failure: TestCoordinatorError?
    private let fixedMatrix: Matrix?
    private(set) var invocationCount = 0

    init(
        gate: SuspensionGate<MatrixReadCall, Matrix>? = nil,
        failure: TestCoordinatorError? = nil,
        fixedMatrix: Matrix? = nil
    ) {
        self.gate = gate
        self.failure = failure
        self.fixedMatrix = fixedMatrix
    }

    func loadMatrix(
        _ metadata: SXMMetadata,
        key: MatrixKey
    ) async throws -> Matrix {
        invocationCount += 1
        if let failure {
            throw failure
        }
        if let gate {
            return try await gate.invoke(
                MatrixReadCall(metadata: metadata, key: key)
            )
        }
        if let fixedMatrix {
            return fixedMatrix
        }
        let marker = Float(metadata.header["marker"] ?? "1")
            ?? 1
        return Matrix(
            width: 1,
            height: 1,
            values: [marker]
        )
    }
}

private struct ProcessCall: Sendable {
    let matrix: Matrix
    let mode: ProcessingMode
}

private struct ImageCall: Sendable {
    let matrix: Matrix
    let options: RenderOptions
}

private struct HistogramCall: Sendable {
    let matrix: Matrix
    let statistics: MatrixStatistics
    let bins: Int
}

private struct BackendCounts: Equatable, Sendable {
    let process: Int
    let statistics: Int
    let histogram: Int
    let image: Int
}

private actor TestRenderBackend: RenderBackend {
    private let processGate:
        SuspensionGate<ProcessCall, Matrix>?
    private let imageGate:
        SuspensionGate<ImageCall, CGImage>?
    private let histogramGate:
        SuspensionGate<HistogramCall, HistogramDistribution>?
    private let nilStatistics: Bool
    private let failureStage: RenderFailureStage?
    private let processingDelta: Float
    private var histogramFailuresRemaining: Int

    private var processCount = 0
    private var statisticsCount = 0
    private var histogramCount = 0
    private var imageCount = 0
    private var options: [RenderOptions] = []

    init(
        processGate:
            SuspensionGate<ProcessCall, Matrix>? = nil,
        imageGate:
            SuspensionGate<ImageCall, CGImage>? = nil,
        histogramGate:
            SuspensionGate<
                HistogramCall,
                HistogramDistribution
            >? = nil,
        nilStatistics: Bool = false,
        failureStage: RenderFailureStage? = nil,
        histogramFailures: Int = 0,
        processingDelta: Float = 0
    ) {
        self.processGate = processGate
        self.imageGate = imageGate
        self.histogramGate = histogramGate
        self.nilStatistics = nilStatistics
        self.failureStage = failureStage
        self.processingDelta = processingDelta
        histogramFailuresRemaining = histogramFailures
    }

    func process(
        _ matrix: Matrix,
        mode: ProcessingMode
    ) async throws -> Matrix {
        processCount += 1
        if failureStage == .processing {
            throw TestCoordinatorError.stage(.processing)
        }
        if let processGate {
            return try await processGate.invoke(
                ProcessCall(matrix: matrix, mode: mode)
            )
        }
        return Matrix(
            width: matrix.width,
            height: matrix.height,
            values: matrix.values.map { $0 + processingDelta }
        )
    }

    func statistics(
        _ matrix: Matrix
    ) async throws -> MatrixStatistics? {
        statisticsCount += 1
        if failureStage == .statistics {
            throw TestCoordinatorError.stage(.statistics)
        }
        if nilStatistics {
            return nil
        }
        let marker = Double(matrix.values.first ?? 0)
        return MatrixStatistics(
            count: matrix.values.count,
            min: marker,
            max: marker + 1,
            p1: marker,
            p99: marker + 1,
            mean: marker,
            std: 0
        )
    }

    func histogram(
        _ matrix: Matrix,
        statistics: MatrixStatistics,
        bins: Int
    ) async throws -> HistogramDistribution {
        histogramCount += 1
        if histogramFailuresRemaining > 0 {
            histogramFailuresRemaining -= 1
            throw TestCoordinatorError.stage(.histogram)
        }
        if let histogramGate {
            return try await histogramGate.invoke(
                HistogramCall(
                    matrix: matrix,
                    statistics: statistics,
                    bins: bins
                )
            )
        }
        return distribution(bins: bins)
    }

    func image(
        _ matrix: Matrix,
        options: RenderOptions
    ) async throws -> CGImage {
        imageCount += 1
        self.options.append(options)
        if failureStage == .imageRender {
            throw TestCoordinatorError.stage(.imageRender)
        }
        if let imageGate {
            return try await imageGate.invoke(
                ImageCall(matrix: matrix, options: options)
            )
        }
        let marker = max(
            1,
            Int(matrix.values.first ?? 1)
        )
        return makeTestCGImage(width: marker, height: 1)
    }

    func counts() -> BackendCounts {
        BackendCounts(
            process: processCount,
            statistics: statisticsCount,
            histogram: histogramCount,
            image: imageCount
        )
    }

    func imageOptions() -> [RenderOptions] {
        options
    }

    private func distribution(
        bins: Int
    ) -> HistogramDistribution {
        HistogramDistribution(
            bins: bins,
            counts: [bins],
            edges: [0, 1]
        )
    }
}

@MainActor
private struct CoordinatorVisiblePresentation {
    let frame: CoordinatorRenderedFrame
    let metadataID: SXMMetadata.ID
    let filename: String
    let metadataIdentity: String
    let titleIdentity: String

    var imageMarker: CGFloat {
        CGFloat(frame.image.width)
    }
}

@MainActor
private final class CoordinatorProbe {
    private(set) var started:
        [RenderRequestIdentity<SXMMetadata.ID>] = []
    private(set) var images: [CoordinatorRenderedFrame] = []
    private(set) var histograms: [CoordinatorRenderedFrame] = []
    private(set) var failures: [RenderFailure] = []
    private(set) var begunWork: [RenderCoordinatorWorkID] = []
    private(set) var endedWork: Set<RenderCoordinatorWorkID> = []
    private(set) var visiblePresentation:
        CoordinatorVisiblePresentation?

    private let metadataByID: [SXMMetadata.ID: SXMMetadata]

    private var imageWaiters: [
        (Int, CheckedContinuation<Void, Never>)
    ] = []
    private var histogramWaiters: [
        (Int, CheckedContinuation<Void, Never>)
    ] = []
    private var failureWaiters: [
        (Int, CheckedContinuation<Void, Never>)
    ] = []
    private var endWaiters: [
        RenderCoordinatorWorkID:
            [CheckedContinuation<Void, Never>]
    ] = [:]

    init(metadata: [SXMMetadata] = []) {
        metadataByID = Dictionary(
            uniqueKeysWithValues: metadata.map { ($0.id, $0) }
        )
    }

    var hooks: RenderCoordinatorTestHooks {
        RenderCoordinatorTestHooks(
            didBegin: { [weak self] workID in
                self?.didBegin(workID)
            },
            didEnd: { [weak self] workID in
                self?.didEnd(workID)
            }
        )
    }

    func record(_ event: RenderCoordinatorEvent) {
        switch event {
        case .started(let request, _):
            started.append(request)
            visiblePresentation = nil
        case .imageReady(let frame):
            images.append(frame)
            publishVisiblePresentation(frame)
            resolveImageWaiters()
        case .histogramReady(let frame):
            histograms.append(frame)
            publishVisiblePresentation(frame)
            resolveHistogramWaiters()
        case .failed(let failure):
            failures.append(failure)
            visiblePresentation = nil
            resolveFailureWaiters()
        case .cleared:
            visiblePresentation = nil
            break
        }
    }

    func waitForImages(_ count: Int) async {
        guard images.count < count else { return }
        await withCheckedContinuation { continuation in
            imageWaiters.append((count, continuation))
        }
    }

    func waitForHistograms(_ count: Int) async {
        guard histograms.count < count else { return }
        await withCheckedContinuation { continuation in
            histogramWaiters.append((count, continuation))
        }
    }

    func waitForFailures(_ count: Int) async {
        guard failures.count < count else { return }
        await withCheckedContinuation { continuation in
            failureWaiters.append((count, continuation))
        }
    }

    func waitUntilEnded(_ workID: RenderCoordinatorWorkID) async {
        guard !endedWork.contains(workID) else { return }
        await withCheckedContinuation { continuation in
            endWaiters[workID, default: []].append(continuation)
        }
    }

    private func didBegin(_ workID: RenderCoordinatorWorkID) {
        begunWork.append(workID)
    }

    private func didEnd(_ workID: RenderCoordinatorWorkID) {
        endedWork.insert(workID)
        let waiters = endWaiters.removeValue(forKey: workID) ?? []
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func resolveImageWaiters() {
        let ready = imageWaiters.filter { $0.0 <= images.count }
        imageWaiters.removeAll { $0.0 <= images.count }
        for (_, waiter) in ready {
            waiter.resume()
        }
    }

    private func resolveHistogramWaiters() {
        let ready = histogramWaiters.filter {
            $0.0 <= histograms.count
        }
        histogramWaiters.removeAll {
            $0.0 <= histograms.count
        }
        for (_, waiter) in ready {
            waiter.resume()
        }
    }

    private func resolveFailureWaiters() {
        let ready = failureWaiters.filter {
            $0.0 <= failures.count
        }
        failureWaiters.removeAll {
            $0.0 <= failures.count
        }
        for (_, waiter) in ready {
            waiter.resume()
        }
    }

    private func publishVisiblePresentation(
        _ frame: CoordinatorRenderedFrame
    ) {
        guard let metadata = metadataByID[frame.request.fileID] else {
            return
        }
        visiblePresentation = CoordinatorVisiblePresentation(
            frame: frame,
            metadataID: metadata.id,
            filename: metadata.filename,
            metadataIdentity:
                metadata.header["identity"] ?? metadata.filename,
            titleIdentity: metadata.filename
        )
    }
}

private func metadata(
    id: UUID = UUID(),
    marker: Int = 1,
    filename: String? = nil
) -> SXMMetadata {
    let filename = filename ?? "coordinator-\(marker).sxm"
    return SXMMetadata(
        id: id,
        path: URL(
            fileURLWithPath: "/tmp/\(filename)"
        ),
        filename: filename,
        header: [
            "marker": String(marker),
            "identity": filename,
        ],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 100),
        pixels: (width: 1, height: 1),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: nil,
        zControllerOn: nil,
        channels: [
            SXMChannel(
                name: "Z",
                unit: "m",
                directions: [.fwd, .bwd],
                kind: .topography
            ),
        ],
        defaultChannel: "Z"
    )
}

private func renderConfiguration(
    direction: ScanDirection = .fwd,
    processing: ProcessingMode = .raw,
    palette: PaletteName = .ember,
    invert: Bool = false,
    bins: Int = 256,
    scale: RenderScaleRequest = .automatic
) -> SelectedRenderConfiguration {
    SelectedRenderConfiguration(
        channel: "Z",
        direction: direction,
        processing: processing,
        palette: palette,
        invert: invert,
        histogramBins: bins,
        scale: scale
    )
}

@MainActor
private func coordinator(
    reader: any SXMMatrixReading,
    backend: any RenderBackend,
    probe: CoordinatorProbe,
    byteLimit: Int = 1_024
) -> RenderCoordinator {
    let coordinator = RenderCoordinator(
        matrixReader: reader,
        backend: backend,
        makeMatrixCache: {
            MatrixLoadCache(byteLimit: byteLimit)
        },
        testHooks: probe.hooks
    )
    coordinator.onEvent = { [weak probe] event in
        probe?.record(event)
    }
    return coordinator
}

private func histogramDistribution(
    bins: Int
) -> HistogramDistribution {
    HistogramDistribution(
        bins: bins,
        counts: [bins],
        edges: [0, 1]
    )
}

@Test
@MainActor
func rapidImageChangesUseOneProcessingPipelineAndPublishNewest()
    async throws
{
    let processGate =
        SuspensionGate<ProcessCall, Matrix>(
            cancellationMode: .ignore
        )
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(processGate: processGate)
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    var processStarts = processGate.starts.makeAsyncIterator()
    let file = metadata(marker: 7)

    _ = coordinator.render(
        file: file,
        configuration: renderConfiguration()
    )
    let processCall = try #require(await processStarts.next())

    var newest: RenderRequestIdentity<SXMMetadata.ID>?
    var newestConfiguration = renderConfiguration()
    for index in 1..<100 {
        newestConfiguration = renderConfiguration(
            palette: index.isMultiple(of: 2) ? .gray : .ember,
            invert: !index.isMultiple(of: 2),
            scale: .locked(
                min: Double(index),
                max: Double(index + 10)
            )
        )
        newest = coordinator.render(
            file: file,
            configuration: newestConfiguration
        )
    }

    await processGate.succeed(
        id: processCall.id,
        with: processCall.input.matrix
    )
    await probe.waitForImages(1)

    let expected = try #require(newest)
    let frame = try #require(probe.images.last)
    #expect(probe.started.count == 100)
    #expect(Set(probe.started.map(\.requestID)).count == 100)
    #expect(probe.images.count == 1)
    #expect(frame.request == expected)
    #expect(frame.configuration == newestConfiguration)
    #expect(await reader.invocationCount == 1)
    #expect(
        await backend.counts()
            == BackendCounts(
                process: 1,
                statistics: 1,
                histogram: 1,
                image: 1
            )
    )
    let options = try #require(await backend.imageOptions().last)
    #expect(options.vmin == 99)
    #expect(options.vmax == 109)
}

@Test
@MainActor
func au1110419ToAu1110420LateRenderNeverPublishesStaleIdentity()
    async throws
{
    let firstFilename = "Au1110419"
    let secondFilename = "Au1110420"
    let firstMarker = 419
    let secondMarker = 420
    let first = metadata(
        marker: firstMarker,
        filename: firstFilename
    )
    let second = metadata(
        marker: secondMarker,
        filename: secondFilename
    )
    let processGate = SuspensionGate<ProcessCall, Matrix>(
        cancellationMode: .ignore
    )
    let imageGate = SuspensionGate<ImageCall, CGImage>()
    let histogramGate = SuspensionGate<
        HistogramCall,
        HistogramDistribution
    >()
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(
        processGate: processGate,
        imageGate: imageGate,
        histogramGate: histogramGate
    )
    let probe = CoordinatorProbe(metadata: [first, second])
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    var processStarts = processGate.starts.makeAsyncIterator()
    var imageStarts = imageGate.starts.makeAsyncIterator()
    var histogramStarts = histogramGate.starts.makeAsyncIterator()
    var requests: [RenderRequestIdentity<SXMMetadata.ID>] = []
    var processCalls: [GateCall<ProcessCall>] = []

    for index in 0..<100 {
        let file = index.isMultiple(of: 2) ? first : second
        requests.append(
            coordinator.render(
                file: file,
                configuration: renderConfiguration()
            )
        )
        processCalls.append(
            try #require(await processStarts.next())
        )
    }

    let expectedRequest = try #require(requests.last)
    let newestProcess = try #require(processCalls.last)
    #expect(expectedRequest.fileID == second.id)
    #expect(
        newestProcess.input.matrix.values
            == [Float(secondMarker)]
    )

    await processGate.succeed(
        id: newestProcess.id,
        with: newestProcess.input.matrix
    )
    let imageCall = try #require(await imageStarts.next())
    let histogramCall = try #require(await histogramStarts.next())
    #expect(
        imageCall.input.matrix.values == [Float(secondMarker)]
    )
    #expect(
        histogramCall.input.matrix.values == [Float(secondMarker)]
    )
    #expect(histogramCall.input.statistics.min == Double(secondMarker))
    #expect(histogramCall.input.statistics.mean == Double(secondMarker))

    await imageGate.succeed(
        id: imageCall.id,
        with: makeTestCGImage(width: secondMarker, height: 1)
    )
    await probe.waitForImages(1)
    await histogramGate.succeed(
        id: histogramCall.id,
        with: HistogramDistribution(
            bins: histogramCall.input.bins,
            counts: [secondMarker],
            edges: [
                Double(secondMarker),
                Double(secondMarker + 1),
            ]
        )
    )
    await probe.waitForHistograms(1)

    for call in processCalls.dropLast().reversed() {
        await processGate.succeed(
            id: call.id,
            with: call.input.matrix
        )
    }
    let processingWork = probe.begunWork.filter {
        if case .processing = $0 { true } else { false }
    }
    for workID in processingWork {
        await probe.waitUntilEnded(workID)
    }

    let finalFrame = try #require(probe.histograms.last)
    let finalStats = try #require(finalFrame.stats)
    let visible = try #require(probe.visiblePresentation)

    #expect(probe.started.count == 100)
    #expect(Set(probe.started.map(\.requestID)).count == 100)
    #expect(probe.started.first?.fileID == first.id)
    #expect(probe.started.last?.fileID == second.id)
    #expect(
        probe.started.filter { $0.fileID == first.id }.count == 50
    )
    #expect(
        probe.started.filter { $0.fileID == second.id }.count == 50
    )
    #expect(processingWork.count == 100)
    #expect(probe.images.count == 1)
    #expect(probe.histograms.count == 1)
    #expect(probe.failures.isEmpty)
    #expect(
        probe.images.allSatisfy {
            $0.request.fileID == second.id
                && $0.image.width == secondMarker
        }
    )
    #expect(
        probe.histograms.allSatisfy {
            $0.request.fileID == second.id
                && $0.stats?.min == Double(secondMarker)
                && $0.stats?.mean == Double(secondMarker)
                && $0.stats?.hist == [secondMarker]
        }
    )
    #expect(finalFrame.request == expectedRequest)
    #expect(finalFrame.request.fileID == second.id)
    #expect(finalFrame.image.width == secondMarker)
    #expect(finalStats.statistics.min == Double(secondMarker))
    #expect(finalStats.statistics.mean == Double(secondMarker))
    #expect(finalStats.distribution.counts == [secondMarker])
    #expect(
        finalStats.distribution.edges
            == [
                Double(secondMarker),
                Double(secondMarker + 1),
            ]
    )
    #expect(visible.frame.request == expectedRequest)
    #expect(visible.metadataID == second.id)
    #expect(visible.filename == secondFilename)
    #expect(visible.metadataIdentity == secondFilename)
    #expect(visible.titleIdentity == secondFilename)
    #expect(visible.imageMarker == CGFloat(secondMarker))
    #expect(
        await backend.counts()
            == BackendCounts(
                process: 100,
                statistics: 1,
                histogram: 1,
                image: 1
            )
    )
}

@Test
@MainActor
func nilStatisticsAreMemoizedAndAlwaysResolveImageBounds()
    async throws
{
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(nilStatistics: true)
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    let file = metadata()
    let configurations = [
        renderConfiguration(),
        renderConfiguration(palette: .gray),
        renderConfiguration(invert: true),
        renderConfiguration(
            palette: .gray,
            scale: .locked(min: nil, max: nil)
        ),
    ]

    for (index, configuration) in configurations.enumerated() {
        coordinator.render(
            file: file,
            configuration: configuration
        )
        await probe.waitForImages(index + 1)
    }

    #expect(
        await backend.counts()
            == BackendCounts(
                process: 1,
                statistics: 1,
                histogram: 0,
                image: 4
            )
    )
    #expect(await reader.invocationCount == 1)
    let options = await backend.imageOptions()
    #expect(options.count == 4)
    #expect(options.allSatisfy { $0.vmin == 0 && $0.vmax == 1 })
    #expect(probe.images.allSatisfy { $0.stats == nil })
}

@Test
@MainActor
func binChangesOnlyRebinAndLateHistogramsCannotOverwriteLatest()
    async throws
{
    let histogramGate =
        SuspensionGate<
            HistogramCall,
            HistogramDistribution
        >(cancellationMode: .ignore)
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(
        histogramGate: histogramGate
    )
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    let file = metadata()
    var starts = histogramGate.starts.makeAsyncIterator()

    let imageRequest = coordinator.render(
        file: file,
        configuration: renderConfiguration()
    )
    let initial = try #require(await starts.next())
    await probe.waitForImages(1)
    await histogramGate.succeed(
        id: initial.id,
        with: histogramDistribution(bins: initial.input.bins)
    )
    await probe.waitForHistograms(1)

    var staleCalls: [GateCall<HistogramCall>] = []
    for bins in [64, 512] {
        coordinator.updateHistogram(
            fileID: file.id,
            configuration: renderConfiguration(bins: bins)
        )
        staleCalls.append(
            try #require(await starts.next())
        )
    }
    coordinator.updateHistogram(
        fileID: file.id,
        configuration: renderConfiguration(bins: 1_024)
    )
    let latestCall = try #require(await starts.next())
    let histogramWork = probe.begunWork.filter {
        if case .histogram = $0 { true } else { false }
    }

    await histogramGate.succeed(
        id: latestCall.id,
        with: histogramDistribution(bins: 1_024)
    )
    await probe.waitForHistograms(2)
    for call in staleCalls.reversed() {
        await histogramGate.succeed(
            id: call.id,
            with: histogramDistribution(bins: call.input.bins)
        )
    }
    for workID in histogramWork {
        await probe.waitUntilEnded(workID)
    }

    #expect(probe.histograms.count == 2)
    #expect(probe.histograms.last?.stats?.bins == 1_024)
    #expect(probe.histograms.last?.request == imageRequest)
    #expect(
        await backend.counts()
            == BackendCounts(
                process: 1,
                statistics: 1,
                histogram: 4,
                image: 1
            )
    )
}

@Test
@MainActor
func histogramFailureKeepsImageAndAllowsSameBinsRetry()
    async throws
{
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(histogramFailures: 1)
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    let file = metadata()

    coordinator.render(
        file: file,
        configuration: renderConfiguration()
    )
    await probe.waitForImages(1)
    let firstHistogramWork = try #require(
        probe.begunWork.first {
            if case .histogram = $0 { true } else { false }
        }
    )
    await probe.waitUntilEnded(firstHistogramWork)

    coordinator.updateHistogram(
        fileID: file.id,
        configuration: renderConfiguration()
    )
    await probe.waitForHistograms(1)

    #expect(probe.images.count == 1)
    #expect(probe.failures.isEmpty)
    #expect(probe.histograms.last?.stats?.bins == 256)
    #expect(
        await backend.counts()
            == BackendCounts(
                process: 1,
                statistics: 1,
                histogram: 2,
                image: 1
            )
    )
}

@Test
@MainActor
func staleHistogramUpdateCannotCancelCurrentFileWork()
    async throws
{
    let histogramGate =
        SuspensionGate<
            HistogramCall,
            HistogramDistribution
        >()
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(
        histogramGate: histogramGate
    )
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    let currentFile = metadata(marker: 2)
    let staleFile = metadata(marker: 1)
    var starts = histogramGate.starts.makeAsyncIterator()

    coordinator.render(
        file: currentFile,
        configuration: renderConfiguration()
    )
    let call = try #require(await starts.next())
    await probe.waitForImages(1)
    let workID = try #require(
        probe.begunWork.first {
            if case .histogram = $0 { true } else { false }
        }
    )

    coordinator.updateHistogram(
        fileID: staleFile.id,
        configuration: renderConfiguration(bins: 512)
    )
    await histogramGate.succeed(
        id: call.id,
        with: histogramDistribution(bins: call.input.bins)
    )
    await probe.waitUntilEnded(workID)

    #expect(probe.histograms.count == 1)
    #expect(probe.histograms.first?.request.fileID == currentFile.id)
    #expect(probe.histograms.first?.stats?.bins == 256)
}

@Test
@MainActor
func beginDatasetRejectsAnImageThatIgnoresCancellation()
    async throws
{
    let imageGate =
        SuspensionGate<ImageCall, CGImage>(
            cancellationMode: .ignore
        )
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(imageGate: imageGate)
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    var starts = imageGate.starts.makeAsyncIterator()

    let oldRequest = coordinator.render(
        file: metadata(),
        configuration: renderConfiguration()
    )
    let oldCall = try #require(await starts.next())
    coordinator.beginDataset(revision: UUID())

    await imageGate.succeed(
        id: oldCall.id,
        with: makeTestCGImage(width: 99, height: 1)
    )
    await probe.waitUntilEnded(.image(oldRequest.requestID))

    #expect(probe.images.isEmpty)
    #expect(probe.histograms.isEmpty)
    #expect(probe.failures.isEmpty)
}

@Test(
    arguments: [
        RenderFailureStage.matrixLoad,
        .processing,
        .statistics,
        .imageRender,
    ]
)
@MainActor
func stageFailuresAreAttributedToTheActiveRequest(
    stage: RenderFailureStage
) async throws {
    let reader = TestMatrixReader(
        failure: stage == .matrixLoad
            ? .stage(.matrixLoad)
            : nil
    )
    let backend = TestRenderBackend(
        failureStage: stage == .matrixLoad ? nil : stage
    )
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )

    let request = coordinator.render(
        file: metadata(),
        configuration: renderConfiguration()
    )
    await probe.waitForFailures(1)

    let failure = try #require(probe.failures.first)
    #expect(probe.failures.count == 1)
    #expect(failure.request == request)
    #expect(failure.stage == stage)
    #expect(failure.message.contains("Injected"))
    #expect(probe.images.isEmpty)
}

@Test
@MainActor
func matrixNotFoundUsesFriendlyDirectionMessage() async throws {
    let file = metadata()
    let reader = MatrixNotFoundReader()
    let backend = TestRenderBackend()
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )

    coordinator.render(
        file: file,
        configuration: renderConfiguration(direction: .bwd)
    )
    await probe.waitForFailures(1)

    let failure = try #require(probe.failures.first)
    #expect(failure.stage == .matrixLoad)
    #expect(
        failure.message
            == "Direction is not available for this channel."
    )
}

private struct MatrixNotFoundReader: SXMMatrixReading {
    func loadMatrix(
        _ metadata: SXMMetadata,
        key: MatrixKey
    ) async throws -> Matrix {
        throw SXMParserError.matrixNotFound(
            metadata.path,
            channel: key.channel,
            direction: key.direction
        )
    }
}

@Test
@MainActor
func staleOrdinaryImageFailureCannotClearNewerFrame()
    async throws
{
    let imageGate =
        SuspensionGate<ImageCall, CGImage>(
            cancellationMode: .ignore
        )
    let reader = TestMatrixReader()
    let backend = TestRenderBackend(imageGate: imageGate)
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    var starts = imageGate.starts.makeAsyncIterator()
    let firstFile = metadata(marker: 1)
    let secondFile = metadata(marker: 2)

    let firstRequest = coordinator.render(
        file: firstFile,
        configuration: renderConfiguration()
    )
    let firstCall = try #require(await starts.next())
    let secondRequest = coordinator.render(
        file: secondFile,
        configuration: renderConfiguration()
    )
    let secondCall = try #require(await starts.next())

    await imageGate.succeed(
        id: secondCall.id,
        with: makeTestCGImage(width: 2, height: 1)
    )
    await probe.waitForImages(1)
    await imageGate.fail(
        id: firstCall.id,
        with: .stage(.imageRender)
    )
    await probe.waitUntilEnded(.image(firstRequest.requestID))

    #expect(probe.images.count == 1)
    #expect(probe.images.first?.request == secondRequest)
    #expect(probe.failures.isEmpty)
}

@Test
@MainActor
func renderAndExternalMatrixAccessShareTheMatrixCache()
    async throws
{
    let reader = TestMatrixReader()
    let backend = TestRenderBackend()
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )
    let file = metadata(marker: 8)
    let key = MatrixKey(channel: "Z", direction: .fwd)

    coordinator.render(
        file: file,
        configuration: renderConfiguration()
    )
    await probe.waitForImages(1)
    let cached = try await coordinator.matrix(
        for: file,
        key: key
    )

    #expect(cached.values == [8])
    #expect(await reader.invocationCount == 1)

    coordinator.beginDataset(revision: UUID())
    let reloaded = try await coordinator.matrix(
        for: file,
        key: key
    )
    #expect(reloaded.values == [8])
    #expect(await reader.invocationCount == 2)
}

@Test
@MainActor
func ephemeralMatrixLoadsThroughCoordinatorDoNotEvictPrimaryViewerMatrix()
    async throws
{
    let reader = TestMatrixReader()
    let backend = TestRenderBackend()
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe,
        byteLimit: 4
    )
    let primaryFile = metadata(marker: 42, filename: "primary.sxm")
    let key = MatrixKey(channel: "Z", direction: .fwd)

    coordinator.render(
        file: primaryFile,
        configuration: renderConfiguration()
    )
    await probe.waitForImages(1)
    #expect(await reader.invocationCount == 1)

    for index in 0..<50 {
        let thumbFile = metadata(
            marker: index + 100,
            filename: "thumb-\(index).sxm"
        )
        let matrix = try await coordinator.matrix(
            for: thumbFile,
            key: key,
            priority: .utility,
            cachePolicy: .ephemeral
        )
        #expect(matrix.values == [Float(index + 100)])
    }
    #expect(await reader.invocationCount == 51)

    let cachedPrimary = try await coordinator.matrix(
        for: primaryFile,
        key: key
    )
    #expect(cachedPrimary.values == [42])
    #expect(await reader.invocationCount == 51)
}

@Test
@MainActor
func coordinatorPrimaryMatrixJoinPromotesInFlightEphemeralLoad()
    async throws
{
    let readGate = SuspensionGate<MatrixReadCall, Matrix>()
    let reader = TestMatrixReader(gate: readGate)
    let backend = TestRenderBackend()
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe,
        byteLimit: 4
    )
    var readStarts = readGate.starts.makeAsyncIterator()
    let promotedFile = metadata(marker: 77, filename: "promoted.sxm")
    let key = MatrixKey(channel: "Z", direction: .fwd)

    let ephemeralTask = Task(priority: .utility) {
        try await coordinator.matrix(
            for: promotedFile,
            key: key,
            priority: .utility,
            cachePolicy: .ephemeral
        )
    }
    let readCall = try #require(await readStarts.next())
    let cacheKey = MatrixCacheKey(
        datasetRevision: coordinator.datasetRevision,
        fileID: promotedFile.id,
        path: promotedFile.path,
        modifiedTime: promotedFile.modifiedTime,
        matrixKey: key
    )
    #expect(await coordinator.matrixCache.activeCachePolicy(for: cacheKey) == .ephemeral)

    let primaryTask = Task(priority: .userInitiated) {
        try await coordinator.matrix(
            for: promotedFile,
            key: key,
            priority: .userInitiated,
            cachePolicy: .primary
        )
    }
    var joined = false
    for _ in 0..<2_000 {
        if await coordinator.matrixCache.activeWaiterCount(for: cacheKey) == 2,
           await coordinator.matrixCache.activeCachePolicy(for: cacheKey) == .primary {
            joined = true
            break
        }
        await Task.yield()
    }
    #expect(joined)

    await readGate.succeed(
        id: readCall.id,
        with: Matrix(width: 1, height: 1, values: [77])
    )
    let ephemeralMatrix = try await ephemeralTask.value
    let primaryMatrix = try await primaryTask.value
    #expect(ephemeralMatrix.values == [77])
    #expect(primaryMatrix.values == [77])
    #expect(await reader.invocationCount == 1)

    // Subsequent ephemeral traffic must not evict the promoted primary entry.
    let otherFile = metadata(marker: 88, filename: "other-thumb.sxm")
    let otherTask = Task(priority: .utility) {
        try await coordinator.matrix(
            for: otherFile,
            key: key,
            priority: .utility,
            cachePolicy: .ephemeral
        )
    }
    let otherCall = try #require(await readStarts.next())
    await readGate.succeed(
        id: otherCall.id,
        with: Matrix(width: 1, height: 1, values: [88])
    )
    _ = try await otherTask.value
    #expect(await reader.invocationCount == 2)

    let cachedPromoted = try await coordinator.matrix(
        for: promotedFile,
        key: key
    )
    #expect(cachedPromoted.values == [77])
    #expect(await reader.invocationCount == 2)
}

@Test
@MainActor
func beginDatasetIsolatesSharedMatrixCacheAcrossWindows() async throws {
    let sharedCache = MatrixLoadCache(byteLimit: 4_096)
    let readGate = SuspensionGate<MatrixReadCall, Matrix>()
    let readerA = TestMatrixReader(gate: readGate)
    let readerB = TestMatrixReader()
    let probeA = CoordinatorProbe()
    let probeB = CoordinatorProbe()

    let coordinatorA = RenderCoordinator(
        matrixReader: readerA,
        backend: TestRenderBackend(),
        makeMatrixCache: { sharedCache },
        testHooks: probeA.hooks
    )
    coordinatorA.onEvent = { [weak probeA] event in
        probeA?.record(event)
    }
    let coordinatorB = RenderCoordinator(
        matrixReader: readerB,
        backend: TestRenderBackend(),
        makeMatrixCache: { sharedCache },
        testHooks: probeB.hooks
    )
    coordinatorB.onEvent = { [weak probeB] event in
        probeB?.record(event)
    }

    var readStarts = readGate.starts.makeAsyncIterator()
    let fileA1 = metadata(marker: 11, filename: "winA-1.sxm")
    let fileA2 = metadata(marker: 22, filename: "winA-2.sxm")
    let fileB = metadata(marker: 33, filename: "winB.sxm")
    let zKey = MatrixKey(channel: "Z", direction: .fwd)

    // Window A caches fileA1 and has an active in-flight load for fileA2.
    let cachedLoadA1 = Task {
        try await coordinatorA.matrix(for: fileA1, key: zKey)
    }
    let callA1 = try #require(await readStarts.next())
    await readGate.succeed(
        id: callA1.id,
        with: Matrix(width: 1, height: 1, values: [11])
    )
    _ = try await cachedLoadA1.value

    let inFlightLoadA2 = Task {
        try await coordinatorA.matrix(for: fileA2, key: zKey)
    }
    let callA2 = try #require(await readStarts.next())

    // Window B begins a new dataset on the shared MatrixLoadCache -> must NOT evict or cancel Window A!
    coordinatorB.beginDataset(revision: UUID())
    _ = try await coordinatorB.matrix(for: fileB, key: zKey)
    coordinatorB.beginDataset(revision: UUID())

    await Task.yield()
    try? await Task.sleep(for: .milliseconds(10))

    // Window A's cached matrix hits without a second read, and in-flight load completes cleanly.
    let cacheHitA1 = try await coordinatorA.matrix(for: fileA1, key: zKey)
    #expect(cacheHitA1.values == [11])

    await readGate.succeed(
        id: callA2.id,
        with: Matrix(width: 1, height: 1, values: [22])
    )
    let loadedA2 = try await inFlightLoadA2.value
    #expect(loadedA2.values == [22])
    #expect(await readerA.invocationCount == 2)
}

private actor MutableValueMatrixReader: SXMMatrixReading {
    var currentValue: Float

    init(initialValue: Float) {
        currentValue = initialValue
    }

    func setValue(_ value: Float) {
        currentValue = value
    }

    func loadMatrix(
        _ metadata: SXMMetadata,
        key: MatrixKey
    ) async throws -> Matrix {
        Matrix(width: 1, height: 1, values: [currentValue])
    }
}

@Test
@MainActor
func renderReprocessesWhenModifiedTimeChangesOrPathIsInvalidated() async throws {
    let reader = MutableValueMatrixReader(initialValue: 10)
    let backend = TestRenderBackend()
    let probe = CoordinatorProbe()
    let coordinator = coordinator(
        reader: reader,
        backend: backend,
        probe: probe
    )

    let sharedID = UUID()
    let path = URL(fileURLWithPath: "/tmp/reprocess-test.sxm")
    let fileV1 = SXMMetadata(
        id: sharedID,
        path: path,
        filename: "reprocess-test.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 100),
        pixels: (width: 1, height: 1),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: nil,
        zControllerOn: nil,
        channels: [
            SXMChannel(
                name: "Z",
                unit: "m",
                directions: [.fwd],
                kind: .topography
            ),
        ],
        defaultChannel: "Z"
    )
    let config = renderConfiguration()

    let req1 = coordinator.render(file: fileV1, configuration: config)
    await probe.waitForImages(1)
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: req1.processedKey) == 10)

    // 1. Same fileID, updated modifiedTime -> ProcessedRenderKey misses and loads new value.
    await reader.setValue(42)
    let fileV2 = SXMMetadata(
        id: sharedID,
        path: path,
        filename: "reprocess-test.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 200),
        pixels: (width: 1, height: 1),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: nil,
        zControllerOn: nil,
        channels: fileV1.channels,
        defaultChannel: "Z"
    )
    let req2 = coordinator.render(file: fileV2, configuration: config)
    #expect(req1.processedKey != req2.processedKey)
    await probe.waitForImages(2)
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: req2.processedKey) == 42)

    // 2. Invalidating an unrelated path leaves req2's processed cache and frame intact.
    await coordinator.invalidate(forStandardizedPath: "/tmp/unrelated.sxm")
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: req2.processedKey) == 42)

    // 3. Same modifiedTime overwrite invalidated via invalidate(forStandardizedPath:) reprocesses cleanly.
    await reader.setValue(99)
    await coordinator.invalidate(forStandardizedPath: path.standardizedFileURL.path)
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: req2.processedKey) == nil)
    let req3 = coordinator.render(file: fileV2, configuration: config)
    await probe.waitForImages(3)
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: req3.processedKey) == 99)
}
