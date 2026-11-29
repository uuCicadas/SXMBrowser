import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

@Observable
@MainActor
public final class SpectroscopyCurvePipeline {
    public typealias CurveLoader = @Sendable (_ file: SpectroscopyFile) async throws -> SpectroscopyCurve

    private enum CurveTaskOutcome: Sendable {
        case loaded(SpectroscopyCurve)
        case cancelled
        case failed(String)
    }

    private struct CurveTaskEntry {
        let token: UUID
        let task: Task<CurveTaskOutcome, Never>
        var waiterIDs: Set<UUID>
    }

    public private(set) var invalidationGeneration: UInt64 = 0
    private var resolutionRevision: UInt64 = 0
    private var globalInvalidationGeneration: UInt64 = 0

    @ObservationIgnored private let curveCache: ByteLRUCache<String, SpectroscopyCurve>
    @ObservationIgnored private let countLimit: Int
    @ObservationIgnored private let totalCostLimit: Int
    @ObservationIgnored private var curveTasks: [String: CurveTaskEntry] = [:]
    @ObservationIgnored private var errorsByCacheKey: [String: String] = [:]
    @ObservationIgnored private var keysByStandardizedPath: [String: Set<String>] = [:]
    @ObservationIgnored private var pathByCacheKey: [String: String] = [:]
    @ObservationIgnored private var pathInvalidationGenerations: [String: UInt64] = [:]
    @ObservationIgnored private let curveLimiter: AsyncLimiter
    @ObservationIgnored private let curveLoader: CurveLoader

    public convenience init(
        concurrencyLimit: Int = 4,
        countLimit: Int = 256,
        totalCostLimit: Int = 64 * 1024 * 1024
    ) {
        self.init(
            concurrencyLimit: concurrencyLimit,
            countLimit: countLimit,
            totalCostLimit: totalCostLimit,
            curveLoader: { file in
                try await runDetachedCancellable(priority: .userInitiated) {
                    try SpectroscopyParser().loadCurveData(for: file)
                }
            }
        )
    }

    public init(
        concurrencyLimit: Int = 4,
        countLimit: Int = 256,
        totalCostLimit: Int = 64 * 1024 * 1024,
        curveLoader: @escaping CurveLoader
    ) {
        let resolvedCountLimit = max(1, countLimit)
        let resolvedCostLimit = max(1, totalCostLimit)
        self.countLimit = resolvedCountLimit
        self.totalCostLimit = resolvedCostLimit
        self.curveCache = ByteLRUCache(byteLimit: resolvedCostLimit)
        self.curveLimiter = AsyncLimiter(limit: concurrencyLimit, order: .lifo)
        self.curveLoader = curveLoader
    }

    public nonisolated static func cacheKey(for file: SpectroscopyFile) -> String {
        cacheKey(
            forStandardizedPath: file.path.standardizedFileURL.path,
            modifiedTime: file.modifiedTime
        )
    }

    internal nonisolated static func cacheKey(
        forStandardizedPath standardizedPath: String,
        modifiedTime: Date
    ) -> String {
        let modifiedBits = String(
            modifiedTime.timeIntervalSince1970.bitPattern,
            radix: 16
        )
        return "\(standardizedPath)|\(modifiedBits)|curve"
    }

    public func cachedCurve(for file: SpectroscopyFile) -> SpectroscopyCurve? {
        _ = resolutionRevision
        return curveCache.value(forKey: Self.cacheKey(for: file))
    }

    public func errorMessage(for file: SpectroscopyFile) -> String? {
        _ = resolutionRevision
        return errorsByCacheKey[Self.cacheKey(for: file)]
    }

    public func resolveGroup(_ group: SpectroscopyGroup) -> SpectroscopyGroup {
        _ = resolutionRevision
        guard group.spectra.contains(where: { !$0.curve.isDataLoaded }) else {
            return group
        }

        var didSubstitute = false
        let resolvedSpectra = group.spectra.map { spectrum -> SpectroscopyFile in
            guard !spectrum.curve.isDataLoaded,
                  let loadedCurve = curveCache.value(forKey: Self.cacheKey(for: spectrum)),
                  loadedCurve.columnSchema == spectrum.curve.columnSchema else {
                return spectrum
            }
            didSubstitute = true
            return SpectroscopyFile(
                id: spectrum.id,
                path: spectrum.path,
                filename: spectrum.filename,
                kind: spectrum.kind,
                experiment: spectrum.experiment,
                experimentIdentity: spectrum.experimentIdentity,
                modifiedTime: spectrum.modifiedTime,
                savedTime: spectrum.savedTime,
                position: spectrum.position,
                xLabel: spectrum.xLabel,
                yLabel: spectrum.yLabel,
                colorIndex: spectrum.colorIndex,
                curve: loadedCurve
            )
        }

        guard didSubstitute else {
            return group
        }

        let proxySXM = SXMMetadata(
            id: group.sxmID,
            path: URL(fileURLWithPath: "/\(group.sxmFilename)"),
            filename: group.sxmFilename,
            header: [:],
            recordedTime: nil,
            modifiedTime: .distantPast,
            pixels: (width: 0, height: 0),
            scanRange: nil,
            scanOffset: nil,
            scanAngle: nil,
            scanDir: nil,
            zControllerOn: nil,
            channels: [],
            defaultChannel: nil
        )
        let key = SpectroscopyGroupKey(
            kind: group.kind,
            experiment: group.experimentIdentity,
            columnSchema: group.columnSchema
        )
        return SpectroscopyGroup(
            sxm: proxySXM,
            key: key,
            spectra: resolvedSpectra
        ) ?? group
    }

    public func loadCurves(for spectra: [SpectroscopyFile]) async {
        guard !Task.isCancelled else { return }
        var seenKeys: Set<String> = []
        var targets: [SpectroscopyFile] = []
        targets.reserveCapacity(spectra.count)

        for file in spectra {
            guard !file.curve.isDataLoaded else { continue }
            let key = Self.cacheKey(for: file)
            guard seenKeys.insert(key).inserted else { continue }
            if curveCache.value(forKey: key) != nil {
                continue
            }
            targets.append(file)
        }
        guard !targets.isEmpty else { return }

        if targets.count == 1, let single = targets.first {
            _ = await loadCurve(for: single)
            return
        }

        await withTaskGroup(of: Void.self) { group in
            for file in targets {
                group.addTask {
                    _ = await self.loadCurve(for: file)
                }
            }
        }
    }

    public func invalidateAll() {
        curveCache.removeAll()
        keysByStandardizedPath.removeAll()
        pathByCacheKey.removeAll()
        errorsByCacheKey.removeAll()
        pathInvalidationGenerations.removeAll()
        globalInvalidationGeneration &+= 1
        invalidationGeneration &+= 1
        resolutionRevision &+= 1
        cancelAll()
    }

    public func invalidate(standardizedPath: String) {
        invalidate(standardizedPaths: [standardizedPath])
    }

    public func invalidate(standardizedPaths: [String]) {
        let uniquePaths = Set(standardizedPaths)
        guard !uniquePaths.isEmpty else { return }
        invalidationGeneration &+= 1
        resolutionRevision &+= 1

        for path in uniquePaths {
            pathInvalidationGenerations[path, default: 0] &+= 1
            guard let keys = keysByStandardizedPath.removeValue(forKey: path) else {
                continue
            }
            for key in keys {
                curveCache.removeValue(forKey: key)
                pathByCacheKey.removeValue(forKey: key)
                errorsByCacheKey.removeValue(forKey: key)
                if let entry = curveTasks.removeValue(forKey: key) {
                    entry.task.cancel()
                }
            }
        }
    }

    public func cancelAll() {
        for entry in curveTasks.values {
            entry.task.cancel()
        }
        curveTasks.removeAll()
    }

    internal var waitingCount: Int {
        get async {
            await curveLimiter.waiterCount
        }
    }

    internal var cachedCount: Int {
        curveCache.count
    }

    internal var cachedByteCount: Int {
        curveCache.totalCost
    }

    @discardableResult
    private func loadCurve(for file: SpectroscopyFile) async -> SpectroscopyCurve? {
        guard !Task.isCancelled else { return nil }
        guard !file.curve.isDataLoaded else { return file.curve }

        let standardizedPath = file.path.standardizedFileURL.path
        let key = Self.cacheKey(
            forStandardizedPath: standardizedPath,
            modifiedTime: file.modifiedTime
        )
        if let cached = curveCache.value(forKey: key) {
            return cached
        }

        // Allow one retry if invalidated mid-flight while the caller stays active.
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            if let cached = curveCache.value(forKey: key) {
                return cached
            }

            let startGlobalGeneration = globalInvalidationGeneration
            let startPathGeneration = pathInvalidationGenerations[standardizedPath] ?? 0
            let waiterID = UUID()
            let entry = acquireCurveTask(
                for: file,
                standardizedPath: standardizedPath,
                cacheKey: key,
                waiterID: waiterID,
                startGlobalGeneration: startGlobalGeneration,
                startPathGeneration: startPathGeneration
            )

            let outcome = await withTaskCancellationHandler {
                await entry.task.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelCurveWaiter(
                        waiterID,
                        forKey: key,
                        standardizedPath: standardizedPath,
                        token: entry.token
                    )
                }
            }

            removeWaiter(waiterID, forKey: key, token: entry.token)
            guard !Task.isCancelled else {
                pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
                return nil
            }

            let wasInvalidatedDuringWait =
                startGlobalGeneration != globalInvalidationGeneration
                || startPathGeneration != (pathInvalidationGenerations[standardizedPath] ?? 0)
                || entry.task.isCancelled

            switch outcome {
            case .loaded(let curve) where !wasInvalidatedDuringWait:
                return curveCache.value(forKey: key) ?? curve
            case .loaded, .cancelled:
                pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
                if attempt == 0 {
                    continue
                }
                return nil
            case .failed:
                pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
                if wasInvalidatedDuringWait && attempt == 0 {
                    continue
                }
                return nil
            }
        }
        return nil
    }

    private func acquireCurveTask(
        for file: SpectroscopyFile,
        standardizedPath: String,
        cacheKey: String,
        waiterID: UUID,
        startGlobalGeneration: UInt64,
        startPathGeneration: UInt64
    ) -> CurveTaskEntry {
        if var existing = curveTasks[cacheKey] {
            existing.waiterIDs.insert(waiterID)
            curveTasks[cacheKey] = existing
            return existing
        }

        let token = UUID()
        let task = Task { @MainActor [weak self] () -> CurveTaskOutcome in
            guard let self else { return .cancelled }
            if Task.isCancelled { return .cancelled }
            return await self.generateCurve(
                for: file,
                standardizedPath: standardizedPath,
                cacheKey: cacheKey,
                startGlobalGeneration: startGlobalGeneration,
                startPathGeneration: startPathGeneration
            )
        }
        let created = CurveTaskEntry(
            token: token,
            task: task,
            waiterIDs: [waiterID]
        )
        curveTasks[cacheKey] = created
        pathByCacheKey[cacheKey] = standardizedPath
        keysByStandardizedPath[standardizedPath, default: []].insert(cacheKey)
        return created
    }

    private func removeWaiter(
        _ waiterID: UUID,
        forKey key: String,
        token: UUID
    ) {
        guard var current = curveTasks[key], current.token == token else {
            return
        }
        current.waiterIDs.remove(waiterID)
        if current.waiterIDs.isEmpty {
            curveTasks.removeValue(forKey: key)
        } else {
            curveTasks[key] = current
        }
    }

    private func cancelCurveWaiter(
        _ waiterID: UUID,
        forKey key: String,
        standardizedPath: String,
        token: UUID
    ) {
        guard var entry = curveTasks[key], entry.token == token else {
            return
        }
        entry.waiterIDs.remove(waiterID)
        if entry.waiterIDs.isEmpty {
            curveTasks.removeValue(forKey: key)
            entry.task.cancel()
            pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
        } else {
            curveTasks[key] = entry
        }
    }

    private func pruneUnreferencedKeyIfNeeded(
        _ key: String,
        standardizedPath: String
    ) {
        guard !curveCache.contains(key),
              errorsByCacheKey[key] == nil,
              curveTasks[key] == nil else {
            return
        }
        pathByCacheKey.removeValue(forKey: key)
        guard var keys = keysByStandardizedPath[standardizedPath] else {
            return
        }
        keys.remove(key)
        if keys.isEmpty {
            keysByStandardizedPath.removeValue(forKey: standardizedPath)
        } else {
            keysByStandardizedPath[standardizedPath] = keys
        }
    }

    private func generateCurve(
        for file: SpectroscopyFile,
        standardizedPath: String,
        cacheKey: String,
        startGlobalGeneration: UInt64,
        startPathGeneration: UInt64
    ) async -> CurveTaskOutcome {
        guard await curveLimiter.acquire() else {
            return .cancelled
        }
        defer {
            Task {
                await curveLimiter.release()
            }
        }

        if Task.isCancelled { return .cancelled }

        let outcome: CurveTaskOutcome
        do {
            let loadedCurve = try await curveLoader(file)
            outcome = .loaded(loadedCurve)
        } catch is CancellationError {
            outcome = .cancelled
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            outcome = .failed(message)
        }

        if Task.isCancelled { return .cancelled }
        guard startGlobalGeneration == globalInvalidationGeneration,
              startPathGeneration == (pathInvalidationGenerations[standardizedPath] ?? 0) else {
            return .cancelled
        }

        switch outcome {
        case .loaded(let loadedCurve):
            insertCachedCurve(
                loadedCurve,
                forKey: cacheKey,
                standardizedPath: standardizedPath
            )
            return .loaded(loadedCurve)
        case .failed(let message):
            pathByCacheKey[cacheKey] = standardizedPath
            keysByStandardizedPath[standardizedPath, default: []].insert(cacheKey)
            errorsByCacheKey[cacheKey] = message
            resolutionRevision &+= 1
            return .failed(message)
        case .cancelled:
            return .cancelled
        }
    }

    private func insertCachedCurve(
        _ curve: SpectroscopyCurve,
        forKey key: String,
        standardizedPath: String
    ) {
        curveCache.removeValue(forKey: key)

        let insertionCost = min(totalCostLimit, Self.estimatedCurveCost(curve))
        if curveCache.count >= countLimit {
            let excessCount = curveCache.count - countLimit + 1
            for oldestKey in curveCache.keysFromLeastToMostRecent.prefix(excessCount) {
                evictCachedKey(oldestKey)
            }
        }
        while curveCache.totalCost > totalCostLimit - insertionCost,
              let oldestKey = curveCache.keysFromLeastToMostRecent.first {
            evictCachedKey(oldestKey)
        }

        curveCache.insert(curve, forKey: key, cost: insertionCost)
        pathByCacheKey[key] = standardizedPath
        keysByStandardizedPath[standardizedPath, default: []].insert(key)
        errorsByCacheKey.removeValue(forKey: key)
        resolutionRevision &+= 1
    }

    private func evictCachedKey(_ key: String) {
        curveCache.removeValue(forKey: key)
        if let path = pathByCacheKey[key] {
            pruneUnreferencedKeyIfNeeded(key, standardizedPath: path)
        } else {
            pathByCacheKey.removeValue(forKey: key)
        }
    }

    private static func estimatedCurveCost(_ curve: SpectroscopyCurve) -> Int {
        let columnSamples = curve.valuesByColumn.values.reduce(0) { $0 + $1.count }
        let totalDoubles = columnSamples + curve.x.count + curve.y.count
        let (bytes, overflowed) = totalDoubles.multipliedReportingOverflow(
            by: MemoryLayout<Double>.stride
        )
        return overflowed ? Int.max : max(MemoryLayout<Double>.stride, bytes)
    }
}
