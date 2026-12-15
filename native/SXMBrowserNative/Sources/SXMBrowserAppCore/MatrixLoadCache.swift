import Foundation
import SXMBrowserCore

public struct MatrixCacheKey: Hashable, Sendable {
    public let datasetRevision: UUID
    public let fileID: SXMMetadata.ID
    public let standardizedPath: String
    public let modifiedTime: Date
    public let matrixKey: MatrixKey

    public init(
        datasetRevision: UUID,
        fileID: SXMMetadata.ID,
        path: URL,
        modifiedTime: Date,
        matrixKey: MatrixKey
    ) {
        self.datasetRevision = datasetRevision
        self.fileID = fileID
        self.standardizedPath = path.standardizedFileURL.path
        self.modifiedTime = modifiedTime
        self.matrixKey = matrixKey
    }
}

public enum MatrixCachePolicy: Equatable, Hashable, Sendable {
    case primary
    case ephemeral
}

public actor MatrixLoadCache {
    public typealias Loader = @Sendable () async throws -> Matrix

    private static let defaultEphemeralByteLimit = 32 * 1_024 * 1_024

    private struct InFlight {
        let token: UUID
        let generation: UInt64
        let task: Task<Matrix, any Error>
        var waiterCount: Int
        var cachePolicy: MatrixCachePolicy
    }

    private let cache: ByteLRUCache<MatrixCacheKey, Matrix>
    private let ephemeralCache: ByteLRUCache<MatrixCacheKey, Matrix>
    private var inFlight: [MatrixCacheKey: InFlight] = [:]
    private var generation: UInt64 = 0

    public init(byteLimit: Int = MatrixCacheBudget.defaultByteLimit) {
        cache = ByteLRUCache(byteLimit: byteLimit)
        ephemeralCache = ByteLRUCache(
            byteLimit: min(byteLimit, Self.defaultEphemeralByteLimit)
        )
    }

    public var cachedCount: Int {
        cache.count
    }

    public var cachedByteCount: Int {
        cache.totalCost
    }

    var ephemeralCachedCount: Int {
        ephemeralCache.count
    }

    var ephemeralCachedByteCount: Int {
        ephemeralCache.totalCost
    }

    public var inFlightCount: Int {
        inFlight.count
    }

    public var cachedKeysFromLeastToMostRecent: [MatrixCacheKey] {
        cache.keysFromLeastToMostRecent
    }

    public func activeWaiterCount(for key: MatrixCacheKey) -> Int {
        inFlight[key]?.waiterCount ?? 0
    }

    func activeCachePolicy(for key: MatrixCacheKey) -> MatrixCachePolicy? {
        inFlight[key]?.cachePolicy
    }

    public func matrix(
        for key: MatrixCacheKey,
        priority: TaskPriority? = nil,
        cachePolicy: MatrixCachePolicy = .primary,
        loader: @escaping Loader
    ) async throws -> Matrix {
        try Task.checkCancellation()
        if let cached = cache.value(forKey: key) {
            return cached
        }
        if let ephemeral = ephemeralCache.value(forKey: key) {
            if cachePolicy == .primary {
                ephemeralCache.removeValue(forKey: key)
                cache.insert(
                    ephemeral,
                    forKey: key,
                    cost: matrixByteCost(ephemeral)
                )
            }
            return ephemeral
        }

        let waiterPriority = priority ?? Task.currentPriority
        let entry: InFlight
        if var existing = inFlight[key] {
            existing.waiterCount += 1
            if cachePolicy == .primary {
                existing.cachePolicy = .primary
            }
            inFlight[key] = existing
            entry = existing
        } else {
            let token = UUID()
            let entryGeneration = generation
            let task = Task.detached(priority: waiterPriority) {
                try await loader()
            }
            entry = InFlight(
                token: token,
                generation: entryGeneration,
                task: task,
                waiterCount: 1,
                cachePolicy: cachePolicy
            )
            inFlight[key] = entry

            Task.detached(priority: waiterPriority) { [weak self] in
                let result = await task.result
                await self?.complete(
                    result,
                    for: key,
                    token: token,
                    generation: entryGeneration
                )
            }
        }

        let outcome = await MatrixTaskWaiter.outcome(
            of: entry.task,
            priority: waiterPriority
        )
        switch outcome {
        case .waiterCancelled:
            cancelWaiter(
                for: key,
                token: entry.token,
                generation: entry.generation
            )
            throw CancellationError()
        case .result(let result):
            complete(
                result,
                for: key,
                token: entry.token,
                generation: entry.generation
            )
            try Task.checkCancellation()
            return try result.get()
        }
    }

    public func removeEntries(forStandardizedPath path: String) {
        removeEntries(forStandardizedPaths: [path])
    }

    public func removeEntries(forStandardizedPaths paths: Set<String>) {
        guard !paths.isEmpty else { return }
        invalidateEntries(cancelInFlight: true) { key in
            paths.contains(key.standardizedPath)
        }
    }

    public func invalidate(
        datasetRevision: UUID,
        cancelInFlight: Bool = true
    ) {
        invalidateEntries(cancelInFlight: cancelInFlight) { key in
            key.datasetRevision == datasetRevision
        }
    }

    public func clear(cancelInFlight: Bool = true) {
        generation &+= 1
        cache.removeAll()
        ephemeralCache.removeAll()
        let activeLoads = Array(inFlight.values)
        inFlight.removeAll()
        if cancelInFlight {
            for entry in activeLoads {
                entry.task.cancel()
            }
        }
    }

    private func complete(
        _ result: Result<Matrix, any Error>,
        for key: MatrixCacheKey,
        token: UUID,
        generation entryGeneration: UInt64
    ) {
        guard entryGeneration == generation,
              let entry = inFlight[key],
              entry.token == token else {
            return
        }
        inFlight.removeValue(forKey: key)
        guard case .success(let matrix) = result else {
            return
        }
        let cost = matrixByteCost(matrix)
        switch entry.cachePolicy {
        case .primary:
            ephemeralCache.removeValue(forKey: key)
            cache.insert(matrix, forKey: key, cost: cost)
        case .ephemeral:
            ephemeralCache.insert(matrix, forKey: key, cost: cost)
        }
    }

    private func invalidateEntries(
        cancelInFlight: Bool,
        where shouldInvalidate: (MatrixCacheKey) -> Bool
    ) {
        removeEntries(from: cache, where: shouldInvalidate)
        removeEntries(from: ephemeralCache, where: shouldInvalidate)

        let matchingLoads = inFlight.filter {
            shouldInvalidate($0.key)
        }
        for (key, entry) in matchingLoads {
            inFlight.removeValue(forKey: key)
            if cancelInFlight {
                entry.task.cancel()
            }
        }
    }

    private func removeEntries(
        from targetCache: ByteLRUCache<MatrixCacheKey, Matrix>,
        where shouldRemove: (MatrixCacheKey) -> Bool
    ) {
        let matchingKeys = targetCache.keysFromLeastToMostRecent.filter(
            shouldRemove
        )
        for key in matchingKeys {
            targetCache.removeValue(forKey: key)
        }
    }

    private func cancelWaiter(
        for key: MatrixCacheKey,
        token: UUID,
        generation entryGeneration: UInt64
    ) {
        guard entryGeneration == generation,
              var entry = inFlight[key],
              entry.token == token else {
            return
        }
        entry.waiterCount -= 1
        if entry.waiterCount > 0 {
            inFlight[key] = entry
        } else {
            inFlight.removeValue(forKey: key)
            entry.task.cancel()
        }
    }

    private func matrixByteCost(_ matrix: Matrix) -> Int {
        let (cost, overflowed) = matrix.values.count.multipliedReportingOverflow(
            by: MemoryLayout<Float>.stride
        )
        return overflowed ? Int.max : cost
    }
}

private enum MatrixTaskOutcome: @unchecked Sendable {
    case result(Result<Matrix, any Error>)
    case waiterCancelled
}

private final class MatrixTaskWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<MatrixTaskOutcome, Never>?
    private var completedOutcome: MatrixTaskOutcome?

    static func outcome(
        of task: Task<Matrix, any Error>,
        priority: TaskPriority
    ) async -> MatrixTaskOutcome {
        if Task.isCancelled {
            return .waiterCancelled
        }
        let waiter = MatrixTaskWaiter()
        // Run forwarder at the joining waiter's priority so Swift Concurrency
        // escalates the shared detached load task without coupling cancellation.
        let forwarder = Task(priority: priority) {
            waiter.resolve(.result(await task.result))
        }
        return await withTaskCancellationHandler {
            if Task.isCancelled {
                forwarder.cancel()
                waiter.resolve(.waiterCancelled)
                return .waiterCancelled
            }
            return await withCheckedContinuation { continuation in
                waiter.install(continuation)
            }
        } onCancel: {
            forwarder.cancel()
            waiter.resolve(.waiterCancelled)
        }
    }

    private func install(
        _ continuation: CheckedContinuation<MatrixTaskOutcome, Never>
    ) {
        lock.lock()
        if let completedOutcome {
            lock.unlock()
            continuation.resume(returning: completedOutcome)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    private func resolve(_ outcome: MatrixTaskOutcome) {
        lock.lock()
        guard completedOutcome == nil else {
            lock.unlock()
            return
        }
        completedOutcome = outcome
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: outcome)
    }
}
