import AppKit
import CoreGraphics
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

@Observable
@MainActor
public final class ThumbnailPipeline {
    public typealias ImageRenderer = @MainActor (
        _ file: SXMMetadata,
        _ channel: String,
        _ direction: ScanDirection,
        _ processing: ProcessingMode,
        _ palette: PaletteName,
        _ invert: Bool
    ) async -> CGImage?

    private enum ThumbnailTaskOutcome: Sendable {
        case image(CGImage)
        case cancelled
        case failed
    }

    private struct ThumbnailTaskEntry {
        let token: UUID
        let task: Task<ThumbnailTaskOutcome, Never>
        var waiterIDs: Set<UUID>
    }

    public private(set) var invalidationGeneration: UInt64 = 0
    private var globalInvalidationGeneration: UInt64 = 0
    private var invalidationVersionByFileID: [SXMMetadata.ID: UInt64] = [:]

    @ObservationIgnored private let thumbnailCache = NSCache<NSString, NSImage>()
    @ObservationIgnored private var thumbnailTasks: [String: ThumbnailTaskEntry] = [:]
    @ObservationIgnored private var keysByStandardizedPath: [String: Set<String>] = [:]
    @ObservationIgnored private var fileIDsByStandardizedPath: [String: Set<SXMMetadata.ID>] = [:]
    @ObservationIgnored private var pathInvalidationGenerations: [String: UInt64] = [:]
    @ObservationIgnored private let thumbnailLimiter: AsyncLimiter
    @ObservationIgnored private let imageRenderer: ImageRenderer

    public convenience init(
        renderCoordinator: RenderCoordinator,
        concurrencyLimit: Int = 4,
        countLimit: Int = 256,
        totalCostLimit: Int = 64 * 1024 * 1024
    ) {
        self.init(
            concurrencyLimit: concurrencyLimit,
            countLimit: countLimit,
            totalCostLimit: totalCostLimit,
            imageRenderer: { file, channel, direction, processing, palette, invert in
                do {
                    if Task.isCancelled { return nil }
                    let matrix = try await renderCoordinator.matrix(
                        for: file,
                        key: MatrixKey(channel: channel, direction: direction),
                        priority: .utility,
                        cachePolicy: .ephemeral
                    )
                    if Task.isCancelled { return nil }
                    let options = RenderOptions(
                        channel: channel,
                        direction: direction,
                        processing: processing,
                        palette: palette,
                        outputSize: 260,
                        invert: invert,
                        transparentMissingValues: true
                    )
                    return try await runDetachedCancellable(priority: .utility) {
                        try SXMRenderer.renderImage(
                            matrix: matrix,
                            options: options,
                            cancellation: .task
                        )
                    }
                } catch {
                    return nil
                }
            }
        )
    }

    public init(
        concurrencyLimit: Int = 4,
        countLimit: Int = 256,
        totalCostLimit: Int = 64 * 1024 * 1024,
        imageRenderer: @escaping ImageRenderer
    ) {
        self.thumbnailLimiter = AsyncLimiter(limit: concurrencyLimit, order: .lifo)
        self.imageRenderer = imageRenderer
        thumbnailCache.countLimit = countLimit
        thumbnailCache.totalCostLimit = totalCostLimit
    }

    public nonisolated static func cacheKey(
        for file: SXMMetadata,
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode,
        palette: PaletteName,
        invert: Bool
    ) -> String {
        cacheKey(
            forStandardizedPath: file.path.standardizedFileURL.path,
            modifiedTime: file.modifiedTime,
            channel: channel,
            direction: direction,
            processing: processing,
            palette: palette,
            invert: invert
        )
    }

    internal nonisolated static func cacheKey(
        forStandardizedPath standardizedPath: String,
        modifiedTime: Date,
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode,
        palette: PaletteName,
        invert: Bool
    ) -> String {
        let modifiedBits = String(
            modifiedTime.timeIntervalSince1970.bitPattern,
            radix: 16
        )
        return "\(standardizedPath)|\(modifiedBits)|thumb|\(channel)|\(direction.rawValue)|\(processing.rawValue)|\(palette.rawValue)|\(invert)"
    }

    /// Returns an observation-tracked invalidation token scoped to `fileID`
    /// plus global invalidations (`invalidateAll()`), avoiding filesystem calls
    /// inside grid card view bodies.
    public func invalidationToken(for fileID: SXMMetadata.ID) -> String {
        "\(globalInvalidationGeneration):\(invalidationVersionByFileID[fileID] ?? 0)"
    }

    public func thumbnail(
        for file: SXMMetadata,
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode,
        palette: PaletteName,
        invert: Bool
    ) async -> NSImage? {
        guard !Task.isCancelled else { return nil }
        let standardizedPath = file.path.standardizedFileURL.path
        fileIDsByStandardizedPath[standardizedPath, default: []].insert(file.id)
        let key = Self.cacheKey(
            forStandardizedPath: standardizedPath,
            modifiedTime: file.modifiedTime,
            channel: channel,
            direction: direction,
            processing: processing,
            palette: palette,
            invert: invert
        )
        if let cached = thumbnailCache.object(forKey: key as NSString) {
            return cached
        }

        // Allow one automatic retry when an internal task cancellation yields
        // nil while the caller's task is still active, so cards never stick blank.
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            if let cached = thumbnailCache.object(forKey: key as NSString) {
                return cached
            }

            let startGlobalGeneration = globalInvalidationGeneration
            let startPathGeneration = pathInvalidationGenerations[standardizedPath] ?? 0
            let waiterID = UUID()
            let entry = acquireThumbnailTask(
                for: file,
                standardizedPath: standardizedPath,
                cacheKey: key,
                waiterID: waiterID,
                startGlobalGeneration: startGlobalGeneration,
                startPathGeneration: startPathGeneration,
                channel: channel,
                direction: direction,
                processing: processing,
                palette: palette,
                invert: invert
            )

            let outcome = await withTaskCancellationHandler {
                await entry.task.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.cancelThumbnailWaiter(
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
            case .image(let cgImage) where !wasInvalidatedDuringWait:
                if let cached = thumbnailCache.object(forKey: key as NSString) {
                    return cached
                }
                let image = Self.wrapImage(cgImage)
                thumbnailCache.setObject(
                    image,
                    forKey: key as NSString,
                    cost: Self.estimatedImageCost(cgImage)
                )
                keysByStandardizedPath[standardizedPath, default: []].insert(key)
                return image
            case .image, .cancelled:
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

    public func invalidateAll() {
        thumbnailCache.removeAllObjects()
        keysByStandardizedPath.removeAll()
        fileIDsByStandardizedPath.removeAll()
        pathInvalidationGenerations.removeAll()
        invalidationVersionByFileID.removeAll()
        globalInvalidationGeneration &+= 1
        invalidationGeneration &+= 1
        cancelAll()
    }

    /// Evicts cached thumbnails and cancels in-flight renders only for `standardizedPath`.
    public func invalidate(standardizedPath: String) {
        invalidate(standardizedPaths: [standardizedPath])
    }

    /// Evicts cached thumbnails and cancels in-flight renders only for `standardizedPaths`.
    public func invalidate(standardizedPaths: [String]) {
        let uniquePaths = Set(standardizedPaths)
        guard !uniquePaths.isEmpty else { return }
        invalidationGeneration &+= 1

        for path in uniquePaths {
            pathInvalidationGenerations[path, default: 0] &+= 1
            if let fileIDs = fileIDsByStandardizedPath[path] {
                for fileID in fileIDs {
                    invalidationVersionByFileID[fileID, default: 0] &+= 1
                }
            }
            guard let keys = keysByStandardizedPath.removeValue(forKey: path) else {
                continue
            }
            for key in keys {
                thumbnailCache.removeObject(forKey: key as NSString)
                if let entry = thumbnailTasks.removeValue(forKey: key) {
                    entry.task.cancel()
                }
            }
        }
    }

    public func cancelAll() {
        for entry in thumbnailTasks.values {
            entry.task.cancel()
        }
        thumbnailTasks.removeAll()
    }

    internal func cachedImage(forKey key: String) -> NSImage? {
        thumbnailCache.object(forKey: key as NSString)
    }

    internal var waitingCount: Int {
        get async {
            await thumbnailLimiter.waiterCount
        }
    }

    private func acquireThumbnailTask(
        for file: SXMMetadata,
        standardizedPath: String,
        cacheKey: String,
        waiterID: UUID,
        startGlobalGeneration: UInt64,
        startPathGeneration: UInt64,
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode,
        palette: PaletteName,
        invert: Bool
    ) -> ThumbnailTaskEntry {
        if var existing = thumbnailTasks[cacheKey] {
            existing.waiterIDs.insert(waiterID)
            thumbnailTasks[cacheKey] = existing
            return existing
        }

        let token = UUID()
        let task = Task { @MainActor [weak self] () -> ThumbnailTaskOutcome in
            guard let self else { return .failed }
            if Task.isCancelled { return .cancelled }
            return await self.generateThumbnail(
                for: file,
                standardizedPath: standardizedPath,
                cacheKey: cacheKey,
                startGlobalGeneration: startGlobalGeneration,
                startPathGeneration: startPathGeneration,
                channel: channel,
                direction: direction,
                processing: processing,
                palette: palette,
                invert: invert
            )
        }
        let created = ThumbnailTaskEntry(
            token: token,
            task: task,
            waiterIDs: [waiterID]
        )
        thumbnailTasks[cacheKey] = created
        keysByStandardizedPath[standardizedPath, default: []].insert(cacheKey)
        return created
    }

    private func removeWaiter(
        _ waiterID: UUID,
        forKey key: String,
        token: UUID
    ) {
        guard var current = thumbnailTasks[key], current.token == token else {
            return
        }
        current.waiterIDs.remove(waiterID)
        if current.waiterIDs.isEmpty {
            thumbnailTasks.removeValue(forKey: key)
        } else {
            thumbnailTasks[key] = current
        }
    }

    private func cancelThumbnailWaiter(
        _ waiterID: UUID,
        forKey key: String,
        standardizedPath: String,
        token: UUID
    ) {
        guard var entry = thumbnailTasks[key], entry.token == token else {
            return
        }
        entry.waiterIDs.remove(waiterID)
        if entry.waiterIDs.isEmpty {
            thumbnailTasks.removeValue(forKey: key)
            entry.task.cancel()
            pruneUnreferencedKeyIfNeeded(key, standardizedPath: standardizedPath)
        } else {
            thumbnailTasks[key] = entry
        }
    }

    private func pruneUnreferencedKeyIfNeeded(
        _ key: String,
        standardizedPath: String
    ) {
        guard thumbnailCache.object(forKey: key as NSString) == nil,
              thumbnailTasks[key] == nil,
              var keys = keysByStandardizedPath[standardizedPath] else {
            return
        }
        keys.remove(key)
        if keys.isEmpty {
            keysByStandardizedPath.removeValue(forKey: standardizedPath)
        } else {
            keysByStandardizedPath[standardizedPath] = keys
        }
    }

    private func generateThumbnail(
        for file: SXMMetadata,
        standardizedPath: String,
        cacheKey: String,
        startGlobalGeneration: UInt64,
        startPathGeneration: UInt64,
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode,
        palette: PaletteName,
        invert: Bool
    ) async -> ThumbnailTaskOutcome {
        guard await thumbnailLimiter.acquire() else {
            return .cancelled
        }
        defer {
            Task {
                await thumbnailLimiter.release()
            }
        }

        if Task.isCancelled { return .cancelled }
        let cgImage = await imageRenderer(
            file,
            channel,
            direction,
            processing,
            palette,
            invert
        )
        if Task.isCancelled { return .cancelled }
        guard startGlobalGeneration == globalInvalidationGeneration,
              startPathGeneration == (pathInvalidationGenerations[standardizedPath] ?? 0) else {
            return .cancelled
        }
        guard let cgImage else {
            return .failed
        }
        let image = Self.wrapImage(cgImage)
        thumbnailCache.setObject(
            image,
            forKey: cacheKey as NSString,
            cost: Self.estimatedImageCost(cgImage)
        )
        keysByStandardizedPath[standardizedPath, default: []].insert(cacheKey)
        return .image(cgImage)
    }

    private static func wrapImage(_ cgImage: CGImage) -> NSImage {
        NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
    }

    private static func estimatedImageCost(_ image: CGImage) -> Int {
        max(1, image.width) * max(1, image.height) * 4
    }
}
