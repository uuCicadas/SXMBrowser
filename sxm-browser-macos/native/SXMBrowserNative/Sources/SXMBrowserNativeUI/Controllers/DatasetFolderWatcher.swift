import CoreServices
import Darwin
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore

public enum DatasetWatchState: Equatable, Sendable {
    case idle
    case watching
    case degraded
}

private final class FSEventCallbackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var isInvalidated = false
    private let handler: @Sendable ([String], [FSEventStreamEventFlags]) -> Void

    init(handler: @escaping @Sendable ([String], [FSEventStreamEventFlags]) -> Void) {
        self.handler = handler
    }

    func invalidate() {
        lock.lock()
        isInvalidated = true
        lock.unlock()
    }

    func deliver(paths: [String], flags: [FSEventStreamEventFlags]) {
        lock.lock()
        let active = !isInvalidated
        lock.unlock()
        guard active else { return }
        handler(paths, flags)
    }
}

private final class FSEventStreamHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var callbackBox: FSEventCallbackBox?

    func replace(stream: FSEventStreamRef, callbackBox: FSEventCallbackBox) {
        stop()
        lock.lock()
        self.stream = stream
        self.callbackBox = callbackBox
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let currentStream = stream
        let currentBox = callbackBox
        stream = nil
        callbackBox = nil
        lock.unlock()

        currentBox?.invalidate()
        if let currentStream {
            FSEventStreamStop(currentStream)
            FSEventStreamInvalidate(currentStream)
            FSEventStreamRelease(currentStream)
        }
    }
}

private func retainFSEventCallbackBox(_ info: UnsafeRawPointer?) -> UnsafeRawPointer? {
    guard let info else { return nil }
    _ = Unmanaged<FSEventCallbackBox>.fromOpaque(info).retain()
    return info
}

private func releaseFSEventCallbackBox(_ info: UnsafeRawPointer?) {
    guard let info else { return }
    Unmanaged<FSEventCallbackBox>.fromOpaque(info).release()
}

private func fsEventsStreamCallback(
    _ streamRef: ConstFSEventStreamRef,
    _ clientCallBackInfo: UnsafeMutableRawPointer?,
    _ numEvents: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIds: UnsafePointer<FSEventStreamEventId>
) {
    guard let clientCallBackInfo else { return }
    let box = Unmanaged<FSEventCallbackBox>.fromOpaque(clientCallBackInfo).takeUnretainedValue()
    guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String],
          !paths.isEmpty else {
        return
    }
    let count = min(numEvents, paths.count)
    var collectedFlags: [FSEventStreamEventFlags] = []
    collectedFlags.reserveCapacity(count)
    for index in 0..<count {
        collectedFlags.append(eventFlags[index])
    }
    box.deliver(paths: Array(paths.prefix(count)), flags: collectedFlags)
}

@MainActor
public final class DatasetFolderWatcher {
    public struct ProbeStamp: Equatable, Sendable {
        public let fileSize: UInt64
        public let modifiedSeconds: Int
        public let modifiedNanoseconds: Int

        public init(fileSize: UInt64, modifiedSeconds: Int, modifiedNanoseconds: Int) {
            self.fileSize = fileSize
            self.modifiedSeconds = modifiedSeconds
            self.modifiedNanoseconds = modifiedNanoseconds
        }
    }

    private struct PendingCandidate {
        let probeID: UUID
        let canonicalKey: String
        let url: URL
        var lastProbe: ProbeStamp
        var consecutiveMatches: Int
        var unchangedValidationFailureCount: Int
    }

    public static let defaultProbeInterval: Duration = .milliseconds(250)
    public static let defaultRequiredStableProbes = 2
    public static let defaultFSEventLatency: CFTimeInterval = 0.2
    private static let maxUnchangedValidationFailures = 24

    public var probeInterval: Duration
    public var requiredStableProbes: Int
    public var fsEventLatency: CFTimeInterval

    public private(set) var state: DatasetWatchState = .idle
    public private(set) var watchedFolderURL: URL?

    public var onStateChanged: (@MainActor (DatasetWatchState) -> Void)?
    public var onReconciliationNeeded: (@MainActor (_ hasDeletionOrRescan: Bool) -> Void)?
    public var isPathSuppressed: (@MainActor (_ canonicalPathKey: String) -> Bool)?

    internal var customStreamStart: (
        (
            _ resolvedFolderPath: String,
            _ latency: CFTimeInterval,
            _ queue: DispatchQueue,
            _ context: inout FSEventStreamContext
        ) -> FSEventStreamRef?
    )?

    private let streamHolder = FSEventStreamHolder()
    private let pendingTaskBag = TrackedTaskBag()
    private let eventQueue = DispatchQueue(
        label: "com.sxmbrowser.dataset-folder-watcher",
        qos: .utility
    )

    private var generation: UInt64 = 0
    private var watchedFolderResolvedKey: String?
    private var pendingCandidates: [String: PendingCandidate] = [:]
    private var pendingTasksByKey: [String: Task<Void, Never>] = [:]
    private var pendingTaskIDsByKey: [String: UUID] = [:]
    private var approvedCandidates: [String: ProbeStamp] = [:]

    public init(
        probeInterval: Duration = DatasetFolderWatcher.defaultProbeInterval,
        requiredStableProbes: Int = DatasetFolderWatcher.defaultRequiredStableProbes,
        fsEventLatency: CFTimeInterval = DatasetFolderWatcher.defaultFSEventLatency
    ) {
        self.probeInterval = probeInterval
        self.requiredStableProbes = max(1, requiredStableProbes)
        self.fsEventLatency = fsEventLatency
    }

    deinit {
        streamHolder.stop()
        pendingTaskBag.cancelAll()
    }

    public var pendingCandidateKeys: Set<String> {
        Set(pendingCandidates.keys)
    }

    public var approvedCandidateKeys: Set<String> {
        Set(approvedCandidates.keys)
    }

    public func isApproved(canonicalKey: String) -> Bool {
        approvedCandidates[canonicalKey] != nil
    }

    public func consumeApproved(canonicalKeys: [String]) {
        for key in canonicalKeys {
            approvedCandidates.removeValue(forKey: key)
        }
    }

    @discardableResult
    public func start(watching folderURL: URL) -> Bool {
        stopInternal(nextState: nil)
        generation &+= 1
        let activeGeneration = generation

        let standardizedFolder = folderURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: standardizedFolder.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            updateState(.degraded)
            return false
        }

        let resolvedFolder = standardizedFolder.resolvingSymlinksInPath().standardizedFileURL
        watchedFolderURL = standardizedFolder
        watchedFolderResolvedKey = Self.canonicalPathKey(resolvedFolder)

        let callbackBox = FSEventCallbackBox { [weak self] paths, flags in
            Task { @MainActor [weak self] in
                self?.handleFSEventBatch(
                    paths: paths,
                    flags: flags,
                    generation: activeGeneration
                )
            }
        }

        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(callbackBox).toOpaque(),
            retain: retainFSEventCallbackBox,
            release: releaseFSEventCallbackBox,
            copyDescription: nil
        )

        let createdStream: FSEventStreamRef?
        if let customStreamStart {
            createdStream = customStreamStart(
                resolvedFolder.path,
                fsEventLatency,
                eventQueue,
                &context
            )
        } else {
            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            )
            createdStream = FSEventStreamCreate(
                kCFAllocatorDefault,
                fsEventsStreamCallback,
                &context,
                [resolvedFolder.path] as CFArray,
                FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                fsEventLatency,
                flags
            )
        }

        guard let stream = createdStream else {
            watchedFolderURL = nil
            watchedFolderResolvedKey = nil
            updateState(.degraded)
            return false
        }

        FSEventStreamSetDispatchQueue(stream, eventQueue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            watchedFolderURL = nil
            watchedFolderResolvedKey = nil
            updateState(.degraded)
            return false
        }

        streamHolder.replace(stream: stream, callbackBox: callbackBox)
        updateState(.watching)
        return true
    }

    public func stop() {
        stopInternal(nextState: .idle)
    }

    public func enqueueCandidateURLs(_ urls: [URL]) {
        guard let watchedFolderURL, let watchedFolderResolvedKey else { return }
        for url in urls {
            guard let normalized = topLevelSupportedURL(
                for: url,
                watchedFolderURL: watchedFolderURL,
                watchedFolderResolvedKey: watchedFolderResolvedKey
            ) else {
                continue
            }
            let key = Self.canonicalPathKey(normalized)
            guard isPathSuppressed?(key) != true else { continue }
            scheduleStabilityCheck(for: normalized, canonicalKey: key, generation: generation)
        }
    }

    internal func handleFSEventBatch(
        paths: [String],
        flags: [FSEventStreamEventFlags],
        generation eventGeneration: UInt64? = nil
    ) {
        if let eventGeneration, eventGeneration != generation {
            return
        }
        guard let watchedFolderURL, let watchedFolderResolvedKey else { return }

        var needsDirectoryRescan = false
        var needsRemovalReconcile = false

        for (rawPath, flag) in zip(paths, flags) {
            if flag & FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagUnmount) != 0 {
                var isDir: ObjCBool = false
                if !FileManager.default.fileExists(atPath: watchedFolderURL.path, isDirectory: &isDir) || !isDir.boolValue {
                    stopInternal(nextState: .degraded)
                    return
                }
                needsDirectoryRescan = true
                needsRemovalReconcile = true
                continue
            }

            if flag & FSEventStreamEventFlags(
                kFSEventStreamEventFlagMustScanSubDirs
                    | kFSEventStreamEventFlagUserDropped
                    | kFSEventStreamEventFlagKernelDropped
            ) != 0 {
                needsDirectoryRescan = true
                needsRemovalReconcile = true
                continue
            }

            let eventURL = URL(fileURLWithPath: rawPath)
            guard let candidateURL = topLevelSupportedURL(
                for: eventURL,
                watchedFolderURL: watchedFolderURL,
                watchedFolderResolvedKey: watchedFolderResolvedKey
            ) else {
                continue
            }

            let key = Self.canonicalPathKey(candidateURL)
            if isPathSuppressed?(key) == true {
                continue
            }

            if Self.probeFile(at: candidateURL) == nil {
                cancelCandidate(forKey: key)
                approvedCandidates.removeValue(forKey: key)
                needsRemovalReconcile = true
            } else {
                scheduleStabilityCheck(
                    for: candidateURL,
                    canonicalKey: key,
                    generation: generation
                )
            }
        }

        if needsDirectoryRescan {
            enqueueTopLevelDirectoryCandidates(
                in: watchedFolderURL,
                watchedFolderResolvedKey: watchedFolderResolvedKey
            )
        }
        if needsRemovalReconcile {
            onReconciliationNeeded?(true)
        }
    }

    private func enqueueTopLevelDirectoryCandidates(
        in folderURL: URL,
        watchedFolderResolvedKey: String
    ) {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls {
            guard let candidateURL = topLevelSupportedURL(
                for: url,
                watchedFolderURL: folderURL,
                watchedFolderResolvedKey: watchedFolderResolvedKey
            ) else {
                continue
            }
            let key = Self.canonicalPathKey(candidateURL)
            guard isPathSuppressed?(key) != true else { continue }
            if pendingCandidates[key] == nil && approvedCandidates[key] == nil {
                scheduleStabilityCheck(for: candidateURL, canonicalKey: key, generation: generation)
            }
        }
    }

    private func scheduleStabilityCheck(
        for url: URL,
        canonicalKey key: String,
        generation expectedGeneration: UInt64
    ) {
        guard let initialProbe = Self.probeFile(at: url) else {
            cancelCandidate(forKey: key)
            approvedCandidates.removeValue(forKey: key)
            onReconciliationNeeded?(true)
            return
        }

        if let existing = pendingCandidates[key],
           existing.lastProbe == initialProbe,
           pendingTasksByKey[key] != nil {
            return
        }

        if approvedCandidates[key] == initialProbe {
            return
        }
        approvedCandidates.removeValue(forKey: key)

        let probeID = UUID()
        pendingTaskIDsByKey[key] = probeID
        pendingTasksByKey[key]?.cancel()
        pendingCandidates[key] = PendingCandidate(
            probeID: probeID,
            canonicalKey: key,
            url: url,
            lastProbe: initialProbe,
            consecutiveMatches: 1,
            unchangedValidationFailureCount: 0
        )

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runStabilityProbeLoop(
                probeID: probeID,
                for: url,
                canonicalKey: key,
                expectedGeneration: expectedGeneration
            )
        }
        pendingTasksByKey[key] = task
        pendingTaskBag.set(task, forKey: key)
    }

    private func runStabilityProbeLoop(
        probeID: UUID,
        for url: URL,
        canonicalKey key: String,
        expectedGeneration: UInt64
    ) async {
        defer {
            if generation == expectedGeneration,
               pendingTaskIDsByKey[key] == probeID {
                pendingTaskIDsByKey.removeValue(forKey: key)
                pendingTasksByKey.removeValue(forKey: key)
                pendingTaskBag.set(nil, forKey: key)
            }
        }

        while !Task.isCancelled {
            let sleepDuration = probeInterval
            do {
                try await Task.sleep(for: sleepDuration)
            } catch {
                return
            }

            guard !Task.isCancelled,
                  generation == expectedGeneration,
                  pendingCandidates[key]?.probeID == probeID else {
                return
            }
            if isPathSuppressed?(key) == true {
                pendingCandidates.removeValue(forKey: key)
                return
            }

            guard let currentProbe = Self.probeFile(at: url) else {
                pendingCandidates.removeValue(forKey: key)
                approvedCandidates.removeValue(forKey: key)
                onReconciliationNeeded?(true)
                return
            }

            guard var candidate = pendingCandidates[key],
                  candidate.probeID == probeID else {
                return
            }
            if currentProbe == candidate.lastProbe {
                candidate.consecutiveMatches += 1
            } else {
                candidate.lastProbe = currentProbe
                candidate.consecutiveMatches = 1
                candidate.unchangedValidationFailureCount = 0
            }
            pendingCandidates[key] = candidate

            guard candidate.consecutiveMatches >= requiredStableProbes else {
                continue
            }

            let isComplete: Bool
            do {
                isComplete = try await Self.validateFileReadinessOffMainActor(url: url)
            } catch is CancellationError {
                return
            } catch {
                isComplete = false
            }

            guard !Task.isCancelled,
                  generation == expectedGeneration,
                  pendingCandidates[key]?.probeID == probeID else {
                return
            }
            guard let postProbe = Self.probeFile(at: url) else {
                pendingCandidates.removeValue(forKey: key)
                approvedCandidates.removeValue(forKey: key)
                onReconciliationNeeded?(true)
                return
            }

            if postProbe != currentProbe {
                if var activeCandidate = pendingCandidates[key],
                   activeCandidate.probeID == probeID {
                    activeCandidate.lastProbe = postProbe
                    activeCandidate.consecutiveMatches = 1
                    activeCandidate.unchangedValidationFailureCount = 0
                    pendingCandidates[key] = activeCandidate
                }
                continue
            }

            if isComplete {
                pendingCandidates.removeValue(forKey: key)
                approvedCandidates[key] = postProbe
                onReconciliationNeeded?(false)
                return
            }

            if var activeCandidate = pendingCandidates[key],
               activeCandidate.probeID == probeID {
                activeCandidate.unchangedValidationFailureCount += 1
                if activeCandidate.unchangedValidationFailureCount >= Self.maxUnchangedValidationFailures {
                    pendingCandidates.removeValue(forKey: key)
                    return
                }
                pendingCandidates[key] = activeCandidate
            }
        }
    }

    private func cancelCandidate(forKey key: String) {
        pendingCandidates.removeValue(forKey: key)
        pendingTaskIDsByKey.removeValue(forKey: key)
        pendingTasksByKey.removeValue(forKey: key)?.cancel()
        pendingTaskBag.set(nil, forKey: key)
    }

    private func cancelAllPendingProbes() {
        pendingCandidates.removeAll()
        pendingTaskIDsByKey.removeAll()
        for task in pendingTasksByKey.values {
            task.cancel()
        }
        pendingTasksByKey.removeAll()
        pendingTaskBag.cancelAll()
    }

    private func stopInternal(nextState: DatasetWatchState?) {
        generation &+= 1
        streamHolder.stop()
        cancelAllPendingProbes()
        approvedCandidates.removeAll()
        watchedFolderURL = nil
        watchedFolderResolvedKey = nil
        if let nextState {
            updateState(nextState)
        }
    }

    private func updateState(_ nextState: DatasetWatchState) {
        guard state != nextState else { return }
        state = nextState
        onStateChanged?(nextState)
    }

    private func topLevelSupportedURL(
        for url: URL,
        watchedFolderURL: URL,
        watchedFolderResolvedKey: String
    ) -> URL? {
        let parentKey = Self.canonicalPathKey(url.deletingLastPathComponent())
        guard parentKey == watchedFolderResolvedKey else { return nil }
        let filename = url.lastPathComponent
        guard !filename.isEmpty, !filename.hasPrefix(".") else { return nil }
        let ext = url.pathExtension.lowercased()
        guard ext == "sxm" || ext == "dat" else { return nil }
        return watchedFolderURL.appendingPathComponent(filename).standardizedFileURL
    }

    public nonisolated static func canonicalPathKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath()
            .standardizedFileURL
            .path
            .precomposedStringWithCanonicalMapping
    }

    public nonisolated static func probeFile(at url: URL) -> ProbeStamp? {
        var fileStat = stat()
        let result = url.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return stat(pathPtr, &fileStat)
        }
        guard result == 0 else { return nil }
        let isRegular = (fileStat.st_mode & S_IFMT) == S_IFREG
        guard isRegular else { return nil }
        return ProbeStamp(
            fileSize: UInt64(max(0, fileStat.st_size)),
            modifiedSeconds: fileStat.st_mtimespec.tv_sec,
            modifiedNanoseconds: fileStat.st_mtimespec.tv_nsec
        )
    }

    private nonisolated static func validateFileReadinessOffMainActor(url: URL) async throws -> Bool {
        try await runDetachedCancellable(priority: .utility) {
            try Task.checkCancellation()
            switch url.pathExtension.lowercased() {
            case "sxm":
                do {
                    try SXMParser().validateCompleteness(url)
                    return true
                } catch let error as CancellationError {
                    throw error
                } catch {
                    return false
                }
            case "dat":
                do {
                    _ = try SpectroscopyParser().loadHeader(url)
                    return true
                } catch let error as CancellationError {
                    throw error
                } catch {
                    return false
                }
            default:
                return false
            }
        }
    }
}
