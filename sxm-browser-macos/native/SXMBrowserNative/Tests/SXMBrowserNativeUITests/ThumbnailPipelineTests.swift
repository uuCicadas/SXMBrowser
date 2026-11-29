import AppKit
import Foundation
import Observation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import Testing
@testable import SXMBrowserNativeUI

@MainActor
private final class ThumbnailPipelineHarness {
    var startedOrder: [String] = []
    var renderCount = 0
    private var slotContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var activeWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    func waitUntilStarted(_ filename: String) async {
        if slotContinuations[filename] != nil || startedOrder.contains(filename) {
            return
        }
        await withCheckedContinuation { continuation in
            activeWaiters[filename] = continuation
        }
    }

    func recordStart(_ filename: String) async {
        renderCount += 1
        startedOrder.append(filename)
        await withCheckedContinuation { continuation in
            slotContinuations[filename] = continuation
            activeWaiters.removeValue(forKey: filename)?.resume()
        }
    }

    func finish(_ filename: String) {
        slotContinuations.removeValue(forKey: filename)?.resume()
    }
}

@MainActor
@Test
func thumbnailPipelineProcessesWaitingViewportRequestsLIFO() async {
    let harness = ThumbnailPipelineHarness()
    let pipeline = ThumbnailPipeline(concurrencyLimit: 4) { file, _, _, _, _, _ in
        await harness.recordStart(file.filename)
        return makeTestImage()
    }

    let initialFiles = (1...4).map { makeTestSXM(filename: "init_\($0).sxm") }
    let queuedFiles = ["q1.sxm", "q2.sxm", "q3.sxm", "q4.sxm"].map {
        makeTestSXM(filename: $0)
    }

    let initialTasks = initialFiles.map { file in
        Task { @MainActor in
            await pipeline.thumbnail(
                for: file,
                channel: "Z",
                direction: .fwd,
                processing: .planeLinear,
                palette: .duskViolet,
                invert: false
            )
        }
    }
    for file in initialFiles {
        await harness.waitUntilStarted(file.filename)
    }

    // Queue q1 -> q2 -> q3 -> q4 deterministically while all 4 limiter slots are occupied.
    var queuedTasks: [Task<NSImage?, Never>] = []
    for (index, file) in queuedFiles.enumerated() {
        let task = Task { @MainActor in
            await pipeline.thumbnail(
                for: file,
                channel: "Z",
                direction: .fwd,
                processing: .planeLinear,
                palette: .duskViolet,
                invert: false
            )
        }
        queuedTasks.append(task)
        let targetWaiterCount = index + 1
        for _ in 0..<200 {
            if await pipeline.waitingCount == targetWaiterCount {
                break
            }
            await Task.yield()
        }
        #expect(await pipeline.waitingCount == targetWaiterCount)
    }

    // Release 1 initial slot at a time so each queued item wakes deterministically in LIFO order.
    let expectedWakeOrder = ["q4.sxm", "q3.sxm", "q2.sxm", "q1.sxm"]
    for (index, expectedName) in expectedWakeOrder.enumerated() {
        harness.finish(initialFiles[index].filename)
        await harness.waitUntilStarted(expectedName)
    }
    for name in expectedWakeOrder {
        harness.finish(name)
    }

    for task in initialTasks {
        _ = await task.value
    }
    for task in queuedTasks {
        _ = await task.value
    }

    let queuedStarted = Array(harness.startedOrder.suffix(4))
    #expect(queuedStarted == expectedWakeOrder)
}

@MainActor
@Test
func thumbnailPipelineDeduplicatesAndCancelsOnlyWhenAllWaitersCancel() async {
    let harness = ThumbnailPipelineHarness()
    let cancellationObserved = LockedFlag()
    let pipeline = ThumbnailPipeline(concurrencyLimit: 4) { file, _, _, _, _, _ in
        await harness.recordStart(file.filename)
        if Task.isCancelled {
            cancellationObserved.trigger()
            return nil
        }
        return makeTestImage()
    }

    let sharedFile = makeTestSXM(filename: "shared.sxm")
    let waiter1 = Task { @MainActor in
        await pipeline.thumbnail(
            for: sharedFile,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
    }
    let waiter2 = Task { @MainActor in
        await pipeline.thumbnail(
            for: sharedFile,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
    }

    await harness.waitUntilStarted("shared.sxm")
    #expect(harness.renderCount == 1)

    // Cancelling waiter 1 must leave the shared task alive for waiter 2.
    waiter1.cancel()
    await Task.yield()
    harness.finish("shared.sxm")

    let image1 = await waiter1.value
    let image2 = await waiter2.value
    #expect(image1 == nil)
    #expect(image2 != nil)
    #expect(!cancellationObserved.isTriggered)

    // Cancelling all waiters must cancel the underlying task.
    let cancelledFile = makeTestSXM(filename: "cancelled.sxm")
    let singleWaiter = Task { @MainActor in
        await pipeline.thumbnail(
            for: cancelledFile,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
    }
    await harness.waitUntilStarted("cancelled.sxm")
    singleWaiter.cancel()
    await Task.yield()
    harness.finish("cancelled.sxm")

    let cancelledResult = await singleWaiter.value
    #expect(cancelledResult == nil)
    #expect(cancellationObserved.isTriggered)
}

@MainActor
@Test
func thumbnailPipelineInvalidateAllEvictsCachedImages() async {
    var renderCount = 0
    let pipeline = ThumbnailPipeline(concurrencyLimit: 4) { _, _, _, _, _, _ in
        renderCount += 1
        return makeTestImage()
    }

    let file = makeTestSXM(filename: "cache_test.sxm")
    let first = await pipeline.thumbnail(
        for: file,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(first != nil)
    #expect(renderCount == 1)

    let second = await pipeline.thumbnail(
        for: file,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(second != nil)
    #expect(renderCount == 1)

    pipeline.invalidateAll()

    let third = await pipeline.thumbnail(
        for: file,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(third != nil)
    #expect(renderCount == 2)
}

@MainActor
private final class RetryAttemptProbe {
    var attemptsByFilename: [String: Int] = [:]
    var cancelledAttemptsByFilename: [String: Int] = [:]
    private var pausedContinuations: [String: CheckedContinuation<Void, Never>] = [:]
    private var startWaiters: [String: CheckedContinuation<Void, Never>] = [:]

    func beginAttempt(for filename: String, pauseOnAttempt targetAttempt: Int?) async -> Int {
        let attempt = (attemptsByFilename[filename] ?? 0) + 1
        attemptsByFilename[filename] = attempt
        if targetAttempt == attempt {
            await withCheckedContinuation { continuation in
                pausedContinuations[filename] = continuation
                startWaiters.removeValue(forKey: filename)?.resume()
            }
        }
        if Task.isCancelled {
            cancelledAttemptsByFilename[filename, default: 0] += 1
        }
        return attempt
    }

    func waitUntilPaused(_ filename: String) async {
        if pausedContinuations[filename] != nil { return }
        await withCheckedContinuation { continuation in
            startWaiters[filename] = continuation
        }
    }

    func resume(_ filename: String) {
        pausedContinuations.removeValue(forKey: filename)?.resume()
    }
}

@Test
func thumbnailPipelineCacheKeyUsesStandardizedFileURLPath() {
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    let channel = [
        SXMChannel(
            name: "Z",
            unit: "m",
            directions: [.fwd],
            kind: .topography
        )
    ]
    let unstandardized = SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-test/nested/../sample.sxm"),
        filename: "sample.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: baseDate,
        pixels: (width: 64, height: 64),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: nil,
        zControllerOn: nil,
        channels: channel,
        defaultChannel: "Z"
    )
    let standardized = SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-test/sample.sxm"),
        filename: "sample.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: baseDate,
        pixels: (width: 64, height: 64),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: nil,
        zControllerOn: nil,
        channels: channel,
        defaultChannel: "Z"
    )

    let keyA = ThumbnailPipeline.cacheKey(
        for: unstandardized,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    let keyB = ThumbnailPipeline.cacheKey(
        for: standardized,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(keyA == keyB)
    #expect(keyA.hasPrefix("/tmp/sxm-test/sample.sxm|"))
}

@MainActor
@Test
func thumbnailPipelineInvalidatePathPreservesOtherCachedAndInFlightThumbnails() async {
    let harness = ThumbnailPipelineHarness()
    let inflightCancelled = LockedFlag()
    var renderCount = 0
    let pipeline = ThumbnailPipeline(concurrencyLimit: 4) { file, _, _, _, _, _ in
        renderCount += 1
        if file.filename == "inflight_unrelated.sxm" {
            await harness.recordStart(file.filename)
            if Task.isCancelled {
                inflightCancelled.trigger()
                return nil
            }
        }
        return makeTestImage()
    }

    let fileA = makeTestSXM(filename: "target_a.sxm")
    let fileB = makeTestSXM(filename: "keep_b.sxm")
    let fileC = makeTestSXM(filename: "inflight_unrelated.sxm")

    let imageA1 = await pipeline.thumbnail(
        for: fileA,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    let imageA2 = await pipeline.thumbnail(
        for: fileA,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .gray,
        invert: false
    )
    let imageB = await pipeline.thumbnail(
        for: fileB,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(imageA1 != nil)
    #expect(imageA2 != nil)
    #expect(imageB != nil)
    #expect(renderCount == 3)

    let taskC = Task { @MainActor in
        await pipeline.thumbnail(
            for: fileC,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
    }
    await harness.waitUntilStarted("inflight_unrelated.sxm")
    #expect(renderCount == 4)

    let generationObserved = LockedFlag()
    withObservationTracking {
        _ = pipeline.invalidationGeneration
    } onChange: {
        generationObserved.trigger()
    }
    let tokenABefore = pipeline.invalidationToken(for: fileA.id)
    let tokenBBefore = pipeline.invalidationToken(for: fileB.id)
    let tokenCBefore = pipeline.invalidationToken(for: fileC.id)

    pipeline.invalidate(standardizedPath: fileA.path.standardizedFileURL.path)

    #expect(generationObserved.isTriggered)
    #expect(pipeline.invalidationGeneration == 1)
    #expect(pipeline.invalidationToken(for: fileA.id) != tokenABefore)
    #expect(pipeline.invalidationToken(for: fileB.id) == tokenBBefore)
    #expect(pipeline.invalidationToken(for: fileC.id) == tokenCBefore)

    let keyA1 = ThumbnailPipeline.cacheKey(
        for: fileA,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    let keyA2 = ThumbnailPipeline.cacheKey(
        for: fileA,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .gray,
        invert: false
    )
    let keyB = ThumbnailPipeline.cacheKey(
        for: fileB,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(pipeline.cachedImage(forKey: keyA1) == nil)
    #expect(pipeline.cachedImage(forKey: keyA2) == nil)
    #expect(pipeline.cachedImage(forKey: keyB) != nil)

    // Unrelated cached file B stays a cache hit with zero extra renders.
    let cachedB = await pipeline.thumbnail(
        for: fileB,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(cachedB != nil)
    #expect(renderCount == 4)

    // Invalidated file A re-renders cleanly.
    let rerenderedA1 = await pipeline.thumbnail(
        for: fileA,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(rerenderedA1 != nil)
    #expect(renderCount == 5)

    // Unrelated in-flight file C completes cleanly without cancellation.
    harness.finish("inflight_unrelated.sxm")
    let imageC = await taskC.value
    #expect(imageC != nil)
    #expect(!inflightCancelled.isTriggered)
}

@MainActor
@Test
func thumbnailPipelineRetriesOnceOnInternalCancellationWithoutLeavingCardsBlank() async {
    let probe = RetryAttemptProbe()
    let pipeline = ThumbnailPipeline(concurrencyLimit: 4) { file, _, _, _, _, _ in
        if file.filename == "genuine_failure.sxm" {
            _ = await probe.beginAttempt(for: file.filename, pauseOnAttempt: nil)
            return nil
        }
        let attempt = await probe.beginAttempt(for: file.filename, pauseOnAttempt: 1)
        if Task.isCancelled {
            return nil
        }
        return attempt >= 1 ? makeTestImage() : nil
    }

    let file1 = makeTestSXM(filename: "retry_invalidate_all.sxm")
    let file2 = makeTestSXM(filename: "retry_invalidate_path.sxm")
    let failingFile = makeTestSXM(filename: "genuine_failure.sxm")

    let task1 = Task { @MainActor in
        await pipeline.thumbnail(
            for: file1,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
    }
    let task2 = Task { @MainActor in
        await pipeline.thumbnail(
            for: file2,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
    }

    await probe.waitUntilPaused("retry_invalidate_all.sxm")
    await probe.waitUntilPaused("retry_invalidate_path.sxm")

    // 1. Invalidate only file2's path while both are in-flight: file2 retries once; file1 is untouched.
    pipeline.invalidate(standardizedPath: file2.path.standardizedFileURL.path)
    probe.resume("retry_invalidate_path.sxm")
    let recovered2 = await task2.value
    #expect(recovered2 != nil)
    #expect(probe.attemptsByFilename["retry_invalidate_path.sxm"] == 2)
    #expect(probe.cancelledAttemptsByFilename["retry_invalidate_path.sxm"] == 1)
    #expect(probe.attemptsByFilename["retry_invalidate_all.sxm"] == 1)

    // 2. InvalidateAll while file1 is in-flight: file1 retries once and never resolves nil.
    pipeline.invalidateAll()
    probe.resume("retry_invalidate_all.sxm")
    let recovered1 = await task1.value
    #expect(recovered1 != nil)
    #expect(probe.attemptsByFilename["retry_invalidate_all.sxm"] == 2)
    #expect(probe.cancelledAttemptsByFilename["retry_invalidate_all.sxm"] == 1)

    // 3. Genuine non-cancelled nil render failure should not retry redundantly.
    let failedResult = await pipeline.thumbnail(
        for: failingFile,
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false
    )
    #expect(failedResult == nil)
    #expect(probe.attemptsByFilename["genuine_failure.sxm"] == 1)
}

@MainActor
@Test
func performDeleteFilesInvalidatesOnlyDeletedPathThumbnails() async {
    var renderCount = 0
    let pipeline = ThumbnailPipeline(concurrencyLimit: 4) { _, _, _, _, _, _ in
        renderCount += 1
        return makeTestImage()
    }
    let model = AppModel(thumbnailPipeline: pipeline)
    let f1 = makeTestSXM(filename: "delete_me.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "keep_1.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "keep_2.sxm", modifiedOffset: 30)
    model.dataset.files = [f1, f2, f3]
    model.select(f1)

    #expect(await model.thumbnail(for: f1) != nil)
    #expect(await model.thumbnail(for: f2) != nil)
    #expect(await model.thumbnail(for: f3) != nil)
    #expect(renderCount == 3)

    model.confirmDeletion = { _ in true }
    model.trashFile = { _ in }
    model.presentDeletionResultAlert = { _, _ in }

    await model.performDeleteFiles([f1])

    #expect(model.thumbnails.invalidationGeneration == 1)
    #expect(await model.thumbnail(for: f2) != nil)
    #expect(await model.thumbnail(for: f3) != nil)
    #expect(renderCount == 3)

    let deletedKey = ThumbnailPipeline.cacheKey(
        for: f1,
        channel: "Z",
        direction: .fwd,
        processing: defaultProcessing(for: "Z"),
        palette: model.previewPalette(for: "Z"),
        invert: false
    )
    #expect(pipeline.cachedImage(forKey: deletedKey) == nil)
}

private actor CountingMatrixReader: SXMMatrixReading {
    private(set) var loadCountsByFileID: [SXMMetadata.ID: Int] = [:]

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        loadCountsByFileID[metadata.id, default: 0] += 1
        return Matrix(width: 2, height: 2, values: [1, 2, 3, 4])
    }

    func loadCount(for fileID: SXMMetadata.ID) -> Int {
        loadCountsByFileID[fileID, default: 0]
    }
}

@MainActor
@Test
func thumbnailPipelineUsesEphemeralCachePolicyWithoutEvictingPrimaryMatrices() async throws {
    let reader = CountingMatrixReader()
    // 16 bytes fits exactly one 2x2 Float matrix in the primary LRU cache.
    let coordinator = RenderCoordinator(
        matrixReader: reader,
        makeMatrixCache: { MatrixLoadCache(byteLimit: 16) }
    )
    let pipeline = ThumbnailPipeline(renderCoordinator: coordinator)

    let primaryFile = makeTestSXM(filename: "primary_viewer.sxm", modifiedOffset: 1)
    let matrixKey = MatrixKey(channel: "Z", direction: .fwd)
    let primaryMatrix = try await coordinator.matrix(
        for: primaryFile,
        key: matrixKey,
        priority: .userInitiated,
        cachePolicy: .primary
    )
    #expect(primaryMatrix.values == [1, 2, 3, 4])
    #expect(await coordinator.matrixCache.cachedCount == 1)
    #expect(await reader.loadCount(for: primaryFile.id) == 1)

    for index in 0..<6 {
        let thumbFile = makeTestSXM(
            filename: "thumb_\(index).sxm",
            modifiedOffset: TimeInterval(10 + index)
        )
        let image = await pipeline.thumbnail(
            for: thumbFile,
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false
        )
        #expect(image != nil)
    }

    // Thumbnail loads must use `.ephemeral` and never evict the primary viewer matrix.
    #expect(await coordinator.matrixCache.cachedCount == 1)
    #expect(await coordinator.matrixCache.cachedKeysFromLeastToMostRecent.map(\.fileID) == [primaryFile.id])
    #expect(await coordinator.matrixCache.ephemeralCachedCount >= 1)

    let cachedPrimary = try await coordinator.matrix(
        for: primaryFile,
        key: matrixKey,
        priority: .userInitiated,
        cachePolicy: .primary
    )
    #expect(cachedPrimary.values == [1, 2, 3, 4])
    #expect(await reader.loadCount(for: primaryFile.id) == 1)
}
