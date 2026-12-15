import Foundation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private struct StaticFolderBookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? {
        nil
    }

    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? {
        nil
    }
}

private final class InMemoryLegacyTagDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let snapshot: LegacyTagDefaultsSnapshot

    init(snapshot: LegacyTagDefaultsSnapshot) {
        self.snapshot = snapshot
    }

    func migrationCompleted(forKey key: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snapshot
    }

    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.completed = completed
    }
}

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM1bUITests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func waitUntil(
    maxIterations: Int = 200,
    condition: @MainActor () -> Bool
) async {
    for _ in 0..<maxIterations {
        if await condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

@Suite(.serialized)
struct WaveM1bRecoveryAndRegressionTests {
    @MainActor
    @Test
    func prepareDatasetMetadataSurfacesWarningForLegacyMigrationCompletedWithIssues() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let datasetDir = tempDir.appendingPathComponent("dataset", isDirectory: true)
        try FileManager.default.createDirectory(at: datasetDir, withIntermediateDirectories: true)
        let metadataURL = tempDir.appendingPathComponent("metadata-v1.json", isDirectory: false)
        let store = DatasetMetadataStore(fileURL: metadataURL)

        let validKey = LegacyTagMigrator.legacyKeyPrefix
            + Data(datasetDir.standardizedFileURL.path.utf8).base64EncodedString()
        let payloadJSON = """
        {
          "tagNames": ["GoodTag"],
          "taggedFilePathsByTag": {
            "GoodTag": ["\(datasetDir.appendingPathComponent("scan.sxm").path)", "/outside/escape.sxm"]
          }
        }
        """
        let defaults = InMemoryLegacyTagDefaults(
            snapshot: LegacyTagDefaultsSnapshot(
                entries: [
                    LegacyTagDefaultsEntry(key: validKey, data: Data(payloadJSON.utf8)),
                    LegacyTagDefaultsEntry(
                        key: LegacyTagMigrator.legacyKeyPrefix + "not-valid-base64",
                        data: Data("{}".utf8)
                    ),
                ]
            )
        )
        let migrator = LegacyTagMigrator(metadataStore: store, defaults: defaults)
        let model = AppModel(
            metadataStore: store,
            legacyTagMigrator: migrator,
            folderBookmarker: StaticFolderBookmarker()
        )

        let prep = try await model.prepareDatasetMetadata(
            for: datasetDir,
            preferredDatasetID: nil,
            existingBookmark: nil,
            initialWarnings: MetadataWarningCollection()
        )

        #expect(prep.record != nil)
        #expect(prep.record?.tags.map(\.name) == ["GoodTag"])
        #expect(!prep.warnings.isEmpty)
        #expect(prep.warnings.detailText.contains("completed with"))
        #expect(try defaults.migrationCompleted(forKey: LegacyTagMigrator.completionKey))
    }

    @MainActor
    @Test
    func prepareDatasetMetadataRecoversPartiallyCorruptAndTruncatedStores() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let datasetDir = tempDir.appendingPathComponent("dataset", isDirectory: true)
        try FileManager.default.createDirectory(at: datasetDir, withIntermediateDirectories: true)
        let metadataURL = tempDir.appendingPathComponent("metadata-v1.json", isDirectory: false)

        // 1. Partially corrupt metadata: salvageable valid dataset + broken entry.
        let validDatasetID = UUID()
        let validTagID = UUID()
        let partialJSON = """
        {
          "schemaVersion": 1,
          "datasets": [
            {
              "id": "\(validDatasetID.uuidString)",
              "lastKnownPath": "\(datasetDir.standardizedFileURL.path)",
              "updatedAt": 1700000000000,
              "tags": [
                {
                  "id": "\(validTagID.uuidString)",
                  "name": "Kept",
                  "sxmPaths": ["scan.sxm", "../escape.sxm"]
                }
              ]
            },
            {
              "id": "broken-uuid",
              "lastKnownPath": "/tmp/broken"
            }
          ]
        }
        """
        try Data(partialJSON.utf8).write(to: metadataURL)

        let store = DatasetMetadataStore(fileURL: metadataURL)
        let migrator = LegacyTagMigrator(
            metadataStore: store,
            defaults: InMemoryLegacyTagDefaults(snapshot: LegacyTagDefaultsSnapshot(entries: []))
        )
        let model = AppModel(
            metadataStore: store,
            legacyTagMigrator: migrator,
            folderBookmarker: StaticFolderBookmarker()
        )

        let salvagedPrep = try await model.prepareDatasetMetadata(
            for: datasetDir,
            preferredDatasetID: nil,
            existingBookmark: nil,
            initialWarnings: MetadataWarningCollection()
        )
        let salvagedRecord = try #require(salvagedPrep.record)
        #expect(salvagedRecord.id == validDatasetID)
        #expect(salvagedRecord.tags.first?.name == "Kept")
        let salvageBackup = try #require(model.dataset.corruptMetadataBackupURL)
        #expect(FileManager.default.fileExists(atPath: salvageBackup.path))
        #expect(try Data(contentsOf: salvageBackup) == Data(partialJSON.utf8))
        #expect(model.noticePresentation.banner?.severity == .warning)
        #expect(
            model.noticePresentation.banner?.actions
                == [.revealCorruptBackup, .showMetadataDetails]
        )

        // 2. Truncated JSON syntax: backupCorruptDocumentAndReset + re-attempt findOrCreateDataset.
        let truncatedBytes = Data("{truncated-json".utf8)
        try truncatedBytes.write(to: metadataURL)
        let model2 = AppModel(
            metadataStore: DatasetMetadataStore(fileURL: metadataURL),
            legacyTagMigrator: LegacyTagMigrator(
                metadataStore: DatasetMetadataStore(fileURL: metadataURL),
                defaults: InMemoryLegacyTagDefaults(snapshot: LegacyTagDefaultsSnapshot(entries: []))
            ),
            folderBookmarker: StaticFolderBookmarker()
        )
        let resetPrep = try await model2.prepareDatasetMetadata(
            for: datasetDir,
            preferredDatasetID: nil,
            existingBookmark: nil,
            initialWarnings: MetadataWarningCollection()
        )
        let resetRecord = try #require(resetPrep.record)
        #expect(resetRecord.lastKnownPath == datasetDir.standardizedFileURL.path)
        let resetBackup = try #require(model2.dataset.corruptMetadataBackupURL)
        #expect(FileManager.default.fileExists(atPath: resetBackup.path))
        #expect(try Data(contentsOf: resetBackup) == truncatedBytes)
        #expect(model2.noticePresentation.banner?.actions.contains(.revealCorruptBackup) == true)
    }

    @MainActor
    @Test
    func restoreStartupFolderRecoversCorruptMetadataAndOpensFallbackFolder() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previousLastFolder = UserDefaults.standard.object(forKey: BrowserDefaults.lastFolder)
        defer {
            if let previousLastFolder {
                UserDefaults.standard.set(previousLastFolder, forKey: BrowserDefaults.lastFolder)
            } else {
                UserDefaults.standard.removeObject(forKey: BrowserDefaults.lastFolder)
            }
        }

        let fallbackDir = tempDir.appendingPathComponent("fallback", isDirectory: true)
        try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
        UserDefaults.standard.set(fallbackDir.path, forKey: BrowserDefaults.lastFolder)

        let metadataURL = tempDir.appendingPathComponent("metadata-v1.json", isDirectory: false)
        let corruptBytes = Data("{bad-startup-json".utf8)
        try corruptBytes.write(to: metadataURL)

        let store = DatasetMetadataStore(fileURL: metadataURL)
        let model = AppModel(
            metadataStore: store,
            legacyTagMigrator: LegacyTagMigrator(
                metadataStore: store,
                defaults: InMemoryLegacyTagDefaults(snapshot: LegacyTagDefaultsSnapshot(entries: []))
            ),
            folderBookmarker: StaticFolderBookmarker()
        )

        model.openStartupFolder()
        await waitUntil {
            model.datasetLoadState == .ready && model.activeDatasetSession != nil
        }

        #expect(model.datasetLoadState == .ready)
        #expect(model.folder == fallbackDir.standardizedFileURL)
        #expect(model.activeDatasetSession != nil)
        let backupURL = try #require(model.dataset.corruptMetadataBackupURL)
        #expect(try Data(contentsOf: backupURL) == corruptBytes)
        #expect(model.noticePresentation.banner?.actions.contains(.revealCorruptBackup) == true)
        #expect(model.shouldPresentMetadataWarning)
    }

    @MainActor
    @Test
    func failedFolderScanDoesNotPolluteLastFolderOrLastOpenedDataset() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let previousLastFolder = UserDefaults.standard.object(forKey: BrowserDefaults.lastFolder)
        defer {
            if let previousLastFolder {
                UserDefaults.standard.set(previousLastFolder, forKey: BrowserDefaults.lastFolder)
            } else {
                UserDefaults.standard.removeObject(forKey: BrowserDefaults.lastFolder)
            }
        }

        let validDir = tempDir.appendingPathComponent("valid", isDirectory: true)
        try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
        let missingDir = tempDir.appendingPathComponent("does-not-exist", isDirectory: true)

        let metadataURL = tempDir.appendingPathComponent("metadata-v1.json", isDirectory: false)
        let store = DatasetMetadataStore(fileURL: metadataURL)
        let model = AppModel(
            metadataStore: store,
            legacyTagMigrator: LegacyTagMigrator(
                metadataStore: store,
                defaults: InMemoryLegacyTagDefaults(snapshot: LegacyTagDefaultsSnapshot(entries: []))
            ),
            folderBookmarker: StaticFolderBookmarker()
        )

        model.openFolder(validDir)
        await waitUntil {
            model.datasetLoadState == .ready && model.activeDatasetSession != nil
        }

        #expect(UserDefaults.standard.string(forKey: BrowserDefaults.lastFolder) == validDir.standardizedFileURL.path)
        let validDatasetID = try #require(try await store.lastOpenedDataset()?.id)

        model.openFolder(missingDir)
        await waitUntil {
            if case .failed = model.datasetLoadState { return true }
            return false
        }

        // Unreadable/missing folder must leave startup folder & metadata lastOpenedDataset untouched.
        #expect(UserDefaults.standard.string(forKey: BrowserDefaults.lastFolder) == validDir.standardizedFileURL.path)
        #expect(try await store.lastOpenedDataset()?.id == validDatasetID)
    }

    @Test
    func formattedSIUnifiesMicroSymbolAvoids1e02JumpAndRoundTripsEditableText() {
        #expect(AppTheme.formattedSI(1e-6, unit: "") == "1 µ")
        #expect(AppTheme.formattedSI(-2.5e-6, unit: "") == "-2.5 µ")
        #expect(AppTheme.formattedSI(99.5, unit: "") == "99.5")
        #expect(AppTheme.formattedSI(99.95, unit: "") == "100")
        #expect(AppTheme.formattedSI(999.5, unit: "") == "1 k")
        #expect(AppTheme.formattedSI(1e-6, unit: "m") == "1 µm")

        for sample in [0.0, 1e-12, -2.5e-9, 1.5e-6, 4.2e-3, 99.5, 120.0, 2.5e3] {
            let editableText = AppTheme.formattedSI(sample, unit: "")
            let parsed = parseEngineeringDouble(editableText)
            #expect(parsed != nil)
            if let parsed {
                #expect(abs(parsed - sample) <= max(1e-15, abs(sample) * 1e-6))
            }
        }
    }

    @MainActor
    @Test
    func spectroscopyCurvePathBreaksLinesAcrossNonFiniteSamples() {
        let path = SpectroscopyPlotView.curvePath(
            series: (
                x: [0.0, 1.0, 2.0, 3.0, 4.0],
                y: [0.0, 1.0, .nan, 3.0, 4.0]
            ),
            plot: CGRect(x: 0, y: 0, width: 100, height: 100),
            ranges: (xMin: 0, xMax: 4, yMin: 0, yMax: 4),
            liveResizing: false
        )

        var moves: [CGPoint] = []
        var lines: [CGPoint] = []
        path.forEach { element in
            switch element {
            case .move(let point):
                moves.append(point)
            case .line(let point):
                lines.append(point)
            default:
                break
            }
        }

        // Expect two separate segments: (0,0)->(1,1) and (3,3)->(4,4), never bridging across index 2 (NaN).
        #expect(moves.count == 2)
        #expect(lines.count == 2)
        #expect(abs(moves[0].x - 0) < 0.01)
        #expect(abs(lines[0].x - 25) < 0.01)
        #expect(abs(moves[1].x - 75) < 0.01)
        #expect(abs(lines[1].x - 100) < 0.01)
    }
}
