import CoreGraphics
import Foundation
import SXMBrowserCore
import Testing
@testable import SXMBrowserAppCore

private final class WaveM5LegacyDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [LegacyTagDefaultsEntry]
    private var completed = false

    init(entries: [LegacyTagDefaultsEntry]) {
        self.entries = entries
    }

    func migrationCompleted(forKey key: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return LegacyTagDefaultsSnapshot(entries: entries.filter { $0.key.hasPrefix(keyPrefix) })
    }

    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.completed = completed
    }
}

private final class WaveM5PriorityAndCacheProbe: @unchecked Sendable {
    private actor State {
        var loadCount = 0
        var initialPriority: TaskPriority?
        var escalatedPriority: TaskPriority?
        var started = false
        var released = false
        var startWaiters: [CheckedContinuation<Void, Never>] = []
        var releaseWaiters: [CheckedContinuation<Void, Never>] = []

        func waitStarted() async {
            if started { return }
            await withCheckedContinuation { startWaiters.append($0) }
        }

        func release() {
            released = true
            let waiters = releaseWaiters
            releaseWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        func beginLoad(priority: TaskPriority) async {
            loadCount += 1
            initialPriority = priority
            started = true
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
            if !released {
                await withCheckedContinuation { releaseWaiters.append($0) }
            }
        }

        func recordEscalated(_ priority: TaskPriority) {
            escalatedPriority = priority
        }
    }

    private let state = State()

    var loadCount: Int { get async { await state.loadCount } }
    var initialPriority: TaskPriority? { get async { await state.initialPriority } }
    var escalatedPriority: TaskPriority? { get async { await state.escalatedPriority } }

    func waitStarted() async { await state.waitStarted() }
    func release() async { await state.release() }

    func load(value: Float) async throws -> Matrix {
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
        try Task.checkCancellation()
        await state.recordEscalated(Task.currentPriority)
        return Matrix(width: 2, height: 1, values: [value, value + 1])
    }
}

private struct WaveM5CountingReader: SXMMatrixReading {
    let probe: WaveM5PriorityAndCacheProbe?
    let fallbackValuesByName: [String: Float]

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        if let probe, metadata.filename == "shared_escalate.sxm" {
            return try await probe.load(value: 7)
        }
        let val = fallbackValuesByName[metadata.filename] ?? 1
        return Matrix(width: 2, height: 1, values: [val, val + 1])
    }
}

@Test
func c01AndC02AndC10CombinedRecoverySalvagesInvalidatesStampCacheAndPreventsTagResurrection() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM5AppCore-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let metadataURL = tempDir.appendingPathComponent("metadata-v1.json")
    let validDatasetURL = tempDir.appendingPathComponent("valid-run", isDirectory: true)
    let migratedDatasetURL = tempDir.appendingPathComponent("migrated-run", isDirectory: true)
    try FileManager.default.createDirectory(at: validDatasetURL, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: migratedDatasetURL, withIntermediateDirectories: true)

    let validDatasetID = UUID()
    let keptTagID = UUID()
    let partiallyCorruptJSON = """
    {
      "schemaVersion": 1,
      "lastOpenedDatasetID": "\(validDatasetID.uuidString)",
      "datasets": [
        {
          "id": "\(validDatasetID.uuidString)",
          "lastKnownPath": "\(validDatasetURL.standardizedFileURL.path)",
          "updatedAt": 1700000000000,
          "tags": [
            {
              "id": "\(keptTagID.uuidString)",
              "name": "Kept",
              "sxmPaths": ["good.sxm", "../bad.sxm"]
            }
          ]
        },
        {
          "id": "not-a-uuid",
          "lastKnownPath": "/tmp/corrupt-dataset"
        }
      ]
    }
    """
    let preSalvageBytes = Data(partiallyCorruptJSON.utf8)
    try preSalvageBytes.write(to: metadataURL)

    let store = DatasetMetadataStore(fileURL: metadataURL)

    // C-02: loadResilient salvages valid records, then backupAndPersistSalvagedDocument unlocks writes.
    let outcome = try await store.loadResilient()
    #expect(!outcome.salvagedIssues.isEmpty)
    #expect(outcome.document.datasets.count == 1)
    let backupURL = try await store.backupAndPersistSalvagedDocument(outcome)
    #expect(try Data(contentsOf: backupURL) == preSalvageBytes)

    // C-01: partial legacy migration with 1 malformed key completes with issues and persists valid tags.
    let validKey = LegacyTagMigrator.legacyKeyPrefix
        + Data(migratedDatasetURL.standardizedFileURL.path.utf8).base64EncodedString()
    let validPayload = try JSONSerialization.data(
        withJSONObject: [
            "tagNames": ["Transient"],
            "taggedFilePathsByTag": ["Transient": [migratedDatasetURL.appendingPathComponent("a.sxm").path]],
            "expandedTagNames": [],
        ]
    )
    let badKey = LegacyTagDefaultsEntry(key: LegacyTagMigrator.legacyKeyPrefix + "%%%", data: Data())
    let defaults = WaveM5LegacyDefaults(entries: [
        LegacyTagDefaultsEntry(key: validKey, data: validPayload),
        badKey,
    ])
    let migrator = LegacyTagMigrator(metadataStore: store, defaults: defaults)

    let firstMigration = await migrator.migrateIfNeeded()
    #expect(firstMigration.status == .completedWithIssues)
    #expect(try defaults.migrationCompleted(forKey: LegacyTagMigrator.completionKey))

    let migratedDataset = try #require(await store.dataset(forFolderURL: migratedDatasetURL))
    let transientTag = try #require(migratedDataset.tags.first { $0.name == "Transient" })

    // Delete migrated tag, verify C-10 stamp cache returns empty tags, and re-running migration does not resurrect it.
    _ = try await store.updateDataset(id: migratedDataset.id) { record in
        _ = record.deleteTag(id: transientTag.id)
    }
    #expect(try await store.dataset(forFolderURL: migratedDatasetURL)?.tags.isEmpty == true)

    let secondMigration = await migrator.migrateIfNeeded()
    #expect(secondMigration.status == .alreadyCompleted)
    #expect(try await store.dataset(forFolderURL: migratedDatasetURL)?.tags.isEmpty == true)
    #expect(try await store.dataset(forFolderURL: validDatasetURL)?.tags.map(\.name) == ["Kept"])
}

@MainActor
@Test
func c06AndC07CombinedEscalatesPriorityPromotesToPrimaryAndIsolatesEphemeralEviction() async throws {
    let probe = WaveM5PriorityAndCacheProbe()
    let reader = WaveM5CountingReader(
        probe: probe,
        fallbackValuesByName: [
            "primary_pinned.sxm": 100,
            "thumb_0.sxm": 200,
            "thumb_1.sxm": 201,
            "thumb_2.sxm": 202,
        ]
    )
    // Byte limit 16 allows two 2x1 Float matrices (8 bytes each) in primary LRU.
    let coordinator = RenderCoordinator(
        matrixReader: reader,
        makeMatrixCache: { MatrixLoadCache(byteLimit: 16) }
    )

    func makeMeta(_ name: String) -> SXMMetadata {
        SXMMetadata(
            path: URL(fileURLWithPath: "/tmp/m5-cache/\(name)"),
            filename: name,
            header: [:],
            recordedTime: nil,
            modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
            pixels: (width: 2, height: 1),
            scanRange: nil,
            scanOffset: nil,
            scanAngle: nil,
            scanDir: "down",
            zControllerOn: true,
            channels: [SXMChannel(name: "Z", unit: "m", directions: [.fwd], kind: .topography)],
            defaultChannel: "Z"
        )
    }

    let key = MatrixKey(channel: "Z", direction: .fwd)
    let pinnedFile = makeMeta("primary_pinned.sxm")
    let sharedFile = makeMeta("shared_escalate.sxm")

    let pinned = try await coordinator.matrix(for: pinnedFile, key: key, priority: .userInitiated, cachePolicy: .primary)
    #expect(pinned.values == [100, 101])
    #expect(await coordinator.matrixCache.cachedCount == 1)

    // Start an ephemeral .utility load, then join with .userInitiated .primary (escalates & promotes)
    // plus a second .userInitiated waiter that cancels independently.
    let utilTask = Task(priority: .utility) {
        try await coordinator.matrix(for: sharedFile, key: key, priority: .utility, cachePolicy: .ephemeral)
    }
    await probe.waitStarted()
    #expect(await probe.initialPriority == .utility)

    let primaryJoiner = Task(priority: .userInitiated) {
        try await coordinator.matrix(for: sharedFile, key: key, priority: .userInitiated, cachePolicy: .primary)
    }
    let cancelledJoiner = Task(priority: .userInitiated) {
        do {
            _ = try await coordinator.matrix(for: sharedFile, key: key, priority: .userInitiated, cachePolicy: .primary)
            return false
        } catch is CancellationError {
            return true
        }
    }

    let sharedCacheKey = MatrixCacheKey(
        datasetRevision: coordinator.datasetRevision,
        fileID: sharedFile.id,
        path: sharedFile.path,
        modifiedTime: sharedFile.modifiedTime,
        matrixKey: key
    )
    for _ in 0..<2_000 {
        if await coordinator.matrixCache.activeWaiterCount(for: sharedCacheKey) == 3 {
            break
        }
        await Task.yield()
    }
    #expect(await coordinator.matrixCache.activeWaiterCount(for: sharedCacheKey) == 3)

    cancelledJoiner.cancel()
    #expect(try await cancelledJoiner.value == true)
    #expect(await coordinator.matrixCache.activeWaiterCount(for: sharedCacheKey) == 2)

    await probe.release()
    let utilResult = try await utilTask.value
    let primaryResult = try await primaryJoiner.value
    #expect(utilResult.values == [7, 8])
    #expect(primaryResult.values == [7, 8])
    #expect(await probe.loadCount == 1)
    #expect(await probe.escalatedPriority == .userInitiated)
    #expect(await coordinator.matrixCache.cachedCount == 2)

    // Flood ephemeral loads under tight budget; both primary entries must remain cached.
    for index in 0..<12 {
        let thumb = makeMeta("thumb_\(index).sxm")
        _ = try await coordinator.matrix(for: thumb, key: key, priority: .utility, cachePolicy: .ephemeral)
    }
    #expect(await coordinator.matrixCache.cachedCount == 2)
    #expect(await coordinator.matrixCache.cachedKeysFromLeastToMostRecent.map(\.fileID) == [pinnedFile.id, sharedFile.id])
}
