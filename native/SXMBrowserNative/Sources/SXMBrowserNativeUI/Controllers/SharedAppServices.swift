import Foundation
import SXMBrowserAppCore

/// Process-wide read/store services shared across independent window `AppModel` instances
/// so multiple windows share a single 512 MiB matrix cache budget and serialized metadata store.
@MainActor
public final class SharedAppServices {
    public static let shared = SharedAppServices()

    public let matrixCacheByteLimit: Int
    public let matrixCache: MatrixLoadCache
    public let metadataStore: DatasetMetadataStore

    public init(
        matrixCacheByteLimit: Int = MatrixCacheBudget.defaultByteLimit,
        metadataStore: DatasetMetadataStore = DatasetMetadataStore()
    ) {
        self.matrixCacheByteLimit = matrixCacheByteLimit
        self.matrixCache = MatrixLoadCache(byteLimit: matrixCacheByteLimit)
        self.metadataStore = metadataStore
    }
}
