import Foundation
import SXMBrowserCore
import Testing
@testable import SXMBrowserAppCore

private enum MatrixLoadTestError: Error {
    case expectedFailure
}

private actor ControlledMatrixLoader {
    private(set) var invocationCount = 0
    private var continuation: CheckedContinuation<Matrix, Never>?
    private var pendingMatrix: Matrix?

    func load() async -> Matrix {
        invocationCount += 1
        if let pendingMatrix {
            self.pendingMatrix = nil
            return pendingMatrix
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func succeed(with matrix: Matrix) {
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: matrix)
        } else {
            pendingMatrix = matrix
        }
    }
}

private actor FailingOnceMatrixLoader {
    private(set) var invocationCount = 0

    func load() async throws -> Matrix {
        invocationCount += 1
        if invocationCount == 1 {
            throw MatrixLoadTestError.expectedFailure
        }
        return Matrix(width: 1, height: 1, values: [7])
    }
}

private actor ImmediateMatrixLoader {
    private(set) var invocationCount = 0

    func load(value: Float) -> Matrix {
        invocationCount += 1
        return Matrix(width: 1, height: 1, values: [value])
    }
}

private actor CancellableMatrixLoader {
    private(set) var invocationCount = 0
    private(set) var cancellationCount = 0

    func load() async throws -> Matrix {
        invocationCount += 1
        do {
            try await Task.sleep(for: .seconds(30))
            return Matrix(width: 1, height: 1, values: [1])
        } catch is CancellationError {
            cancellationCount += 1
            throw CancellationError()
        }
    }
}

private final class PriorityEscalationMatrixLoader: @unchecked Sendable {
    private let state = LoaderState()

    private actor LoaderState {
        private(set) var invocationCount = 0
        private(set) var initialPriority: TaskPriority?
        private(set) var escalatedPriority: TaskPriority?
        private var startContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?
        private var started = false
        private var released = false

        func waitUntilStarted() async {
            if started { return }
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
        }

        func release() {
            released = true
            let continuation = releaseContinuation
            releaseContinuation = nil
            continuation?.resume()
        }

        func beginLoad(priority: TaskPriority) async {
            invocationCount += 1
            initialPriority = priority
            started = true
            startContinuation?.resume()
            startContinuation = nil

            if !released {
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                }
            }
        }

        func finishLoad(priority: TaskPriority) {
            escalatedPriority = priority
        }
    }

    var invocationCount: Int {
        get async { await state.invocationCount }
    }

    var initialPriority: TaskPriority? {
        get async { await state.initialPriority }
    }

    var escalatedPriority: TaskPriority? {
        get async { await state.escalatedPriority }
    }

    func waitUntilStarted() async {
        await state.waitUntilStarted()
    }

    func release() async {
        await state.release()
    }

    func load() async -> Matrix {
        await state.beginLoad(priority: Task.currentPriority)
        for attempt in 0..<200 {
            if Task.currentPriority.rawValue >= TaskPriority.userInitiated.rawValue {
                break
            }
            if attempt.isMultiple(of: 10) {
                try? await Task.sleep(for: .milliseconds(1))
            } else {
                await Task.yield()
            }
        }
        await state.finishLoad(priority: Task.currentPriority)
        return Matrix(width: 1, height: 1, values: [9])
    }
}

private func matrixCacheKey(
    revision: UUID = UUID(),
    fileID: UUID = UUID(),
    path: URL = URL(fileURLWithPath: "/tmp/cache-test.sxm"),
    modifiedTime: Date = Date(timeIntervalSince1970: 1),
    channel: String = "Z",
    direction: ScanDirection = .fwd
) -> MatrixCacheKey {
    MatrixCacheKey(
        datasetRevision: revision,
        fileID: fileID,
        path: path,
        modifiedTime: modifiedTime,
        matrixKey: MatrixKey(channel: channel, direction: direction)
    )
}

private func eventually(
    attempts: Int = 2_000,
    _ condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await condition() {
            return true
        }
        await Task.yield()
    }
    return false
}

@Test
func twentyConcurrentMatrixRequestsUseOneLoader() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = ControlledMatrixLoader()

    let requests = (0..<20).map { _ in
        Task {
            try await cache.matrix(for: key) {
                await loader.load()
            }
        }
    }

    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 20
        }
    )
    #expect(await loader.invocationCount == 1)

    await loader.succeed(
        with: Matrix(width: 2, height: 1, values: [4, 5])
    )
    for request in requests {
        let matrix = try await request.value
        #expect(matrix.values == [4, 5])
    }
    #expect(await loader.invocationCount == 1)
    #expect(await cache.cachedCount == 1)
    #expect(await cache.cachedByteCount == 8)
    #expect(await cache.inFlightCount == 0)
}

@Test
func failedMatrixLoadIsRemovedAndCanRetry() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = FailingOnceMatrixLoader()

    do {
        _ = try await cache.matrix(for: key) {
            try await loader.load()
        }
        Issue.record("First load should fail")
    } catch MatrixLoadTestError.expectedFailure {
        // Expected.
    }

    #expect(await cache.inFlightCount == 0)
    #expect(await cache.cachedCount == 0)
    let recovered = try await cache.matrix(for: key) {
        try await loader.load()
    }
    #expect(recovered.values == [7])
    #expect(await loader.invocationCount == 2)
    #expect(await cache.cachedCount == 1)
}

@Test
func matrixCacheUsesByteBudgetAndLRUEviction() async throws {
    let cache = MatrixLoadCache(byteLimit: 8)
    let firstKey = matrixCacheKey(channel: "First")
    let secondKey = matrixCacheKey(channel: "Second")

    _ = try await cache.matrix(for: firstKey) {
        Matrix(width: 2, height: 1, values: [1, 2])
    }
    _ = try await cache.matrix(for: secondKey) {
        Matrix(width: 2, height: 1, values: [3, 4])
    }

    #expect(await cache.cachedByteCount == 8)
    #expect(await cache.cachedCount == 1)
    #expect(await cache.cachedKeysFromLeastToMostRecent == [secondKey])
}

@Test
func revisionAndModificationTimeIsolateMatrixEntries() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let loader = ImmediateMatrixLoader()
    let firstRevision = UUID()
    let secondRevision = UUID()
    let fileID = UUID()
    let path = URL(fileURLWithPath: "/tmp/folder/../matrix.sxm")
    let firstTime = Date(timeIntervalSince1970: 10)
    let secondTime = Date(timeIntervalSince1970: 11)
    let firstKey = matrixCacheKey(
        revision: firstRevision,
        fileID: fileID,
        path: path,
        modifiedTime: firstTime
    )
    let sameStandardizedKey = matrixCacheKey(
        revision: firstRevision,
        fileID: fileID,
        path: URL(fileURLWithPath: "/tmp/matrix.sxm"),
        modifiedTime: firstTime
    )
    let revisionKey = matrixCacheKey(
        revision: secondRevision,
        fileID: fileID,
        path: path,
        modifiedTime: firstTime
    )
    let modifiedKey = matrixCacheKey(
        revision: firstRevision,
        fileID: fileID,
        path: path,
        modifiedTime: secondTime
    )

    #expect(firstKey == sameStandardizedKey)
    _ = try await cache.matrix(for: firstKey) {
        await loader.load(value: 1)
    }
    _ = try await cache.matrix(for: sameStandardizedKey) {
        await loader.load(value: 99)
    }
    _ = try await cache.matrix(for: revisionKey) {
        await loader.load(value: 2)
    }
    _ = try await cache.matrix(for: modifiedKey) {
        await loader.load(value: 3)
    }

    #expect(await loader.invocationCount == 3)
    #expect(await cache.cachedCount == 3)
}

@Test
func oneWaiterCancellationDoesNotCancelSharedMatrixLoad() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = ControlledMatrixLoader()
    let operation: @Sendable () async throws -> Matrix = {
        await loader.load()
    }

    let cancelledRequest = Task {
        do {
            _ = try await cache.matrix(for: key, loader: operation)
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }
    let survivingRequest = Task {
        try await cache.matrix(for: key, loader: operation)
    }
    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 2
        }
    )

    cancelledRequest.cancel()
    #expect(await cancelledRequest.value)
    #expect(await cache.activeWaiterCount(for: key) == 1)
    #expect(await loader.invocationCount == 1)

    await loader.succeed(
        with: Matrix(width: 1, height: 1, values: [8])
    )
    let survivingMatrix = try await survivingRequest.value
    #expect(survivingMatrix.values == [8])
    #expect(await loader.invocationCount == 1)
}

@Test
func cancellingLastWaiterCancelsAndRemovesUnderlyingLoad() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = CancellableMatrixLoader()
    let operation: @Sendable () async throws -> Matrix = {
        try await loader.load()
    }
    let first = Task {
        do {
            _ = try await cache.matrix(for: key, loader: operation)
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }
    let second = Task {
        do {
            _ = try await cache.matrix(for: key, loader: operation)
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }
    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 2
        }
    )

    first.cancel()
    #expect(await first.value)
    #expect(await cache.activeWaiterCount(for: key) == 1)
    #expect(await loader.cancellationCount == 0)

    second.cancel()
    #expect(await second.value)
    #expect(
        await eventually {
            let cancellationCount = await loader.cancellationCount
            let inFlightCount = await cache.inFlightCount
            return cancellationCount == 1 && inFlightCount == 0
        }
    )
    #expect(await loader.invocationCount == 1)
    #expect(await cache.cachedCount == 0)
}

@Test
func clearingCacheRejectsLateCompletionFromOlderGeneration() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = ControlledMatrixLoader()
    let request = Task {
        try await cache.matrix(for: key) {
            await loader.load()
        }
    }
    #expect(
        await eventually {
            let waiterCount = await cache.activeWaiterCount(for: key)
            let invocations = await loader.invocationCount
            return waiterCount == 1 && invocations == 1
        }
    )

    await cache.clear(cancelInFlight: false)
    await loader.succeed(
        with: Matrix(width: 1, height: 1, values: [12])
    )
    let lateMatrix = try await request.value
    #expect(lateMatrix.values == [12])
    #expect(await cache.cachedCount == 0)
    #expect(await cache.cachedByteCount == 0)
    #expect(await cache.inFlightCount == 0)
}

@Test
func userInitiatedWaiterEscalatesInFlightUtilityMatrixLoad() async throws {
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = PriorityEscalationMatrixLoader()

    let utilityRequest = Task(priority: .utility) {
        try await cache.matrix(for: key, priority: .utility) {
            await loader.load()
        }
    }

    await loader.waitUntilStarted()
    #expect(await cache.activeWaiterCount(for: key) == 1)
    #expect(await loader.initialPriority == .utility)

    let userInitiatedRequest = Task(priority: .userInitiated) {
        try await cache.matrix(for: key, priority: .userInitiated) {
            await loader.load()
        }
    }

    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 2
        }
    )

    await loader.release()

    let utilityMatrix = try await utilityRequest.value
    let userInitiatedMatrix = try await userInitiatedRequest.value
    #expect(utilityMatrix.values == [9])
    #expect(userInitiatedMatrix.values == [9])
    #expect(await loader.invocationCount == 1)
    #expect(await loader.initialPriority == .utility)
    #expect(await loader.escalatedPriority == .userInitiated)
}

@Test
func implicitPriorityWaiterEscalatesInFlightUtilityLoadEvenWhenPrimaryTaskWasSpawnedFromHigherPriorityContext()
    async throws
{
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey()
    let loader = PriorityEscalationMatrixLoader()

    let utilityFromHigherContext = Task(priority: .userInitiated) {
        try await cache.matrix(for: key, priority: .utility) {
            await loader.load()
        }
    }

    await loader.waitUntilStarted()
    #expect(await loader.initialPriority == .utility)

    let implicitUserInitiated = Task(priority: .userInitiated) {
        try await cache.matrix(for: key) {
            await loader.load()
        }
    }

    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 2
        }
    )

    await loader.release()

    _ = try await utilityFromHigherContext.value
    _ = try await implicitUserInitiated.value
    #expect(await loader.invocationCount == 1)
    #expect(await loader.escalatedPriority == .userInitiated)
}

@Test
func ephemeralLoadsDoNotEvictPrimaryEntriesUnderTightByteBudget() async throws {
    let cache = MatrixLoadCache(byteLimit: 8)
    let primaryKey = matrixCacheKey(channel: "Primary")
    let loader = ImmediateMatrixLoader()

    let primaryMatrix = try await cache.matrix(
        for: primaryKey,
        cachePolicy: .primary
    ) {
        _ = await loader.load(value: 42)
        return Matrix(width: 2, height: 1, values: [42, 43])
    }
    #expect(primaryMatrix.values == [42, 43])
    #expect(await cache.cachedCount == 1)
    #expect(await cache.cachedByteCount == 8)

    for index in 0..<50 {
        let ephemeralKey = matrixCacheKey(channel: "Thumb-\(index)")
        let matrix = try await cache.matrix(
            for: ephemeralKey,
            priority: .utility,
            cachePolicy: .ephemeral
        ) {
            Matrix(width: 2, height: 1, values: [Float(index), Float(index + 1)])
        }
        #expect(matrix.values == [Float(index), Float(index + 1)])
    }

    #expect(await cache.cachedCount == 1)
    #expect(await cache.cachedByteCount == 8)
    #expect(await cache.cachedKeysFromLeastToMostRecent == [primaryKey])
    #expect(await cache.ephemeralCachedCount <= 1)
    #expect(await cache.ephemeralCachedByteCount <= 8)

    let cachedPrimary = try await cache.matrix(
        for: primaryKey,
        cachePolicy: .primary
    ) {
        _ = await loader.load(value: 999)
        return Matrix(width: 2, height: 1, values: [999, 999])
    }
    #expect(cachedPrimary.values == [42, 43])
    #expect(await loader.invocationCount == 1)
}

@Test
func primaryWaiterJoiningInFlightEphemeralLoadPromotesEntryToPrimaryCache()
    async throws
{
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey(channel: "Promoted")
    let loader = ControlledMatrixLoader()

    let ephemeralRequest = Task(priority: .utility) {
        try await cache.matrix(
            for: key,
            priority: .utility,
            cachePolicy: .ephemeral
        ) {
            await loader.load()
        }
    }

    #expect(
        await eventually {
            let waiterCount = await cache.activeWaiterCount(for: key)
            let invocations = await loader.invocationCount
            return waiterCount == 1 && invocations == 1
        }
    )
    #expect(await cache.activeCachePolicy(for: key) == .ephemeral)

    let primaryRequest = Task(priority: .userInitiated) {
        try await cache.matrix(
            for: key,
            priority: .userInitiated,
            cachePolicy: .primary
        ) {
            await loader.load()
        }
    }

    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 2
        }
    )
    #expect(await cache.activeCachePolicy(for: key) == .primary)

    await loader.succeed(with: Matrix(width: 2, height: 1, values: [11, 12]))
    let ephemeralMatrix = try await ephemeralRequest.value
    let primaryMatrix = try await primaryRequest.value
    #expect(ephemeralMatrix.values == [11, 12])
    #expect(primaryMatrix.values == [11, 12])
    #expect(await loader.invocationCount == 1)
    #expect(await cache.cachedCount == 1)
    #expect(await cache.cachedKeysFromLeastToMostRecent == [key])
    #expect(await cache.ephemeralCachedCount == 0)
}

@Test
func cancellingHighPriorityJoinerDoesNotCancelInFlightUtilityLoad()
    async throws
{
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let key = matrixCacheKey(channel: "CancelHighJoiner")
    let loader = PriorityEscalationMatrixLoader()

    let utilityRequest = Task(priority: .utility) {
        try await cache.matrix(for: key, priority: .utility) {
            await loader.load()
        }
    }

    await loader.waitUntilStarted()
    #expect(await loader.initialPriority == .utility)

    let cancelledHighRequest = Task(priority: .userInitiated) {
        do {
            _ = try await cache.matrix(for: key, priority: .userInitiated) {
                await loader.load()
            }
            return false
        } catch is CancellationError {
            return true
        } catch {
            return false
        }
    }

    #expect(
        await eventually {
            await cache.activeWaiterCount(for: key) == 2
        }
    )

    cancelledHighRequest.cancel()
    #expect(await cancelledHighRequest.value)
    #expect(await cache.activeWaiterCount(for: key) == 1)

    await loader.release()
    let utilityMatrix = try await utilityRequest.value
    #expect(utilityMatrix.values == [9])
    #expect(await loader.invocationCount == 1)
}

@Test
func completedEphemeralEntryPromotesOnPrimaryHitAndClearsOnInvalidation()
    async throws
{
    let cache = MatrixLoadCache(byteLimit: 1_024)
    let path = URL(fileURLWithPath: "/tmp/ephemeral-promote.sxm")
    let key = matrixCacheKey(path: path)
    let loader = ImmediateMatrixLoader()

    let loaded = try await cache.matrix(
        for: key,
        priority: .utility,
        cachePolicy: .ephemeral
    ) {
        await loader.load(value: 5)
    }
    #expect(loaded.values == [5])
    #expect(await cache.cachedCount == 0)
    #expect(await cache.ephemeralCachedCount == 1)

    let promoted = try await cache.matrix(
        for: key,
        priority: .userInitiated,
        cachePolicy: .primary
    ) {
        await loader.load(value: 99)
    }
    #expect(promoted.values == [5])
    #expect(await loader.invocationCount == 1)
    #expect(await cache.cachedCount == 1)
    #expect(await cache.ephemeralCachedCount == 0)

    let secondPath = URL(fileURLWithPath: "/tmp/ephemeral-remove.sxm")
    let secondKey = matrixCacheKey(path: secondPath)
    _ = try await cache.matrix(
        for: secondKey,
        priority: .utility,
        cachePolicy: .ephemeral
    ) {
        await loader.load(value: 6)
    }
    #expect(await cache.ephemeralCachedCount == 1)

    await cache.removeEntries(forStandardizedPath: secondPath.standardizedFileURL.path)
    #expect(await cache.ephemeralCachedCount == 0)
    #expect(await cache.cachedCount == 1)

    await cache.clear()
    #expect(await cache.cachedCount == 0)
    #expect(await cache.ephemeralCachedCount == 0)
}

@Test
func invalidateDatasetRevisionIsolatesOtherRevisionsAndCancelsOnlyMatchingInFlight()
    async throws
{
    let cache = MatrixLoadCache(byteLimit: 4_096)
    let revA = UUID()
    let revB = UUID()

    let cachedKeyA = matrixCacheKey(revision: revA, channel: "CachedA")
    let ephemeralKeyA = matrixCacheKey(revision: revA, channel: "EphemeralA")
    let cachedKeyB = matrixCacheKey(revision: revB, channel: "CachedB")
    let ephemeralKeyB = matrixCacheKey(revision: revB, channel: "EphemeralB")

    _ = try await cache.matrix(for: cachedKeyA, cachePolicy: .primary) {
        Matrix(width: 1, height: 1, values: [1])
    }
    _ = try await cache.matrix(for: ephemeralKeyA, cachePolicy: .ephemeral) {
        Matrix(width: 1, height: 1, values: [2])
    }
    _ = try await cache.matrix(for: cachedKeyB, cachePolicy: .primary) {
        Matrix(width: 1, height: 1, values: [3])
    }
    _ = try await cache.matrix(for: ephemeralKeyB, cachePolicy: .ephemeral) {
        Matrix(width: 1, height: 1, values: [4])
    }

    let loaderA = ControlledMatrixLoader()
    let loaderB = CancellableMatrixLoader()
    let inFlightKeyA = matrixCacheKey(revision: revA, channel: "InFlightA")
    let inFlightKeyB = matrixCacheKey(revision: revB, channel: "InFlightB")

    let requestA = Task {
        try await cache.matrix(for: inFlightKeyA) {
            await loaderA.load()
        }
    }
    let requestB = Task {
        try await cache.matrix(for: inFlightKeyB) {
            try await loaderB.load()
        }
    }

    #expect(
        await eventually {
            let countA = await cache.activeWaiterCount(for: inFlightKeyA)
            let countB = await cache.activeWaiterCount(for: inFlightKeyB)
            return countA == 1 && countB == 1
        }
    )

    await cache.invalidate(datasetRevision: revB)

    #expect(await cache.cachedKeysFromLeastToMostRecent == [cachedKeyA])
    #expect(await cache.cachedCount == 1)
    #expect(await cache.ephemeralCachedCount == 1)
    #expect(await cache.activeWaiterCount(for: inFlightKeyA) == 1)
    #expect(await cache.activeWaiterCount(for: inFlightKeyB) == 0)

    await #expect(throws: CancellationError.self) {
        _ = try await requestB.value
    }
    #expect(await loaderB.cancellationCount == 1)

    await loaderA.succeed(with: Matrix(width: 1, height: 1, values: [42]))
    let resultA = try await requestA.value
    #expect(resultA.values == [42])
    #expect(await cache.cachedCount == 2)
}
