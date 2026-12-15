import Foundation
import SXMBrowserCore

public enum RenderScaleRequest: Hashable, Sendable {
    case automatic
    case locked(min: Double?, max: Double?)
}

public struct ProcessedRenderConfiguration: Hashable, Sendable {
    public let channel: String
    public let direction: ScanDirection
    public let processing: ProcessingMode

    public init(
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode
    ) {
        self.channel = channel
        self.direction = direction
        self.processing = processing
    }
}

public protocol ProcessedRenderConfigurable: Hashable, Sendable {
    var processed: ProcessedRenderConfiguration { get }
    static func configuration(
        from selection: SelectedRenderConfiguration
    ) -> Self
}

public struct ImageRenderConfiguration: ProcessedRenderConfigurable {
    public let processed: ProcessedRenderConfiguration
    public let palette: PaletteName
    public let invert: Bool
    public let scale: RenderScaleRequest

    public init(
        processed: ProcessedRenderConfiguration,
        palette: PaletteName,
        invert: Bool,
        scale: RenderScaleRequest
    ) {
        self.processed = processed
        self.palette = palette
        self.invert = invert
        self.scale = scale
    }

    public static func configuration(
        from selection: SelectedRenderConfiguration
    ) -> ImageRenderConfiguration {
        selection.imageConfiguration
    }
}

public struct HistogramRenderConfiguration: ProcessedRenderConfigurable {
    public let processed: ProcessedRenderConfiguration
    public let bins: Int

    public init(
        processed: ProcessedRenderConfiguration,
        bins: Int
    ) {
        self.processed = processed
        self.bins = bins
    }

    public static func configuration(
        from selection: SelectedRenderConfiguration
    ) -> HistogramRenderConfiguration {
        selection.histogramConfiguration
    }
}

public struct SelectedRenderConfiguration: Hashable, Sendable {
    public let channel: String
    public let direction: ScanDirection
    public let processing: ProcessingMode
    public let palette: PaletteName
    public let invert: Bool
    public let histogramBins: Int
    public let scale: RenderScaleRequest

    public init(
        channel: String,
        direction: ScanDirection,
        processing: ProcessingMode,
        palette: PaletteName,
        invert: Bool,
        histogramBins: Int,
        scale: RenderScaleRequest
    ) {
        self.channel = channel
        self.direction = direction
        self.processing = processing
        self.palette = palette
        self.invert = invert
        self.histogramBins = histogramBins
        self.scale = scale
    }

    public var processedConfiguration: ProcessedRenderConfiguration {
        ProcessedRenderConfiguration(
            channel: channel,
            direction: direction,
            processing: processing
        )
    }

    public var imageConfiguration: ImageRenderConfiguration {
        ImageRenderConfiguration(
            processed: processedConfiguration,
            palette: palette,
            invert: invert,
            scale: scale
        )
    }

    public var histogramConfiguration: HistogramRenderConfiguration {
        HistogramRenderConfiguration(
            processed: processedConfiguration,
            bins: histogramBins
        )
    }
}

public struct ProcessedRenderKey<ID: Hashable & Sendable>: Hashable, Sendable {
    public let datasetRevision: UUID
    public let fileID: ID
    public let modifiedTime: Date?
    public let configuration: ProcessedRenderConfiguration

    public init(
        datasetRevision: UUID,
        fileID: ID,
        modifiedTime: Date? = nil,
        configuration: ProcessedRenderConfiguration
    ) {
        self.datasetRevision = datasetRevision
        self.fileID = fileID
        self.modifiedTime = modifiedTime
        self.configuration = configuration
    }
}

public struct RequestIdentity<
    ID: Hashable & Sendable,
    Configuration: ProcessedRenderConfigurable
>: Hashable, Sendable {
    public let requestID: UUID
    public let datasetRevision: UUID
    public let fileID: ID
    public let modifiedTime: Date?
    public let configuration: Configuration

    public init(
        requestID: UUID = UUID(),
        datasetRevision: UUID,
        fileID: ID,
        modifiedTime: Date? = nil,
        configuration: Configuration
    ) {
        self.requestID = requestID
        self.datasetRevision = datasetRevision
        self.fileID = fileID
        self.modifiedTime = modifiedTime
        self.configuration = configuration
    }

    public var processedKey: ProcessedRenderKey<ID> {
        ProcessedRenderKey(
            datasetRevision: datasetRevision,
            fileID: fileID,
            modifiedTime: modifiedTime,
            configuration: configuration.processed
        )
    }
}

public struct RequestGate<
    ID: Hashable & Sendable,
    Configuration: ProcessedRenderConfigurable
>: Sendable {
    public private(set) var datasetRevision: UUID
    public private(set) var activeRequest: RequestIdentity<ID, Configuration>?

    public init(datasetRevision: UUID = UUID()) {
        self.datasetRevision = datasetRevision
        activeRequest = nil
    }

    public mutating func begin(
        fileID: ID,
        modifiedTime: Date? = nil,
        configuration: SelectedRenderConfiguration,
        requestID: UUID = UUID()
    ) -> RequestIdentity<ID, Configuration> {
        let request = RequestIdentity<ID, Configuration>(
            requestID: requestID,
            datasetRevision: datasetRevision,
            fileID: fileID,
            modifiedTime: modifiedTime,
            configuration: Configuration.configuration(from: configuration)
        )
        activeRequest = request
        return request
    }

    public mutating func invalidate() {
        activeRequest = nil
    }

    public mutating func beginNewDataset(revision: UUID = UUID()) {
        datasetRevision = revision
        activeRequest = nil
    }

    public func accepts(
        _ request: RequestIdentity<ID, Configuration>,
        currentFileID: ID?,
        currentConfiguration: SelectedRenderConfiguration
    ) -> Bool {
        activeRequest == request
            && request.datasetRevision == datasetRevision
            && request.fileID == currentFileID
            && request.configuration
                == Configuration.configuration(from: currentConfiguration)
    }
}

public typealias RenderRequestIdentity<ID: Hashable & Sendable> =
    RequestIdentity<ID, ImageRenderConfiguration>
public typealias RenderRequestGate<ID: Hashable & Sendable> =
    RequestGate<ID, ImageRenderConfiguration>
public typealias HistogramRequestIdentity<ID: Hashable & Sendable> =
    RequestIdentity<ID, HistogramRenderConfiguration>
public typealias HistogramRequestGate<ID: Hashable & Sendable> =
    RequestGate<ID, HistogramRenderConfiguration>
