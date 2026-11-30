import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

@Observable
@MainActor
private final class CurveResolutionSignal {
    var uiRevision: UInt64 = 0
    @ObservationIgnored var dataVersion: UInt64 = 0
}

@Observable
@MainActor
public final class SpectroscopyCurvePipeline {
    public typealias CurveLoader = @Sendable (_ file: SpectroscopyFile) async throws -> SpectroscopyCurve

    public static var defaultConcurrencyLimit: Int {
        max(4, min(8, ProcessInfo.processInfo.activeProcessorCount))
    }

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

    private struct CachedFileIdentity {
        let path: URL
        let modifiedTime: Date
        let standardizedPath: String
        let cacheKey: String
    }

    private struct ResolvedSpectrumStamp {
        let spectrumID: UUID
        let curveID: UUID
        let wasInputLoaded: Bool
        let cacheKey: String?
        let pathGeneration: UInt64
        let signal: CurveResolutionSignal?
        let pathSignal: CurveResolutionSignal?
        let dataVersion: UInt64
    }

    private struct ResolvedGroupCacheEntry {
        let resolvedGroup: SpectroscopyGroup
        let stamps: [ResolvedSpectrumStamp]
        let globalResetRevision: UInt64
    }

    private struct BatchTarget: Sendable {
        let index: Int
        let file: SpectroscopyFile
        let standardizedPath: String
        let cacheKey: String
    }

    private struct BatchWaiter: Sendable {
        let target: BatchTarget
        let token: UUID
        let waiterID: UUID
        let task: Task<CurveTaskOutcome, Never>
        let startGlobalGeneration: UInt64
        let startPathGeneration: UInt64
    }

    public private(set) var invalidationGeneration: UInt64 = 0
    private var globalResetRevision: UInt64 = 0
    @ObservationIgnored private var globalInvalidationGeneration: UInt64 = 0

    @ObservationIgnored private let curveCache: ByteLRUCache<String, SpectroscopyCurve>
    @ObservationIgnored private let countLimit: Int
    @ObservationIgnored private let totalCostLimit: Int
    @ObservationIgnored private var curveTasks: [String: CurveTaskEntry] = [:]
    @ObservationIgnored private var errorsByCacheKey: [String: String] = [:]
    @ObservationIgnored private var keysByStandardizedPath: [String: Set<String>] = [:]
    @ObservationIgnored private var pathByCacheKey: [String: String] = [:]
    @ObservationIgnored private var pathInvalidationGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var pathSignals: [String: CurveResolutionSignal] = [:]
    @ObservationIgnored private var signalsByCacheKey: [String: CurveResolutionSignal] = [:]
    @ObservationIgnored private var fileIdentityCache: [SpectroscopyFile.ID: CachedFileIdentity] = [:]
    @ObservationIgnored private var resolvedGroupCache: [String: ResolvedGroupCacheEntry] = [:]
    @ObservationIgnored private var groupRenderIDsByStandardizedPath: [String: Set<String>] = [:]
    @ObservationIgnored private let curveLimiter: AsyncLimiter
    @ObservationIgnored private let curveLoader: CurveLoader

    public convenience init(
        concurrencyLimit: Int = SpectroscopyCurvePipeline.defaultConcurrencyLimit,
        countLimit: Int = 256,
        totalCostLimit: Int = 64 * 1024 * 1024
    ) {
        self.init(
            concurrencyLimit: concurrencyLimit,
            countLimit: countLimit,
            totalCostLimit: totalCostLimit,
            curveLoader: { file in
                try Task.checkCancellation()
                return try SpectroscopyParser().loadCurveData(for: file)
            }
        )
    }

    public init(
        concurrencyLimit: Int = SpectroscopyCurvePipeline.defaultConcurrencyLimit,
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

    private func resolvedIdentity(
        for file: SpectroscopyFile
    ) -> (standardizedPath: String, cacheKey: String) {
        if let cached = fileIdentityCache[file.id],
           cached.path == file.path,
           cached.modifiedTime == file.modifiedTime {
            return (cached.standardizedPath, cached.cacheKey)
        }
        let standardizedPath = file.path.standardizedFileURL.path
        let key = Self.cacheKey(
            forStandardizedPath: standardizedPath,
            modifiedTime: file.modifiedTime
        )
        fileIdentityCache[file.id] = CachedFileIdentity(
            path: file.path,
            modifiedTime: file.modifiedTime,
            standardizedPath: standardizedPath,
            cacheKey: key
        )
        return (standardizedPath, key)
    }

    private func signal(forCacheKey key: String) -> CurveResolutionSignal {
        if let existing = signalsByCacheKey[key] {
            return existing
        }
        let created = CurveResolutionSignal()
        signalsByCacheKey[key] = created
        return created
    }

    private func pathSignal(forStandardizedPath path: String) -> CurveResolutionSignal {
        if let existing = pathSignals[path] {
            return existing
        }
        let created = CurveResolutionSignal()
        pathSignals[path] = created
        return created
    }

    public func cachedCurve(for file: SpectroscopyFile) -> SpectroscopyCurve? {
        _ = globalResetRevision
        let (_, key) = resolvedIdentity(for: file)
        _ = signal(forCacheKey: key).uiRevision
        return curveCache.value(forKey: key)
    }

    public func errorMessage(for file: SpectroscopyFile) -> String? {
        _ = globalResetRevision
        let (_, key) = resolvedIdentity(for: file)
        _ = signal(forCacheKey: key).uiRevision
        return errorsByCacheKey[key]
    }

    public func resolveGroup(_ group: SpectroscopyGroup) -> SpectroscopyGroup {
        _ = globalResetRevision
        guard group.spectra.contains(where: { !$0.curve.isDataLoaded }) else {
            return group
        }

        if let cachedEntry = resolvedGroupCache[group.renderID],
           cachedEntry.globalResetRevision == globalResetRevision,
           cachedEntry.stamps.count == group.spectra.count {
            var isValidHit = true
            for index in group.spectra.indices {
                let spectrum = group.spectra[index]
                let stamp = cachedEntry.stamps[index]
                guard stamp.spectrumID == spectrum.id,
                      stamp.curveID == spectrum.curve.id,
                      stamp.wasInputLoaded == spectrum.curve.isDataLoaded else {
                    isValidHit = false
                    break
                }
                if !spectrum.curve.isDataLoaded {
                    let (standardizedPath, key) = resolvedIdentity(for: spectrum)
                    let currentPathGen = pathInvalidationGenerations[standardizedPath] ?? 0
                    guard stamp.cacheKey == key,
                          stamp.pathGeneration == currentPathGen,
                          let sig = stamp.signal,
                          sig.dataVersion == stamp.dataVersion else {
                        isValidHit = false
                        break
                    }
                }
            }
            if isValidHit {
                for stamp in cachedEntry.stamps {
                    if let sig = stamp.signal {
                        _ = sig.uiRevision
                    }
                    if let pSig = stamp.pathSignal {
                        _ = pSig.uiRevision
                    }
                }
                return cachedEntry.resolvedGroup
            }
        }

        var didSubstitute = false
        var resolvedSpectra: [SpectroscopyFile] = []
        resolvedSpectra.reserveCapacity(group.spectra.count)
        var stamps: [ResolvedSpectrumStamp] = []
        stamps.reserveCapacity(group.spectra.count)
        var groupPaths: [String] = []
        groupPaths.reserveCapacity(group.spectra.count)

        for spectrum in group.spectra {
            guard !spectrum.curve.isDataLoaded else {
                resolvedSpectra.append(spectrum)
                stamps.append(
                    ResolvedSpectrumStamp(
                        spectrumID: spectrum.id,
                        curveID: spectrum.curve.id,
                        wasInputLoaded: true,
                        cacheKey: nil,
                        pathGeneration: 0,
                        signal: nil,
                        pathSignal: nil,
                        dataVersion: 0
                    )
                )
                continue
            }
            let (standardizedPath, key) = resolvedIdentity(for: spectrum)
            let sig = signal(forCacheKey: key)
            let pSig = pathSignal(forStandardizedPath: standardizedPath)
            _ = sig.uiRevision
            _ = pSig.uiRevision
            let currentPathGen = pathInvalidationGenerations[standardizedPath] ?? 0
            stamps.append(
                ResolvedSpectrumStamp(
                    spectrumID: spectrum.id,
                    curveID: spectrum.curve.id,
                    wasInputLoaded: false,
                    cacheKey: key,
                    pathGeneration: currentPathGen,
                    signal: sig,
                    pathSignal: pSig,
                    dataVersion: sig.dataVersion
                )
            )
            groupPaths.append(standardizedPath)

            if let loadedCurve = curveCache.value(forKey: key),
               loadedCurve.columnSchema == spectrum.curve.columnSchema {
                didSubstitute = true
                resolvedSpectra.append(spectrum.withCurve(loadedCurve))
            } else {
                resolvedSpectra.append(spectrum)
            }
        }

        let resolvedGroup = didSubstitute
            ? group.replacingSpectraPreservingOrder(resolvedSpectra)
            : group

        if resolvedGroupCache.count >= 512,
           resolvedGroupCache[group.renderID] == nil {
            resolvedGroupCache.removeAll(keepingCapacity: true)
            groupRenderIDsByStandardizedPath.removeAll(keepingCapacity: true)
        }
        resolvedGroupCache[group.renderID] = ResolvedGroupCacheEntry(
            resolvedGroup: resolvedGroup,
            stamps: stamps,
            globalResetRevision: globalResetRevision
        )
        for standardizedPath in groupPaths {
            groupRenderIDsByStandardizedPath[standardizedPath, default: []].insert(group.renderID)
        }
        return resolvedGroup
    }

    internal func resolvedPlotState(
        for group: SpectroscopyGroup,
        visibleSpectra: [SpectroscopyFile]
    ) -> (
        resolvedGroup: SpectroscopyGroup,
        visibleSpectra: [SpectroscopyFile],
        curveErrors: [SpectroscopyFile.ID: String],
        scopedInvalidationToken: UInt64
    ) {
        let resolvedGroup = resolveGroup(group)
        let resolvedVisible: [SpectroscopyFile]
        if visibleSpectra.count == resolvedGroup.spectra.count {
            resolvedVisible = resolvedGroup.spectra
        } else {
            let visibleIDs = Set(visibleSpectra.map(\.id))
            resolvedVisible = resolvedGroup.spectra.filter { visibleIDs.contains($0.id) }
        }

        var curveErrors: [SpectroscopyFile.ID: String] = [:]
        var scopedToken: UInt64 = 14_695_981_039_346_656_037 ^ globalInvalidationGeneration
        scopedToken &*= 1_099_511_628_211
        for spectrum in resolvedVisible {
            let (standardizedPath, key) = resolvedIdentity(for: spectrum)
            _ = pathSignal(forStandardizedPath: standardizedPath).uiRevision
            let pathGen = pathInvalidationGenerations[standardizedPath] ?? 0
            scopedToken = (scopedToken ^ pathGen) &* 1_099_511_628_211

            guard !spectrum.curve.isDataLoaded else { continue }
            _ = signal(forCacheKey: key).uiRevision
            if let message = errorsByCacheKey[key] {
                curveErrors[spectrum.id] = message
            }
        }
        return (resolvedGroup, resolvedVisible, curveErrors, scopedToken)
    }

    public func loadCurves(for spectra: [SpectroscopyFile]) async {
        guard !Task.isCancelled else { return }
        var seenKeys: Set<String> = []
        var targets: [BatchTarget] = []
        targets.reserveCapacity(spectra.count)

        for file in spectra {
            guard !file.curve.isDataLoaded else { continue }
            let (standardizedPath, key) = resolvedIdentity(for: file)
            guard seenKeys.insert(key).inserted else { continue }
            if curveCache.value(forKey: key) != nil {
                continue
            }
            targets.append(
                BatchTarget(
                    index: targets.count,
                    file: file,
                    standardizedPath: standardizedPath,
                    cacheKey: key
                )
            )
        }
        guard !targets.isEmpty else { return }

        if targets.count == 1, let single = targets.first {
            _ = await loadCurve(
                for: single.file,
                standardizedPath: single.standardizedPath,
                cacheKey: single.cacheKey
            )
            return
        }

        let batchSize = 64
        var startIndex = 0
        while startIndex < targets.count {
            guard !Task.isCancelled else { return }
            let endIndex = min(startIndex + batchSize, targets.count)
            await loadBatch(Array(targets[startIndex..<endIndex]))
            startIndex = endIndex
        }
    }

    private func loadBatch(_ initialTargets: [BatchTarget]) async {
        var remaining = initialTargets
        for attempt in 0..<2 {
            guard !Task.isCancelled, !remaining.isEmpty else { return }
            var waiters: [BatchWaiter] = []
            waiters.reserveCapacity(remaining.count)

            for target in remaining {
                if curveCache.value(forKey: target.cacheKey) != nil {
                    continue
                }
                let startGlobalGen = globalInvalidationGeneration
                let startPathGen = pathInvalidationGenerations[target.standardizedPath] ?? 0
                let waiterID = UUID()
                let entry = acquireCurveTask(
                    for: target.file,
                    standardizedPath: target.standardizedPath,
                    cacheKey: target.cacheKey,
                    waiterID: waiterID
                )
                waiters.append(
                    BatchWaiter(
                        target: target,
                        token: entry.token,
                        waiterID: waiterID,
                        task: entry.task,
                        startGlobalGeneration: startGlobalGen,
                        startPathGeneration: startPathGen
                    )
                )
            }
            guard !waiters.isEmpty else { return }

            let outcomes = await Self.awaitBatchOutcomes(
                waiters: waiters,
                onCancelWaiter: { [weak self] waiterID, key, standardizedPath, token in
                    await MainActor.run {
                        self?.cancelCurveWaiter(
                            waiterID,
                            forKey: key,
                            standardizedPath: standardizedPath,
                            token: token
                        )
                    }
                }
            )

            for waiter in waiters {
                removeWaiter(waiter.waiterID, forKey: waiter.target.cacheKey, token: waiter.token)
            }

            if Task.isCancelled {
                for waiter in waiters {
                    pruneUnreferencedKeyIfNeeded(
                        waiter.target.cacheKey,
                        standardizedPath: waiter.target.standardizedPath
                    )
                }
                return
            }

            var waiterByTargetIndex: [Int: BatchWaiter] = Dictionary(minimumCapacity: waiters.count)
            for waiter in waiters {
                waiterByTargetIndex[waiter.target.index] = waiter
            }

            var dirtySignals: [CurveResolutionSignal] = []
            dirtySignals.reserveCapacity(outcomes.count)
            var seenDirtySignalKeys: Set<String> = []
            var retryTargets: [BatchTarget] = []

            for (targetIndex, outcome) in outcomes {
                guard let waiter = waiterByTargetIndex[targetIndex] else { continue }
                let key = waiter.target.cacheKey
                let path = waiter.target.standardizedPath
                let wasInvalidatedDuringWait =
                    waiter.startGlobalGeneration != globalInvalidationGeneration
                    || waiter.startPathGeneration != (pathInvalidationGenerations[path] ?? 0)
                    || waiter.task.isCancelled

                switch outcome {
                case .loaded(let curve) where !wasInvalidatedDuringWait:
                    if !curveCache.contains(key) {
                        insertCachedCurveWithoutNotifying(
                            curve,
                            forKey: key,
                            standardizedPath: path
                        )
                    } else {
                        errorsByCacheKey.removeValue(forKey: key)
                    }
                    if seenDirtySignalKeys.insert(key).inserted {
                        dirtySignals.append(signal(forCacheKey: key))
                    }
                case .loaded, .cancelled:
                    pruneUnreferencedKeyIfNeeded(key, standardizedPath: path)
                    if attempt == 0 {
                        retryTargets.append(waiter.target)
                    }
                case .failed(let message):
                    if wasInvalidatedDuringWait {
                        pruneUnreferencedKeyIfNeeded(key, standardizedPath: path)
                        if attempt == 0 {
                            retryTargets.append(waiter.target)
                        }
                    } else {
                        pathByCacheKey[key] = path
                        keysByStandardizedPath[path, default: []].insert(key)
                        errorsByCacheKey[key] = message
                        if seenDirtySignalKeys.insert(key).inserted {
                            dirtySignals.append(signal(forCacheKey: key))
                        }
                    }
                }
            }

            for sig in dirtySignals {
                sig.dataVersion &+= 1
                sig.uiRevision &+= 1
            }

            remaining = retryTargets
        }
    }

    private nonisolated static func awaitBatchOutcomes(
        waiters: [BatchWaiter],
        onCancelWaiter: @escaping @Sendable (UUID, String, String, UUID) async -> Void
    ) async -> [(Int, CurveTaskOutcome)] {
        await withTaskGroup(of: (Int, CurveTaskOutcome).self) { group in
            for waiter in waiters {
                group.addTask {
                    let outcome = await withTaskCancellationHandler {
                        await waiter.task.value
                    } onCancel: {
                        Task {
                            await onCancelWaiter(
                                waiter.waiterID,
                                waiter.target.cacheKey,
                                waiter.target.standardizedPath,
                                waiter.token
                            )
                        }
                    }
                    return (waiter.target.index, outcome)
                }
            }

            var outcomes: [(Int, CurveTaskOutcome)] = []
            outcomes.reserveCapacity(waiters.count)
            for await item in group {
                outcomes.append(item)
            }
            return outcomes
        }
    }

    public func invalidateAll() {
        curveCache.removeAll()
        keysByStandardizedPath.removeAll()
        pathByCacheKey.removeAll()
        errorsByCacheKey.removeAll()
        pathInvalidationGenerations.removeAll()
        fileIdentityCache.removeAll()
        resolvedGroupCache.removeAll()
        groupRenderIDsByStandardizedPath.removeAll()
        for pathSig in pathSignals.values {
            pathSig.dataVersion &+= 1
            pathSig.uiRevision &+= 1
        }
        pathSignals.removeAll()
        for sig in signalsByCacheKey.values {
            sig.dataVersion &+= 1
            sig.uiRevision &+= 1
        }
        signalsByCacheKey.removeAll()
        globalInvalidationGeneration &+= 1
        invalidationGeneration &+= 1
        globalResetRevision &+= 1
        cancelAll()
    }

    public func invalidate(standardizedPath: String) {
        invalidate(standardizedPaths: [standardizedPath])
    }

    public func invalidate(standardizedPaths: [String]) {
        let uniquePaths = Set(standardizedPaths)
        guard !uniquePaths.isEmpty else { return }
        invalidationGeneration &+= 1

        for path in uniquePaths {
            pathInvalidationGenerations[path, default: 0] &+= 1
            if let pathSig = pathSignals[path] {
                pathSig.dataVersion &+= 1
                pathSig.uiRevision &+= 1
            }
            if let renderIDs = groupRenderIDsByStandardizedPath.removeValue(forKey: path) {
                for renderID in renderIDs {
                    resolvedGroupCache.removeValue(forKey: renderID)
                }
            }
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
                if let sig = signalsByCacheKey[key] {
                    sig.dataVersion &+= 1
                    sig.uiRevision &+= 1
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
    private func loadCurve(
        for file: SpectroscopyFile,
        standardizedPath: String,
        cacheKey key: String
    ) async -> SpectroscopyCurve? {
        guard !Task.isCancelled else { return nil }
        guard !file.curve.isDataLoaded else { return file.curve }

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
                waiterID: waiterID
            )

            let outcome = await Self.awaitSingleOutcome(
                task: entry.task,
                waiterID: waiterID,
                key: key,
                standardizedPath: standardizedPath,
                token: entry.token,
                onCancelWaiter: { [weak self] wID, k, p, tok in
                    await MainActor.run {
                        self?.cancelCurveWaiter(
                            wID,
                            forKey: k,
                            standardizedPath: p,
                            token: tok
                        )
                    }
                }
            )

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
                if let existing = curveCache.value(forKey: key) {
                    return existing
                }
                insertCachedCurveWithoutNotifying(
                    curve,
                    forKey: key,
                    standardizedPath: standardizedPath
                )
                let sig = signal(forCacheKey: key)
                sig.dataVersion &+= 1
                sig.uiRevision &+= 1
                return curve
            case .loaded, .cancelled:
                pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
                if attempt == 0 {
                    continue
                }
                return nil
            case .failed(let message):
                if wasInvalidatedDuringWait {
                    pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
                    if attempt == 0 {
                        continue
                    }
                    return nil
                }
                pathByCacheKey[key] = standardizedPath
                keysByStandardizedPath[standardizedPath, default: []].insert(key)
                errorsByCacheKey[key] = message
                let sig = signal(forCacheKey: key)
                sig.dataVersion &+= 1
                sig.uiRevision &+= 1
                return nil
            }
        }
        return nil
    }

    private nonisolated static func awaitSingleOutcome(
        task: Task<CurveTaskOutcome, Never>,
        waiterID: UUID,
        key: String,
        standardizedPath: String,
        token: UUID,
        onCancelWaiter: @escaping @Sendable (UUID, String, String, UUID) async -> Void
    ) async -> CurveTaskOutcome {
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task {
                await onCancelWaiter(waiterID, key, standardizedPath, token)
            }
        }
    }

    private func acquireCurveTask(
        for file: SpectroscopyFile,
        standardizedPath: String,
        cacheKey: String,
        waiterID: UUID
    ) -> CurveTaskEntry {
        if var existing = curveTasks[cacheKey] {
            existing.waiterIDs.insert(waiterID)
            curveTasks[cacheKey] = existing
            return existing
        }

        let token = UUID()
        let limiter = curveLimiter
        let loader = curveLoader
        let task = Task.detached(priority: .userInitiated) { () -> CurveTaskOutcome in
            if Task.isCancelled { return .cancelled }
            return await Self.executeCurveLoad(
                for: file,
                limiter: limiter,
                loader: loader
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

    private nonisolated static func executeCurveLoad(
        for file: SpectroscopyFile,
        limiter: AsyncLimiter,
        loader: @escaping CurveLoader
    ) async -> CurveTaskOutcome {
        guard await limiter.acquire() else {
            return .cancelled
        }

        let outcome: CurveTaskOutcome
        if Task.isCancelled {
            outcome = .cancelled
        } else {
            do {
                let loadedCurve = try await loader(file)
                outcome = Task.isCancelled ? .cancelled : .loaded(loadedCurve)
            } catch is CancellationError {
                outcome = .cancelled
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                outcome = .failed(message)
            }
        }
        await limiter.release()
        return outcome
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

    private func insertCachedCurveWithoutNotifying(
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
    }

    private func evictCachedKey(_ key: String) {
        curveCache.removeValue(forKey: key)
        signalsByCacheKey[key]?.dataVersion &+= 1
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
