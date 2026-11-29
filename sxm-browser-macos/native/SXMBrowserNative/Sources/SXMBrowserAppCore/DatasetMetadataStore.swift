import Foundation

public struct DatasetMetadataFileStamp: Equatable, Hashable, Sendable {
    public let modifiedTime: TimeInterval
    public let fileSize: UInt64

    public init(modifiedTime: TimeInterval, fileSize: UInt64) {
        self.modifiedTime = modifiedTime
        self.fileSize = fileSize
    }
}

public protocol DatasetMetadataFileAccess: Sendable {
    func fileExists(at url: URL) -> Bool
    func createDirectory(at url: URL) throws
    func readData(at url: URL) throws -> Data
    func writeDataAtomically(_ data: Data, to url: URL) throws
    func removeItem(at url: URL) throws
    func fileStamp(at url: URL) throws -> DatasetMetadataFileStamp?
}

public extension DatasetMetadataFileAccess {
    func fileStamp(at url: URL) throws -> DatasetMetadataFileStamp? {
        nil
    }
}

public struct FoundationDatasetMetadataFileAccess:
    DatasetMetadataFileAccess,
    Sendable
{
    public init() {}

    public func fileExists(at url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
    }

    public func readData(at url: URL) throws -> Data {
        try coordinateReading(at: url) { coordinatedURL in
            try Data(contentsOf: coordinatedURL)
        }
    }

    public func writeDataAtomically(_ data: Data, to url: URL) throws {
        try coordinateWriting(at: url, options: .forReplacing) { coordinatedURL in
            try data.write(to: coordinatedURL, options: .atomic)
        }
    }

    public func removeItem(at url: URL) throws {
        try coordinateWriting(at: url, options: .forDeleting) { coordinatedURL in
            try FileManager.default.removeItem(at: coordinatedURL)
        }
    }

    public func fileStamp(at url: URL) throws -> DatasetMetadataFileStamp? {
        try coordinateReading(
            at: url,
            options: .withoutChanges
        ) { coordinatedURL in
            guard FileManager.default.fileExists(
                atPath: coordinatedURL.path
            ) else {
                return nil
            }
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(
                    atPath: coordinatedURL.path
                )
            } catch let error as CocoaError
                where error.code == .fileReadNoSuchFile
                    || error.code == .fileNoSuchFile
            {
                return nil
            }
            guard let modifiedDate = attributes[.modificationDate] as? Date,
                  let fileSize = (attributes[.size] as? NSNumber)?.uint64Value
            else {
                return nil
            }
            return DatasetMetadataFileStamp(
                modifiedTime: modifiedDate.timeIntervalSince1970,
                fileSize: fileSize
            )
        }
    }

    private enum CoordinationMode {
        case reading(NSFileCoordinator.ReadingOptions)
        case writing(NSFileCoordinator.WritingOptions)
    }

    private func coordinateReading<Result>(
        at url: URL,
        options: NSFileCoordinator.ReadingOptions = [],
        operation: (URL) throws -> Result
    ) throws -> Result {
        try withCoordinatedResult(
            at: url,
            mode: .reading(options),
            failureCode: .fileReadUnknown,
            operation: operation
        )
    }

    private func coordinateWriting<Result>(
        at url: URL,
        options: NSFileCoordinator.WritingOptions = [],
        operation: (URL) throws -> Result
    ) throws -> Result {
        try withCoordinatedResult(
            at: url,
            mode: .writing(options),
            failureCode: .fileWriteUnknown,
            operation: operation
        )
    }

    private func withCoordinatedResult<Result>(
        at url: URL,
        mode: CoordinationMode,
        failureCode: CocoaError.Code,
        operation: (URL) throws -> Result
    ) throws -> Result {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var operationResult: Swift.Result<Result, any Error>?
        let accessor: (URL) -> Void = { coordinatedURL in
            operationResult = Swift.Result {
                try operation(coordinatedURL)
            }
        }
        switch mode {
        case let .reading(options):
            coordinator.coordinate(
                readingItemAt: url,
                options: options,
                error: &coordinatorError,
                byAccessor: accessor
            )
        case let .writing(options):
            coordinator.coordinate(
                writingItemAt: url,
                options: options,
                error: &coordinatorError,
                byAccessor: accessor
            )
        }
        if let coordinatorError {
            throw coordinatorError
        }
        guard let operationResult else {
            throw CocoaError(failureCode)
        }
        return try operationResult.get()
    }
}

public enum MetadataSalvageScope: String, Equatable, Sendable {
    case dataset
    case tag
    case tagMemberPath
    case manualAssociation
    case hiddenDATPath
    case spectrumAxisPreference
    case lastOpenedDatasetID
}

public struct MetadataSalvageIssue: Equatable, Sendable {
    public let scope: MetadataSalvageScope
    public let datasetID: UUID?
    public let datasetPath: String?
    public let reason: String

    public init(
        scope: MetadataSalvageScope,
        datasetID: UUID? = nil,
        datasetPath: String? = nil,
        reason: String
    ) {
        self.scope = scope
        self.datasetID = datasetID
        self.datasetPath = datasetPath
        self.reason = reason
    }
}

public struct DatasetMetadataLoadOutcome: Equatable, Sendable {
    public let document: DatasetMetadataDocumentV1
    public let salvagedIssues: [MetadataSalvageIssue]

    public init(
        document: DatasetMetadataDocumentV1,
        salvagedIssues: [MetadataSalvageIssue]
    ) {
        self.document = document
        self.salvagedIssues = salvagedIssues
    }
}

public enum DatasetMetadataStoreError: Error, Equatable, Sendable {
    case readFailed(fileURL: URL, message: String)
    case corruptDocument(fileURL: URL, message: String)
    case unsupportedSchemaVersion(fileURL: URL, version: Int)
    case encodingFailed(message: String)
    case directoryCreationFailed(directoryURL: URL, message: String)
    case writeFailed(
        fileURL: URL,
        message: String,
        rollbackFailure: String?
    )
    case verificationFailed(
        fileURL: URL,
        message: String,
        rollbackFailure: String?
    )
}

extension DatasetMetadataStoreError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case let .readFailed(fileURL, message):
            "Could not read metadata at \(fileURL.path): \(message)"
        case let .corruptDocument(fileURL, message):
            "Metadata at \(fileURL.path) is invalid: \(message)"
        case let .unsupportedSchemaVersion(fileURL, version):
            "Metadata at \(fileURL.path) uses unsupported schema version "
                + "\(version)."
        case let .encodingFailed(message):
            "Could not encode metadata: \(message)"
        case let .directoryCreationFailed(directoryURL, message):
            "Could not create \(directoryURL.path): \(message)"
        case let .writeFailed(fileURL, message, rollbackFailure):
            operationDescription(
                prefix: "Could not write metadata at \(fileURL.path)",
                message: message,
                rollbackFailure: rollbackFailure
            )
        case let .verificationFailed(
            fileURL,
            message,
            rollbackFailure
        ):
            operationDescription(
                prefix: "Could not verify metadata at \(fileURL.path)",
                message: message,
                rollbackFailure: rollbackFailure
            )
        }
    }

    private func operationDescription(
        prefix: String,
        message: String,
        rollbackFailure: String?
    ) -> String {
        var description = "\(prefix): \(message)"
        if let rollbackFailure {
            description += " Rollback also failed: \(rollbackFailure)"
        }
        return description
    }
}

public actor DatasetMetadataStore {
    public nonisolated static var defaultFileURL: URL {
        let applicationSupportURL = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        return applicationSupportURL
            .appendingPathComponent("SXM Browser", isDirectory: true)
            .appendingPathComponent("metadata-v1.json", isDirectory: false)
    }

    public nonisolated let fileURL: URL
    public private(set) var publishedDocument: DatasetMetadataDocumentV1?

    private let fileAccess: any DatasetMetadataFileAccess
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    private var cachedDocument: CachedDocument?

    public init(
        fileURL: URL = DatasetMetadataStore.defaultFileURL,
        fileAccess: any DatasetMetadataFileAccess =
            FoundationDatasetMetadataFileAccess()
    ) {
        self.fileURL = fileURL.standardizedFileURL
        self.fileAccess = fileAccess

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = decoder
    }

    @discardableResult
    public func load() throws -> DatasetMetadataDocumentV1 {
        guard fileAccess.fileExists(at: fileURL) else {
            cachedDocument = nil
            let empty = try DatasetMetadataDocumentV1()
            publishedDocument = empty
            return empty
        }

        let stamp = try readFileStamp()
        if let stamp, let cached = cachedDocument, cached.stamp == stamp {
            publishedDocument = cached.document
            return cached.document
        }

        let snapshot = try readExistingSnapshot()
        cachedDocument = stamp.map {
            CachedDocument(stamp: $0, document: snapshot.document)
        }
        publishedDocument = snapshot.document
        return snapshot.document
    }

    public func loadResilient() async throws -> DatasetMetadataLoadOutcome {
        guard fileAccess.fileExists(at: fileURL) else {
            cachedDocument = nil
            let empty = try DatasetMetadataDocumentV1()
            publishedDocument = empty
            return DatasetMetadataLoadOutcome(
                document: empty,
                salvagedIssues: []
            )
        }

        let stamp = try readFileStamp()
        if let stamp, let cached = cachedDocument, cached.stamp == stamp {
            publishedDocument = cached.document
            return DatasetMetadataLoadOutcome(
                document: cached.document,
                salvagedIssues: []
            )
        }

        let data = try readExistingData()
        do {
            let document = try decodeStoredDocument(from: data)
            cachedDocument = stamp.map {
                CachedDocument(stamp: $0, document: document)
            }
            publishedDocument = document
            return DatasetMetadataLoadOutcome(
                document: document,
                salvagedIssues: []
            )
        } catch let error as DatasetMetadataStoreError {
            guard case .corruptDocument = error else {
                cachedDocument = nil
                throw error
            }
        }

        let outcome: DatasetMetadataLoadOutcome
        do {
            outcome = try salvageDocument(from: data)
        } catch {
            cachedDocument = nil
            throw error
        }

        if outcome.salvagedIssues.isEmpty, let stamp {
            cachedDocument = CachedDocument(
                stamp: stamp,
                document: outcome.document
            )
        } else {
            cachedDocument = nil
        }
        publishedDocument = outcome.document
        return outcome
    }

    @discardableResult
    public func backupCorruptDocumentAndReset(
        now: Date = Date()
    ) async throws -> URL {
        cachedDocument = nil
        let originalData = try readExistingData()
        let directoryURL = fileURL.deletingLastPathComponent()
        do {
            try fileAccess.createDirectory(at: directoryURL)
        } catch {
            throw DatasetMetadataStoreError.directoryCreationFailed(
                directoryURL: directoryURL,
                message: errorMessage(error)
            )
        }

        let backupURL = nextBackupFileURL(in: directoryURL, now: now)
        do {
            try fileAccess.writeDataAtomically(originalData, to: backupURL)
        } catch {
            throw DatasetMetadataStoreError.writeFailed(
                fileURL: backupURL,
                message: errorMessage(error),
                rollbackFailure: nil
            )
        }

        let freshDocument = try DatasetMetadataDocumentV1()
        let expectedData = try encode(freshDocument)
        let rollbackSnapshot = DiskSnapshot(
            originalData: originalData,
            document: freshDocument
        )
        try writeAndVerify(expectedData, rollbackSnapshot: rollbackSnapshot)

        if let stamp = try? fileAccess.fileStamp(at: fileURL) {
            cachedDocument = CachedDocument(
                stamp: stamp,
                document: freshDocument
            )
        }
        publishedDocument = freshDocument
        return backupURL
    }

    @discardableResult
    public func backupAndPersistSalvagedDocument(
        _ outcome: DatasetMetadataLoadOutcome,
        now: Date = Date()
    ) async throws -> URL {
        cachedDocument = nil
        let originalData = try readExistingData()
        let directoryURL = fileURL.deletingLastPathComponent()
        do {
            try fileAccess.createDirectory(at: directoryURL)
        } catch {
            throw DatasetMetadataStoreError.directoryCreationFailed(
                directoryURL: directoryURL,
                message: errorMessage(error)
            )
        }

        let backupURL = nextBackupFileURL(in: directoryURL, now: now)
        do {
            try fileAccess.writeDataAtomically(originalData, to: backupURL)
        } catch {
            throw DatasetMetadataStoreError.writeFailed(
                fileURL: backupURL,
                message: errorMessage(error),
                rollbackFailure: nil
            )
        }

        let expectedData = try encode(outcome.document)
        let rollbackSnapshot = DiskSnapshot(
            originalData: originalData,
            document: outcome.document
        )
        try writeAndVerify(expectedData, rollbackSnapshot: rollbackSnapshot)

        if let stamp = try? fileAccess.fileStamp(at: fileURL) {
            cachedDocument = CachedDocument(
                stamp: stamp,
                document: outcome.document
            )
        }
        publishedDocument = outcome.document
        return backupURL
    }

    @discardableResult
    public func transaction(
        _ mutation: @Sendable (
            inout DatasetMetadataDocumentV1
        ) throws -> Void
    ) throws -> DatasetMetadataDocumentV1 {
        cachedDocument = nil
        let snapshot = try loadSnapshot()
        var candidate = snapshot.document
        try mutation(&candidate)

        let expectedData = try encode(candidate)
        let directoryURL = fileURL.deletingLastPathComponent()
        do {
            try fileAccess.createDirectory(at: directoryURL)
        } catch {
            throw DatasetMetadataStoreError.directoryCreationFailed(
                directoryURL: directoryURL,
                message: errorMessage(error)
            )
        }

        try writeAndVerify(expectedData, rollbackSnapshot: snapshot)

        if let stamp = try? fileAccess.fileStamp(at: fileURL) {
            cachedDocument = CachedDocument(stamp: stamp, document: candidate)
        }
        publishedDocument = candidate
        return candidate
    }

    public func dataset(
        forFolderURL folderURL: URL
    ) throws -> DatasetRecordV1? {
        let path = try Self.standardizedFolderPath(for: folderURL)
        return try load().datasets.first { dataset in
            dataset.lastKnownPath == path
        }
    }

    public func lastOpenedDataset() throws -> DatasetRecordV1? {
        let document = try load()
        guard let id = document.lastOpenedDatasetID else { return nil }
        return document.datasets.first { $0.id == id }
    }

    @discardableResult
    public func updateDataset(
        id: UUID,
        updatedAt: Date = .now,
        mutation: @Sendable (
            inout DatasetRecordV1
        ) throws -> Void
    ) throws -> DatasetRecordV1 {
        let verified = try transaction { document in
            guard var dataset = document.datasets.first(where: {
                $0.id == id
            }) else {
                throw DatasetMetadataValidationError.datasetNotFound(id)
            }
            try mutation(&dataset)
            try dataset.markUpdated(at: updatedAt)
            try document.replaceDataset(dataset)
        }
        guard let dataset = verified.datasets.first(where: {
            $0.id == id
        }) else {
            throw DatasetMetadataStoreError.verificationFailed(
                fileURL: fileURL,
                message: "The verified document omitted the updated dataset.",
                rollbackFailure: nil
            )
        }
        return dataset
    }

    @discardableResult
    public func findOrCreateDataset(
        forFolderURL folderURL: URL,
        folderBookmark: Data? = nil,
        updatedAt: Date = .now
    ) throws -> DatasetRecordV1 {
        let path = try Self.standardizedFolderPath(for: folderURL)
        let verified = try transaction { document in
            if var existing = document.datasets.first(where: {
                $0.lastKnownPath == path
            }) {
                try existing.updateFolderIdentity(
                    folderBookmark:
                        folderBookmark ?? existing.folderBookmark,
                    lastKnownPath: path,
                    updatedAt: updatedAt
                )
                document.upsertDataset(existing)
                try document.setLastOpenedDatasetID(existing.id)
            } else {
                let created = try DatasetRecordV1(
                    folderBookmark: folderBookmark,
                    lastKnownPath: path,
                    updatedAt: updatedAt
                )
                document.upsertDataset(created)
                try document.setLastOpenedDatasetID(created.id)
            }
        }
        guard let dataset = verified.datasets.first(where: {
            $0.lastKnownPath == path
        }) else {
            throw DatasetMetadataStoreError.verificationFailed(
                fileURL: fileURL,
                message: "The verified document omitted the opened dataset.",
                rollbackFailure: nil
            )
        }
        return dataset
    }

    @discardableResult
    public func rebindDataset(
        id: UUID,
        toFolderURL folderURL: URL,
        folderBookmark: Data? = nil,
        updatedAt: Date = .now
    ) throws -> DatasetRecordV1 {
        let path = try Self.standardizedFolderPath(for: folderURL)
        let verified = try transaction { document in
            guard var existing = document.datasets.first(where: {
                $0.id == id
            }) else {
                throw DatasetMetadataValidationError.datasetNotFound(id)
            }
            try existing.updateFolderIdentity(
                folderBookmark: folderBookmark ?? existing.folderBookmark,
                lastKnownPath: path,
                updatedAt: updatedAt
            )
            try document.replaceDataset(existing)
            try document.setLastOpenedDatasetID(id)
        }
        guard let dataset = verified.datasets.first(where: {
            $0.id == id
        }) else {
            throw DatasetMetadataStoreError.verificationFailed(
                fileURL: fileURL,
                message: "The verified document omitted the rebound dataset.",
                rollbackFailure: nil
            )
        }
        return dataset
    }

    public nonisolated static func standardizedFolderPath(
        for folderURL: URL
    ) throws -> String {
        guard folderURL.isFileURL else {
            throw DatasetMetadataValidationError.invalidLastKnownPath(
                folderURL.absoluteString
            )
        }
        let path = folderURL.standardizedFileURL.path
            .precomposedStringWithCanonicalMapping
        guard !path.isEmpty else {
            throw DatasetMetadataValidationError.invalidLastKnownPath(
                folderURL.path
            )
        }
        return path
    }

    private func readFileStamp() throws -> DatasetMetadataFileStamp? {
        do {
            return try fileAccess.fileStamp(at: fileURL)
        } catch {
            cachedDocument = nil
            throw DatasetMetadataStoreError.readFailed(
                fileURL: fileURL,
                message: errorMessage(error)
            )
        }
    }

    private func readExistingData() throws -> Data {
        do {
            return try fileAccess.readData(at: fileURL)
        } catch {
            cachedDocument = nil
            throw DatasetMetadataStoreError.readFailed(
                fileURL: fileURL,
                message: errorMessage(error)
            )
        }
    }

    private func readExistingSnapshot() throws -> DiskSnapshot {
        let data = try readExistingData()
        do {
            return DiskSnapshot(
                originalData: data,
                document: try decodeStoredDocument(from: data)
            )
        } catch {
            cachedDocument = nil
            throw error
        }
    }

    private func loadSnapshot() throws -> DiskSnapshot {
        guard fileAccess.fileExists(at: fileURL) else {
            let empty = try DatasetMetadataDocumentV1()
            return DiskSnapshot(
                originalData: nil,
                document: empty
            )
        }
        return try readExistingSnapshot()
    }

    private func writeAndVerify(
        _ expectedData: Data,
        rollbackSnapshot: DiskSnapshot
    ) throws {
        do {
            try fileAccess.writeDataAtomically(expectedData, to: fileURL)
        } catch {
            let rollbackFailure = rollback(to: rollbackSnapshot)
            throw DatasetMetadataStoreError.writeFailed(
                fileURL: fileURL,
                message: errorMessage(error),
                rollbackFailure: rollbackFailure
            )
        }

        do {
            let writtenData = try fileAccess.readData(at: fileURL)
            guard writtenData == expectedData else {
                throw VerificationMismatch()
            }
        } catch {
            let rollbackFailure = rollback(to: rollbackSnapshot)
            throw DatasetMetadataStoreError.verificationFailed(
                fileURL: fileURL,
                message: errorMessage(error),
                rollbackFailure: rollbackFailure
            )
        }
    }

    private func nextBackupFileURL(
        in directoryURL: URL,
        now: Date
    ) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let timestamp = formatter.string(from: now)

        let rawStem = fileURL.deletingPathExtension().lastPathComponent
        let stem = rawStem.isEmpty ? "metadata-v1" : rawStem
        let rawExt = fileURL.pathExtension
        let ext = rawExt.isEmpty ? "json" : rawExt

        var suffix = 0
        while true {
            let filename = suffix == 0
                ? "\(stem).corrupt-\(timestamp).\(ext)"
                : "\(stem).corrupt-\(timestamp)-\(suffix).\(ext)"
            let candidate = directoryURL.appendingPathComponent(
                filename,
                isDirectory: false
            )
            if !fileAccess.fileExists(at: candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    private func salvageDocument(
        from data: Data
    ) throws -> DatasetMetadataLoadOutcome {
        let rawRoot: RawJSON
        do {
            rawRoot = try decoder.decode(RawJSON.self, from: data)
        } catch {
            throw DatasetMetadataStoreError.corruptDocument(
                fileURL: fileURL,
                message: errorMessage(error)
            )
        }

        guard case let .object(root) = rawRoot else {
            throw DatasetMetadataStoreError.corruptDocument(
                fileURL: fileURL,
                message: "Top-level metadata JSON must be an object."
            )
        }

        guard let rawSchemaVersion = root["schemaVersion"],
              let schemaVersion = try? decodeRaw(
                Int.self,
                from: rawSchemaVersion
              ) else {
            throw DatasetMetadataStoreError.corruptDocument(
                fileURL: fileURL,
                message: "Missing or invalid schemaVersion."
            )
        }
        guard schemaVersion == DatasetMetadataDocumentV1.currentSchemaVersion
        else {
            throw DatasetMetadataStoreError.unsupportedSchemaVersion(
                fileURL: fileURL,
                version: schemaVersion
            )
        }

        let rawDatasets: [RawJSON]
        switch root["datasets"] {
        case .none, .some(.null):
            rawDatasets = []
        case let .some(.array(elements)):
            rawDatasets = elements
        case .some:
            throw DatasetMetadataStoreError.corruptDocument(
                fileURL: fileURL,
                message: "Expected datasets to be an array."
            )
        }

        var issues: [MetadataSalvageIssue] = []
        var datasets: [DatasetRecordV1] = []
        var seenDatasetIDs: Set<UUID> = []

        for rawDataset in rawDatasets {
            if let salvaged = salvageDataset(
                from: rawDataset,
                seenDatasetIDs: &seenDatasetIDs,
                issues: &issues
            ) {
                datasets.append(salvaged)
            }
        }

        let resolvedLastOpenedID: UUID?
        switch root["lastOpenedDatasetID"] {
        case .none, .some(.null):
            resolvedLastOpenedID = nil
        case let .some(rawID):
            do {
                let candidateID = try decodeRaw(UUID.self, from: rawID)
                if seenDatasetIDs.contains(candidateID) {
                    resolvedLastOpenedID = candidateID
                } else {
                    issues.append(
                        MetadataSalvageIssue(
                            scope: .lastOpenedDatasetID,
                            datasetID: candidateID,
                            reason: "Last-opened dataset \(candidateID.uuidString) is missing or invalid."
                        )
                    )
                    resolvedLastOpenedID = nil
                }
            } catch {
                issues.append(
                    MetadataSalvageIssue(
                        scope: .lastOpenedDatasetID,
                        reason: errorMessage(error)
                    )
                )
                resolvedLastOpenedID = nil
            }
        }

        let document = try DatasetMetadataDocumentV1(
            schemaVersion: schemaVersion,
            lastOpenedDatasetID: resolvedLastOpenedID,
            datasets: datasets
        )
        return DatasetMetadataLoadOutcome(
            document: document,
            salvagedIssues: issues
        )
    }

    private func salvageDataset(
        from rawDataset: RawJSON,
        seenDatasetIDs: inout Set<UUID>,
        issues: inout [MetadataSalvageIssue]
    ) -> DatasetRecordV1? {
        do {
            let strictRecord = try decodeRaw(
                DatasetRecordV1.self,
                from: rawDataset
            )
            return registerUniqueDataset(
                strictRecord,
                seenDatasetIDs: &seenDatasetIDs,
                issues: &issues
            )
        } catch {
            // Fall through to entry-level salvage inside the dataset object.
        }

        guard case let .object(object) = rawDataset else {
            issues.append(
                MetadataSalvageIssue(
                    scope: .dataset,
                    reason: "Dataset entry is not a JSON object."
                )
            )
            return nil
        }

        let diagnosticID = object["id"].flatMap {
            try? decodeRaw(UUID.self, from: $0)
        }
        let diagnosticPath = object["lastKnownPath"].flatMap {
            try? decodeRaw(String.self, from: $0)
        }

        var headerObject: [String: RawJSON] = [:]
        for key in ["id", "folderBookmark", "lastKnownPath", "updatedAt"] {
            if let value = object[key] {
                headerObject[key] = value
            }
        }

        let baseRecord: DatasetRecordV1
        do {
            let header = try decodeRaw(
                DatasetRecordHeaderWire.self,
                from: .object(headerObject)
            )
            baseRecord = try DatasetRecordV1(
                id: header.id,
                folderBookmark: header.folderBookmark,
                lastKnownPath: header.lastKnownPath,
                updatedAt: header.updatedAt
            )
        } catch {
            issues.append(
                MetadataSalvageIssue(
                    scope: .dataset,
                    datasetID: diagnosticID,
                    datasetPath: diagnosticPath,
                    reason: errorMessage(error)
                )
            )
            return nil
        }

        guard !seenDatasetIDs.contains(baseRecord.id) else {
            issues.append(
                MetadataSalvageIssue(
                    scope: .dataset,
                    datasetID: baseRecord.id,
                    datasetPath: baseRecord.lastKnownPath,
                    reason: errorMessage(
                        DatasetMetadataValidationError.duplicateDatasetID(
                            baseRecord.id
                        )
                    )
                )
            )
            return nil
        }

        let tags = salvageTags(
            from: object["tags"],
            datasetID: baseRecord.id,
            datasetPath: baseRecord.lastKnownPath,
            issues: &issues
        )
        let manualAssociations = salvageManualAssociations(
            from: object["manualAssociations"],
            datasetID: baseRecord.id,
            datasetPath: baseRecord.lastKnownPath,
            issues: &issues
        )
        let hiddenDATPaths = salvageHiddenDATPaths(
            from: object["hiddenDATPaths"],
            datasetID: baseRecord.id,
            datasetPath: baseRecord.lastKnownPath,
            issues: &issues
        )
        let axisPreferences = salvageAxisPreferences(
            from: object["spectrumAxisPreferences"],
            datasetID: baseRecord.id,
            datasetPath: baseRecord.lastKnownPath,
            issues: &issues
        )

        do {
            let salvaged = try DatasetRecordV1(
                id: baseRecord.id,
                folderBookmark: baseRecord.folderBookmark,
                lastKnownPath: baseRecord.lastKnownPath,
                tags: tags,
                manualAssociations: manualAssociations,
                hiddenDATPaths: hiddenDATPaths,
                spectrumAxisPreferences: axisPreferences,
                updatedAt: baseRecord.updatedAt
            )
            return registerUniqueDataset(
                salvaged,
                seenDatasetIDs: &seenDatasetIDs,
                issues: &issues
            )
        } catch {
            issues.append(
                MetadataSalvageIssue(
                    scope: .dataset,
                    datasetID: baseRecord.id,
                    datasetPath: baseRecord.lastKnownPath,
                    reason: errorMessage(error)
                )
            )
            return nil
        }
    }

    private func registerUniqueDataset(
        _ record: DatasetRecordV1,
        seenDatasetIDs: inout Set<UUID>,
        issues: inout [MetadataSalvageIssue]
    ) -> DatasetRecordV1? {
        guard seenDatasetIDs.insert(record.id).inserted else {
            issues.append(
                MetadataSalvageIssue(
                    scope: .dataset,
                    datasetID: record.id,
                    datasetPath: record.lastKnownPath,
                    reason: errorMessage(
                        DatasetMetadataValidationError.duplicateDatasetID(
                            record.id
                        )
                    )
                )
            )
            return nil
        }
        return record
    }

    private func salvageTags(
        from rawValue: RawJSON?,
        datasetID: UUID,
        datasetPath: String,
        issues: inout [MetadataSalvageIssue]
    ) -> [DatasetTagV1] {
        guard let rawTags = rawArray(
            from: rawValue,
            scope: .tag,
            datasetID: datasetID,
            datasetPath: datasetPath,
            issues: &issues
        ) else {
            return []
        }

        var result: [DatasetTagV1] = []
        var seenIDs: Set<UUID> = []
        var seenNames: Set<String> = []
        for rawTag in rawTags {
            do {
                let tag = try salvageSingleTag(
                    rawTag,
                    datasetID: datasetID,
                    datasetPath: datasetPath,
                    seenIDs: &seenIDs,
                    seenNames: &seenNames,
                    issues: &issues
                )
                result.append(tag)
            } catch {
                issues.append(
                    MetadataSalvageIssue(
                        scope: .tag,
                        datasetID: datasetID,
                        datasetPath: datasetPath,
                        reason: errorMessage(error)
                    )
                )
            }
        }
        return result
    }

    private func salvageSingleTag(
        _ rawTag: RawJSON,
        datasetID: UUID,
        datasetPath: String,
        seenIDs: inout Set<UUID>,
        seenNames: inout Set<String>,
        issues: inout [MetadataSalvageIssue]
    ) throws -> DatasetTagV1 {
        if let strictTag = try? decodeRaw(DatasetTagV1.self, from: rawTag) {
            try registerUniqueTag(
                id: strictTag.id,
                name: strictTag.name,
                seenIDs: &seenIDs,
                seenNames: &seenNames
            )
            return strictTag
        }

        guard case let .object(tagObject) = rawTag else {
            throw SalvageMessageError("Tag entry is not a JSON object.")
        }
        guard let rawID = tagObject["id"],
              let rawName = tagObject["name"] else {
            throw DatasetMetadataValidationError.invalidTagName
        }
        let tagID = try decodeRaw(UUID.self, from: rawID)
        let canonicalName = try canonicalTagName(
            try decodeRaw(String.self, from: rawName)
        )
        try registerUniqueTag(
            id: tagID,
            name: canonicalName,
            seenIDs: &seenIDs,
            seenNames: &seenNames
        )
        let validSXMPaths: [DatasetRelativePath] = salvageArray(
            from: tagObject["sxmPaths"],
            scope: .tagMemberPath,
            datasetID: datasetID,
            datasetPath: datasetPath,
            issues: &issues
        ) { rawPath in
            try decodeRaw(
                DatasetRelativePath.self,
                from: rawPath
            ).validated(for: .sxm)
        }
        return try DatasetTagV1(
            id: tagID,
            name: canonicalName,
            sxmPaths: validSXMPaths
        )
    }

    private func registerUniqueTag(
        id: UUID,
        name: String,
        seenIDs: inout Set<UUID>,
        seenNames: inout Set<String>
    ) throws {
        guard seenIDs.insert(id).inserted else {
            throw DatasetMetadataValidationError.duplicateTagID(id)
        }
        let comparisonKey = canonicalTagComparisonKey(name)
        guard seenNames.insert(comparisonKey).inserted else {
            throw DatasetMetadataValidationError.duplicateTagName(name)
        }
    }

    private func salvageManualAssociations(
        from rawValue: RawJSON?,
        datasetID: UUID,
        datasetPath: String,
        issues: inout [MetadataSalvageIssue]
    ) -> [DatasetManualAssociationV1] {
        var targetByDATPath: [
            DatasetRelativePath: DatasetRelativePath
        ] = [:]
        return salvageArray(
            from: rawValue,
            scope: .manualAssociation,
            datasetID: datasetID,
            datasetPath: datasetPath,
            issues: &issues
        ) { rawItem in
            let association = try decodeRaw(
                DatasetManualAssociationV1.self,
                from: rawItem
            )
            if let existing = targetByDATPath[association.datPath] {
                guard existing == association.sxmPath else {
                    throw DatasetMetadataValidationError
                        .conflictingManualAssociation(association.datPath)
                }
                return nil
            }
            targetByDATPath[association.datPath] = association.sxmPath
            return association
        }
    }

    private func salvageHiddenDATPaths(
        from rawValue: RawJSON?,
        datasetID: UUID,
        datasetPath: String,
        issues: inout [MetadataSalvageIssue]
    ) -> [DatasetRelativePath] {
        salvageArray(
            from: rawValue,
            scope: .hiddenDATPath,
            datasetID: datasetID,
            datasetPath: datasetPath,
            issues: &issues
        ) { rawItem in
            try decodeRaw(
                DatasetRelativePath.self,
                from: rawItem
            ).validated(for: .dat)
        }
    }

    private func salvageAxisPreferences(
        from rawValue: RawJSON?,
        datasetID: UUID,
        datasetPath: String,
        issues: inout [MetadataSalvageIssue]
    ) -> [SpectrumAxisPreferenceV1] {
        var selectionByKey: [
            SpectrumAxisPreferenceKeyV1: AxisSelection
        ] = [:]
        return salvageArray(
            from: rawValue,
            scope: .spectrumAxisPreference,
            datasetID: datasetID,
            datasetPath: datasetPath,
            issues: &issues
        ) { rawItem in
            let preference = try decodeRaw(
                SpectrumAxisPreferenceV1.self,
                from: rawItem
            )
            if let existing = selectionByKey[preference.key] {
                guard existing == preference.selection else {
                    throw DatasetMetadataValidationError
                        .conflictingAxisPreference(preference.key)
                }
                return nil
            }
            selectionByKey[preference.key] = preference.selection
            return preference
        }
    }

    private func salvageArray<Element>(
        from rawValue: RawJSON?,
        scope: MetadataSalvageScope,
        datasetID: UUID,
        datasetPath: String,
        issues: inout [MetadataSalvageIssue],
        decode: (RawJSON) throws -> Element?
    ) -> [Element] {
        guard let rawItems = rawArray(
            from: rawValue,
            scope: scope,
            datasetID: datasetID,
            datasetPath: datasetPath,
            issues: &issues
        ) else {
            return []
        }

        var result: [Element] = []
        for rawItem in rawItems {
            do {
                if let element = try decode(rawItem) {
                    result.append(element)
                }
            } catch {
                issues.append(
                    MetadataSalvageIssue(
                        scope: scope,
                        datasetID: datasetID,
                        datasetPath: datasetPath,
                        reason: errorMessage(error)
                    )
                )
            }
        }
        return result
    }

    private func rawArray(
        from rawValue: RawJSON?,
        scope: MetadataSalvageScope,
        datasetID: UUID,
        datasetPath: String,
        issues: inout [MetadataSalvageIssue]
    ) -> [RawJSON]? {
        switch rawValue {
        case .none, .some(.null):
            return nil
        case let .some(.array(elements)):
            return elements
        case .some:
            issues.append(
                MetadataSalvageIssue(
                    scope: scope,
                    datasetID: datasetID,
                    datasetPath: datasetPath,
                    reason: "Expected an array for \(scope.rawValue)."
                )
            )
            return nil
        }
    }

    private func decodeRaw<Value: Decodable>(
        _ type: Value.Type,
        from rawValue: RawJSON
    ) throws -> Value {
        let wrapped = RawJSON.object(["value": rawValue])
        let data = try encoder.encode(wrapped)
        return try decoder.decode(RawBox<Value>.self, from: data).value
    }

    private func encode(
        _ document: DatasetMetadataDocumentV1
    ) throws -> Data {
        do {
            return try encoder.encode(document)
        } catch {
            throw DatasetMetadataStoreError.encodingFailed(
                message: errorMessage(error)
            )
        }
    }

    private func decodeStoredDocument(
        from data: Data
    ) throws -> DatasetMetadataDocumentV1 {
        do {
            return try decodeDocument(from: data)
        } catch let error as DatasetMetadataValidationError {
            if case let .unsupportedSchemaVersion(version) = error {
                throw DatasetMetadataStoreError.unsupportedSchemaVersion(
                    fileURL: fileURL,
                    version: version
                )
            }
            throw DatasetMetadataStoreError.corruptDocument(
                fileURL: fileURL,
                message: errorMessage(error)
            )
        } catch {
            throw DatasetMetadataStoreError.corruptDocument(
                fileURL: fileURL,
                message: errorMessage(error)
            )
        }
    }

    private func decodeDocument(
        from data: Data
    ) throws -> DatasetMetadataDocumentV1 {
        try decoder.decode(DatasetMetadataDocumentV1.self, from: data)
    }

    private func rollback(to snapshot: DiskSnapshot) -> String? {
        do {
            if let originalData = snapshot.originalData {
                try fileAccess.createDirectory(
                    at: fileURL.deletingLastPathComponent()
                )
                try fileAccess.writeDataAtomically(
                    originalData,
                    to: fileURL
                )
            } else if fileAccess.fileExists(at: fileURL) {
                try fileAccess.removeItem(at: fileURL)
            }
            return nil
        } catch {
            return errorMessage(error)
        }
    }
}

private struct CachedDocument: Sendable {
    let stamp: DatasetMetadataFileStamp
    let document: DatasetMetadataDocumentV1
}

private struct DiskSnapshot: Sendable {
    let originalData: Data?
    let document: DatasetMetadataDocumentV1
}

private struct DatasetRecordHeaderWire: Decodable {
    let id: UUID
    let folderBookmark: Data?
    let lastKnownPath: String
    let updatedAt: Date
}

private struct RawBox<Value: Decodable>: Decodable {
    let value: Value
}

private enum RawJSON: Codable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([RawJSON])
    case object([String: RawJSON])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([RawJSON].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: RawJSON].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case let .bool(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .string(value):
            try container.encode(value)
        case let .array(value):
            try container.encode(value)
        case let .object(value):
            try container.encode(value)
        }
    }
}

private struct VerificationMismatch: Error {}

private struct SalvageMessageError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        self.errorDescription = message
    }
}

private func errorMessage(_ error: Error) -> String {
    if let localizedError = error as? LocalizedError,
       let description = localizedError.errorDescription {
        return description
    }
    return String(describing: error)
}
