import Foundation
import SXMBrowserCore

public struct InspectorCoordinatePair:
    Equatable,
    Sendable
{
    public let x: Double
    public let y: Double

    public init?(x: Double, y: Double) {
        guard x.isFinite, y.isFinite else { return nil }
        self.x = x
        self.y = y
    }
}

public struct InspectorHeaderEntry:
    Equatable,
    Hashable,
    Sendable,
    Identifiable
{
    public let key: String
    public let value: String

    public var id: String { key }

    public init(key: String, value: String) {
        self.key = key
        self.value = value
    }
}

public struct FrequencyShiftBounds: Equatable, Sendable {
    public let min: Double
    public let max: Double

    public init?(min: Double, max: Double) {
        guard min.isFinite, max.isFinite, min <= max else { return nil }
        self.min = min
        self.max = max
    }

    public static func from(matrix: Matrix) -> FrequencyShiftBounds? {
        try! from(matrix: matrix, cancellation: .none)
    }

    public static func from(
        matrix: Matrix,
        cancellation: CancellationCheckpoint
    ) throws -> FrequencyShiftBounds? {
        try cancellation.check()
        var minValue = Double.infinity
        var maxValue = -Double.infinity
        for (index, sample) in matrix.values.enumerated() {
            if index.isMultiple(of: 4_096) {
                try cancellation.check()
            }
            guard sample.isFinite else { continue }
            let value = Double(sample)
            if value < minValue { minValue = value }
            if value > maxValue { maxValue = value }
        }
        guard minValue.isFinite, maxValue.isFinite else { return nil }
        return FrequencyShiftBounds(min: minValue, max: maxValue)
    }
}

public struct FrequencyShiftBoundsKey: Hashable, Sendable {
    public let datasetRevision: UUID
    public let fileID: SXMMetadata.ID
    public let standardizedPath: String
    public let modifiedTime: Date
    public let channel: String
    public let direction: ScanDirection

    public init(
        datasetRevision: UUID,
        fileID: SXMMetadata.ID,
        path: URL,
        modifiedTime: Date,
        channel: String,
        direction: ScanDirection
    ) {
        self.datasetRevision = datasetRevision
        self.fileID = fileID
        self.standardizedPath = path.standardizedFileURL.path
        self.modifiedTime = modifiedTime
        self.channel = channel
        self.direction = direction
    }
}

public struct InspectorMetadataPresentation:
    Equatable,
    Sendable
{
    public let recordedTime: Date?
    public let modifiedTime: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scanRangeMeters: InspectorCoordinatePair?
    public let scanOffsetMeters: InspectorCoordinatePair?
    public let scanAngleDegrees: Double?
    public let channelName: String
    public let channelUnit: String
    public let isFrequencyShiftChannel: Bool
    public let sampleBiasVolts: Double?
    public let feedbackControllerName: String?
    public let isFeedbackActive: Bool?
    public let setpointValue: Double?
    public let setpointUnit: String?
    public let setpointRawText: String?
    public let temperatureKelvin: Double?
    public let acquisitionSeconds: Double?
    public let scanSpeedMetersPerSecond: Double?
    public let comment: String?
    public let rawHeaderEntries: [InspectorHeaderEntry]

    public init(
        metadata: SXMMetadata,
        selectedChannelName: String
    ) {
        recordedTime = metadata.recordedTime
        modifiedTime = metadata.modifiedTime
        pixelWidth = max(0, metadata.pixels.width)
        pixelHeight = max(0, metadata.pixels.height)

        if let range = metadata.scanRange,
           range.x > 0,
           range.y > 0 {
            scanRangeMeters = InspectorCoordinatePair(
                x: range.x,
                y: range.y
            )
        } else {
            scanRangeMeters = nil
        }
        if let offset = metadata.scanOffset {
            scanOffsetMeters = InspectorCoordinatePair(
                x: offset.x,
                y: offset.y
            )
        } else {
            scanOffsetMeters = nil
        }
        if let angle = metadata.scanAngle,
           angle.isFinite {
            scanAngleDegrees = angle
        } else {
            scanAngleDegrees = nil
        }

        let selectedChannel = metadata.channels.first {
            $0.name == selectedChannelName
        }
        channelName = selectedChannel?.name
            ?? selectedChannelName
        channelUnit = selectedChannel?.unit ?? ""
        isFrequencyShiftChannel = SXMBrowserCore.isFrequencyShiftChannel(channelName)

        let header = metadata.header
        if let rawBias = Self.headerValue(
            in: header,
            keys: ["BIAS", "Bias>Bias (V)", "Bias>Bias"]
        ), let parsedBias = parseEngineeringDouble(rawBias), parsedBias.isFinite {
            sampleBiasVolts = parsedBias
        } else {
            sampleBiasVolts = nil
        }

        let zRow = Self.parseZControllerRow(
            Self.headerValue(in: header, keys: ["Z-CONTROLLER"])
        )
        feedbackControllerName = Self.headerValue(
            in: header,
            keys: ["Z-Controller>Controller name"]
        ) ?? zRow.name

        if let statusText = Self.headerValue(
            in: header,
            keys: ["Z-Controller>Controller status"]
        ), let parsedStatus = Self.parseBooleanStatus(statusText) {
            isFeedbackActive = parsedStatus
        } else {
            isFeedbackActive = zRow.isActive
        }

        let explicitSetpointText = Self.headerValue(
            in: header,
            keys: ["Z-Controller>Setpoint"]
        )
        let explicitSetpointUnit = Self.headerValue(
            in: header,
            keys: ["Z-Controller>Setpoint unit"]
        )
        if let explicitSetpointText,
           let parsedSetpoint = parseEngineeringDouble(explicitSetpointText),
           parsedSetpoint.isFinite {
            setpointValue = parsedSetpoint
            setpointUnit = explicitSetpointUnit ?? zRow.setpointUnit
            if let unit = setpointUnit, !unit.isEmpty {
                setpointRawText = "\(explicitSetpointText) \(unit)"
            } else {
                setpointRawText = explicitSetpointText
            }
        } else {
            setpointValue = zRow.setpointValue
            setpointUnit = explicitSetpointUnit ?? zRow.setpointUnit
            setpointRawText = zRow.setpointRawText ?? explicitSetpointText
        }

        temperatureKelvin = Self.parsePositiveFinite(
            in: header,
            keys: [
                "Temperature 2>Temperature 2 (K)",
                "Temperature 1>Temperature 1 (K)",
                "REC_TEMP"
            ],
            upperBound: 10_000
        )

        acquisitionSeconds = Self.parsePositiveFinite(
            in: header,
            keys: ["ACQ_TIME", "Acquisition time (s)"],
            upperBound: nil
        )

        scanSpeedMetersPerSecond = Self.parsePositiveFinite(
            in: header,
            keys: [
                "Scan>speed forw. (m/s)",
                "Scan>Speed forw. (m/s)",
                "Scan>speed (m/s)"
            ],
            upperBound: nil
        )

        comment = Self.headerValue(in: header, keys: ["COMMENT", "Comment"])

        var normalizedEntries: [String: String] = [:]
        for (rawKey, rawValue) in header {
            let cleanKey = Self.cleanHeaderKey(rawKey)
            let cleanValue = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanKey.isEmpty, !cleanValue.isEmpty else { continue }
            if normalizedEntries[cleanKey] == nil || rawKey == cleanKey {
                normalizedEntries[cleanKey] = cleanValue
            }
        }
        rawHeaderEntries = normalizedEntries
            .map { InspectorHeaderEntry(key: $0.key, value: $0.value) }
            .sorted { lhs, rhs in
                let order = lhs.key.localizedCaseInsensitiveCompare(rhs.key)
                if order != .orderedSame {
                    return order == .orderedAscending
                }
                return lhs.key < rhs.key
            }
    }

    public func filteredHeaderEntries(matching query: String) -> [InspectorHeaderEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawHeaderEntries }
        return rawHeaderEntries.filter { entry in
            entry.key.localizedCaseInsensitiveContains(trimmed)
                || entry.value.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private static func cleanHeaderKey(_ key: String) -> String {
        var trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(":") && trimmed.hasSuffix(":") && trimmed.count >= 2 {
            trimmed = String(trimmed.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    private static func headerValue(
        in header: [String: String],
        keys: [String]
    ) -> String? {
        for key in keys {
            if let direct = header[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !direct.isEmpty {
                return direct
            }
            if let wrapped = header[":\(key):"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !wrapped.isEmpty {
                return wrapped
            }
        }
        return nil
    }

    private static func parsePositiveFinite(
        in header: [String: String],
        keys: [String],
        upperBound: Double?
    ) -> Double? {
        for key in keys {
            guard let text = headerValue(in: header, keys: [key]),
                  let parsed = parseEngineeringDouble(text),
                  parsed.isFinite,
                  parsed > 0 else {
                continue
            }
            if let upperBound, parsed >= upperBound {
                continue
            }
            return parsed
        }
        return nil
    }

    private static func parseBooleanStatus(_ text: String) -> Bool? {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "on", "true", "yes", "enabled", "active":
            return true
        case "0", "off", "false", "no", "disabled", "inactive":
            return false
        default:
            return nil
        }
    }

    private struct ZControllerRow {
        let name: String?
        let isActive: Bool?
        let setpointValue: Double?
        let setpointUnit: String?
        let setpointRawText: String?
    }

    private static func parseZControllerRow(_ raw: String?) -> ZControllerRow {
        guard let raw, !raw.isEmpty else {
            return ZControllerRow(
                name: nil,
                isActive: nil,
                setpointValue: nil,
                setpointUnit: nil,
                setpointRawText: nil
            )
        }
        let rows = raw
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !rows.isEmpty else {
            return ZControllerRow(
                name: nil,
                isActive: nil,
                setpointValue: nil,
                setpointUnit: nil,
                setpointRawText: nil
            )
        }

        let dataRow: String? = rows.first { row in
            let fields = row.components(separatedBy: "\t").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard fields.count >= 3 else { return false }
            let headerLike = fields[0].caseInsensitiveCompare("Name") == .orderedSame
                && fields[1].caseInsensitiveCompare("on") == .orderedSame
            return !headerLike
        }

        guard let dataRow else {
            return ZControllerRow(
                name: nil,
                isActive: nil,
                setpointValue: nil,
                setpointUnit: nil,
                setpointRawText: nil
            )
        }

        let fields = dataRow
            .components(separatedBy: "\t")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let name = fields.indices.contains(0) && !fields[0].isEmpty ? fields[0] : nil
        let isActive = fields.indices.contains(1) ? parseBooleanStatus(fields[1]) : nil
        let rawSetpoint = fields.indices.contains(2) && !fields[2].isEmpty ? fields[2] : nil

        var setpointValue: Double?
        var setpointUnit: String?
        if let rawSetpoint {
            let parts = rawSetpoint.split(maxSplits: 1, omittingEmptySubsequences: true) {
                $0.isWhitespace
            }
            if let numericToken = parts.first,
               let parsed = parseEngineeringDouble(String(numericToken)),
               parsed.isFinite {
                setpointValue = parsed
                if parts.count > 1 {
                    setpointUnit = String(parts[1])
                }
            }
        }

        return ZControllerRow(
            name: name,
            isActive: isActive,
            setpointValue: setpointValue,
            setpointUnit: setpointUnit,
            setpointRawText: rawSetpoint
        )
    }
}

/// Lightweight card metadata summary that extracts only `BIAS`, `Z-CONTROLLER` setpoint,
/// and timestamp via direct key lookups without normalizing or sorting `rawHeaderEntries`.
public struct SXMCardSummary: Equatable, Sendable {
    public let sampleBiasVolts: Double?
    public let setpointValue: Double?
    public let setpointUnit: String?
    public let setpointRawText: String?
    public let timestamp: Date

    public init(
        sampleBiasVolts: Double?,
        setpointValue: Double?,
        setpointUnit: String?,
        setpointRawText: String?,
        timestamp: Date
    ) {
        self.sampleBiasVolts = sampleBiasVolts
        self.setpointValue = setpointValue
        self.setpointUnit = setpointUnit
        self.setpointRawText = setpointRawText
        self.timestamp = timestamp
    }

    /// Initializes a lightweight card summary directly from `SXMMetadata` using O(1) header lookups.
    public init(metadata: SXMMetadata) {
        let header = metadata.header
        if let rawBias = Self.headerValue(
            in: header,
            keys: ["BIAS", "Bias>Bias (V)", "Bias>Bias"]
        ), let parsedBias = parseEngineeringDouble(rawBias), parsedBias.isFinite {
            sampleBiasVolts = parsedBias
        } else {
            sampleBiasVolts = nil
        }

        let explicitSetpointText = Self.headerValue(
            in: header,
            keys: ["Z-Controller>Setpoint"]
        )
        let explicitSetpointUnit = Self.headerValue(
            in: header,
            keys: ["Z-Controller>Setpoint unit"]
        )
        let rowSetpoint = Self.parseZControllerSetpoint(
            Self.headerValue(in: header, keys: ["Z-CONTROLLER"])
        )

        if let explicitSetpointText,
           let parsedSetpoint = parseEngineeringDouble(explicitSetpointText),
           parsedSetpoint.isFinite {
            setpointValue = parsedSetpoint
            setpointUnit = explicitSetpointUnit ?? rowSetpoint.unit
            if let unit = setpointUnit, !unit.isEmpty {
                setpointRawText = "\(explicitSetpointText) \(unit)"
            } else {
                setpointRawText = explicitSetpointText
            }
        } else {
            setpointValue = rowSetpoint.value
            setpointUnit = explicitSetpointUnit ?? rowSetpoint.unit
            setpointRawText = rowSetpoint.rawText ?? explicitSetpointText
        }

        timestamp = metadata.recordedTime ?? metadata.modifiedTime
    }

    public var formattedBias: String? {
        sampleBiasVolts.map { Self.formattedSI($0, unit: "V") }
    }

    public var formattedSetpoint: String? {
        if let value = setpointValue,
           let unit = setpointUnit,
           !unit.isEmpty {
            if ["A", "V", "Hz", "m"].contains(unit) {
                return Self.formattedSI(value, unit: unit)
            }
            return "\(Self.formattedSI(value, unit: "")) \(unit)"
        }
        if let value = setpointValue {
            return Self.formattedSI(value, unit: "")
        }
        if let raw = setpointRawText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        return nil
    }

    public var formattedBiasAndSetpoint: String? {
        let parts = [formattedBias, formattedSetpoint].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public func formattedTimestamp(
        relativeTo referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        guard timestamp != .distantPast else { return "—" }
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: timestamp
        )
        let year = components.year ?? 0
        let month = components.month ?? 0
        let day = components.day ?? 0
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0

        if calendar.isDate(timestamp, inSameDayAs: referenceDate) {
            return String(
                format: "%02d:%02d",
                locale: Locale(identifier: "en_US_POSIX"),
                hour,
                minute
            )
        }
        if year == calendar.component(.year, from: referenceDate) {
            return String(
                format: "%02d-%02d %02d:%02d",
                locale: Locale(identifier: "en_US_POSIX"),
                month,
                day,
                hour,
                minute
            )
        }
        return String(
            format: "%04d-%02d-%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            year,
            month,
            day
        )
    }

    /// Formats a finite value using SI prefixes with unified `"µ"` and no `1e+02` threshold jump.
    public static func formattedSI(
        _ value: Double,
        unit: String,
        maxFractionDigits: Int = 2
    ) -> String {
        guard value.isFinite else { return "—" }
        let suffix = unit.isEmpty ? "" : " \(unit)"
        if value == 0 || abs(value) < 1e-18 {
            return "0\(suffix)"
        }
        let absValue = abs(value)
        if let prefix = siPrefixes.first(where: { absValue >= $0.scale * 0.9995 }) {
            let scaled = value / prefix.scale
            let number = formatScalar(scaled, maxFractionDigits: maxFractionDigits)
            let prefixedUnit = "\(prefix.symbol)\(unit)"
            return prefixedUnit.isEmpty ? number : "\(number) \(prefixedUnit)"
        }
        return "\(String(format: "%.2e", locale: Locale(identifier: "en_US_POSIX"), value))\(suffix)"
    }

    private static let siPrefixes: [(scale: Double, symbol: String)] = [
        (1e9, "G"),
        (1e6, "M"),
        (1e3, "k"),
        (1.0, ""),
        (1e-3, "m"),
        (1e-6, "µ"),
        (1e-9, "n"),
        (1e-12, "p"),
        (1e-15, "f"),
    ]

    private static func formatScalar(_ value: Double, maxFractionDigits: Int) -> String {
        let magnitude = abs(value)
        let digits: Int
        if magnitude >= 100 {
            digits = 0
        } else if magnitude >= 10 {
            digits = min(maxFractionDigits, 1)
        } else {
            digits = maxFractionDigits
        }
        var text = String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, value)
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }

    private static func headerValue(
        in header: [String: String],
        keys: [String]
    ) -> String? {
        for key in keys {
            if let direct = header[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !direct.isEmpty {
                return direct
            }
            if let wrapped = header[":\(key):"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !wrapped.isEmpty {
                return wrapped
            }
        }
        return nil
    }

    private static func parseZControllerSetpoint(
        _ raw: String?
    ) -> (value: Double?, unit: String?, rawText: String?) {
        guard let raw, !raw.isEmpty else {
            return (nil, nil, nil)
        }
        var result: (value: Double?, unit: String?, rawText: String?) = (nil, nil, nil)
        raw.enumerateLines { line, stop in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let fields = trimmed.split(
                separator: "\t",
                omittingEmptySubsequences: false
            )
            guard fields.count >= 3 else { return }
            let first = fields[0].trimmingCharacters(in: .whitespaces)
            let second = fields[1].trimmingCharacters(in: .whitespaces)
            if first.caseInsensitiveCompare("Name") == .orderedSame
                && second.caseInsensitiveCompare("on") == .orderedSame {
                return
            }
            let rawSetpoint = fields[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawSetpoint.isEmpty else {
                stop = true
                return
            }
            let parts = rawSetpoint.split(maxSplits: 1, omittingEmptySubsequences: true) {
                $0.isWhitespace
            }
            var parsedValue: Double?
            var parsedUnit: String?
            if let numericToken = parts.first,
               let parsed = parseEngineeringDouble(String(numericToken)),
               parsed.isFinite {
                parsedValue = parsed
                if parts.count > 1 {
                    parsedUnit = String(parts[1])
                }
            }
            result = (parsedValue, parsedUnit, rawSetpoint)
            stop = true
        }
        return result
    }
}
