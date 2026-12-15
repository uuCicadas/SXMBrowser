import Foundation

public enum SpectroscopyKind: String, Codable, Sendable {
    case z
    case bias
    case other

    public var label: String {
        switch self {
        case .z: "Z"
        case .bias: "Bias"
        case .other: "Spectrum"
        }
    }
}

public enum SpectroscopyExperimentIdentity {
    public static func make(
        experiment: String?,
        fallbackKind kind: SpectroscopyKind
    ) -> String {
        let normalized = SpectroscopyColumnSchema.normalize(experiment ?? "")
        return normalized.isEmpty ? kind.rawValue : normalized
    }
}

public struct SpectroscopyColumnSchema: Codable, Hashable, Sendable {
    public let normalizedColumns: [String]
    public let fingerprint: String

    public init(columns: [String]) {
        let normalizedColumns = columns.map(Self.normalize)
        self.normalizedColumns = normalizedColumns
        self.fingerprint = deterministicFingerprint(normalizedColumns)
    }

    public static func normalize(_ column: String) -> String {
        if let asciiNormalized = normalizeASCIIFastPath(column) {
            return asciiNormalized
        }
        return column
            .precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    public static func == (lhs: SpectroscopyColumnSchema, rhs: SpectroscopyColumnSchema) -> Bool {
        lhs.fingerprint == rhs.fingerprint && lhs.normalizedColumns == rhs.normalizedColumns
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(fingerprint)
        hasher.combine(normalizedColumns)
    }

    private static func normalizeASCIIFastPath(_ input: String) -> String? {
        var output: [UInt8] = []
        output.reserveCapacity(input.utf8.count)
        var pendingSpace = false
        for byte in input.utf8 {
            guard byte < 0x80 else { return nil }
            if byte == 0x20 || (byte >= 0x09 && byte <= 0x0D) {
                if !output.isEmpty {
                    pendingSpace = true
                }
                continue
            }
            if pendingSpace {
                output.append(0x20)
                pendingSpace = false
            }
            if byte >= 0x41 && byte <= 0x5A {
                output.append(byte &+ 32)
            } else {
                output.append(byte)
            }
        }
        return String(decoding: output, as: UTF8.self)
    }
}

public struct SpectroscopyGroupKey: Codable, Hashable, Sendable {
    public let kind: SpectroscopyKind
    public let experimentIdentity: String
    public let columnSchema: SpectroscopyColumnSchema
    public let fingerprint: String

    public init(
        kind: SpectroscopyKind,
        experiment: String?,
        columnSchema: SpectroscopyColumnSchema
    ) {
        self.kind = kind
        self.experimentIdentity = SpectroscopyExperimentIdentity.make(
            experiment: experiment,
            fallbackKind: kind
        )
        self.columnSchema = columnSchema
        self.fingerprint = deterministicFingerprint(
            [
                kind.rawValue,
                experimentIdentity,
                columnSchema.fingerprint,
            ]
        )
    }

    public init(
        kind: SpectroscopyKind,
        columnSchema: SpectroscopyColumnSchema
    ) {
        self.init(
            kind: kind,
            experiment: nil,
            columnSchema: columnSchema
        )
    }
}

public struct SpectroscopyCurve: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let filename: String
    public let modifiedTime: Date
    public let columns: [String]
    public let valuesByColumn: [String: [Double]]
    public let x: [Double]
    public let y: [Double]
    public let columnSchema: SpectroscopyColumnSchema
    public let isDataLoaded: Bool

    public init(
        id: UUID = UUID(),
        filename: String,
        modifiedTime: Date,
        columns: [String],
        valuesByColumn: [String: [Double]],
        x: [Double],
        y: [Double],
        isDataLoaded: Bool = true
    ) {
        self.init(
            id: id,
            filename: filename,
            modifiedTime: modifiedTime,
            columns: columns,
            valuesByColumn: valuesByColumn,
            x: x,
            y: y,
            columnSchema: nil,
            isDataLoaded: isDataLoaded
        )
    }

    package init(
        id: UUID = UUID(),
        filename: String,
        modifiedTime: Date,
        columns: [String],
        valuesByColumn: [String: [Double]],
        x: [Double],
        y: [Double],
        columnSchema: SpectroscopyColumnSchema?,
        isDataLoaded: Bool = true
    ) {
        self.id = id
        self.filename = filename
        self.modifiedTime = modifiedTime
        self.columns = columns
        self.valuesByColumn = valuesByColumn
        self.x = x
        self.y = y
        self.columnSchema = columnSchema ?? SpectroscopyColumnSchema(columns: columns)
        self.isDataLoaded = isDataLoaded
    }

    public func points(xColumn: String, yColumn: String) -> [(x: Double, y: Double)]? {
        guard let xKey = columnKey(matching: xColumn),
              let yKey = columnKey(matching: yColumn),
              let xs = valuesByColumn[xKey],
              let ys = valuesByColumn[yKey] else {
            return nil
        }
        return Self.finitePoints(xs: xs, ys: ys)
    }

    fileprivate func points(xColumnIndex: Int, yColumnIndex: Int) -> [(x: Double, y: Double)]? {
        guard columns.indices.contains(xColumnIndex),
              columns.indices.contains(yColumnIndex),
              let xs = valuesByColumn[columns[xColumnIndex]],
              let ys = valuesByColumn[columns[yColumnIndex]] else {
            return nil
        }
        return Self.finitePoints(xs: xs, ys: ys)
    }

    static func finitePoints(xs: [Double], ys: [Double]) -> [(x: Double, y: Double)] {
        zip(xs, ys).compactMap { x, y in
            guard x.isFinite, y.isFinite else { return nil }
            return (x: x, y: y)
        }
    }

    private func columnKey(matching requestedColumn: String) -> String? {
        if valuesByColumn[requestedColumn] != nil {
            return requestedColumn
        }
        let normalizedRequested = SpectroscopyColumnSchema.normalize(requestedColumn)
        let matches = columns.filter {
            SpectroscopyColumnSchema.normalize($0) == normalizedRequested
        }
        guard matches.count == 1 else { return nil }
        return matches[0]
    }
}

public struct SpectroscopyFile: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let path: URL
    public let filename: String
    public let kind: SpectroscopyKind
    public let experiment: String
    public let experimentIdentity: String
    public let modifiedTime: Date
    public let savedTime: Date?
    public let position: (x: Double, y: Double)?
    public let xLabel: String
    public let yLabel: String
    public let colorIndex: Int
    public let curve: SpectroscopyCurve

    public init(
        id: UUID = UUID(),
        path: URL,
        filename: String,
        kind: SpectroscopyKind,
        experiment: String,
        experimentIdentity: String? = nil,
        modifiedTime: Date,
        savedTime: Date?,
        position: (x: Double, y: Double)?,
        xLabel: String,
        yLabel: String,
        colorIndex: Int,
        curve: SpectroscopyCurve
    ) {
        self.id = id
        self.path = path
        self.filename = filename
        self.kind = kind
        self.experiment = experiment
        self.experimentIdentity = SpectroscopyExperimentIdentity.make(
            experiment: experimentIdentity ?? experiment,
            fallbackKind: kind
        )
        self.modifiedTime = modifiedTime
        self.savedTime = savedTime
        self.position = position
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.colorIndex = colorIndex
        self.curve = curve
    }

    private init(
        id: UUID,
        path: URL,
        filename: String,
        kind: SpectroscopyKind,
        experiment: String,
        precomputedExperimentIdentity: String,
        modifiedTime: Date,
        savedTime: Date?,
        position: (x: Double, y: Double)?,
        xLabel: String,
        yLabel: String,
        colorIndex: Int,
        curve: SpectroscopyCurve
    ) {
        self.id = id
        self.path = path
        self.filename = filename
        self.kind = kind
        self.experiment = experiment
        self.experimentIdentity = precomputedExperimentIdentity
        self.modifiedTime = modifiedTime
        self.savedTime = savedTime
        self.position = position
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.colorIndex = colorIndex
        self.curve = curve
    }

    package func withCurve(_ curve: SpectroscopyCurve) -> SpectroscopyFile {
        SpectroscopyFile(
            id: id,
            path: path,
            filename: filename,
            kind: kind,
            experiment: experiment,
            precomputedExperimentIdentity: experimentIdentity,
            modifiedTime: modifiedTime,
            savedTime: savedTime,
            position: position,
            xLabel: xLabel,
            yLabel: yLabel,
            colorIndex: colorIndex,
            curve: curve
        )
    }

    public static func == (lhs: SpectroscopyFile, rhs: SpectroscopyFile) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public struct SpectroscopyGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let sxmID: SXMMetadata.ID
    public let sxmFilename: String
    public let kind: SpectroscopyKind
    public let experiment: String
    public let experimentIdentity: String
    public let columnSchema: SpectroscopyColumnSchema
    public let xLabel: String
    public let yLabel: String
    public let spectra: [SpectroscopyFile]
    public let renderID: String

    private let spectrumIDSet: Set<SpectroscopyFile.ID>
    private let availableColumnList: [String]
    private let columnIndexByExactName: [String: Int]
    private let uniqueColumnIndexByNormalizedName: [String: Int]

    public init?(sxm: SXMMetadata, key: SpectroscopyGroupKey, spectra: [SpectroscopyFile]) {
        guard !spectra.isEmpty,
              spectra.allSatisfy({
                  $0.kind == key.kind
                      && $0.experimentIdentity == key.experimentIdentity
                      && $0.curve.columnSchema == key.columnSchema
              }) else {
            return nil
        }
        let ordered = spectra.sorted { lhs, rhs in
            lhs.filename.localizedStandardCompare(rhs.filename) == .orderedAscending
        }
        let stableID = "\(sxm.id.uuidString)-\(key.fingerprint)"
        let columns = ordered[0].curve.columns
        var exactMap: [String: Int] = Dictionary(minimumCapacity: columns.count)
        for (index, name) in columns.enumerated() where exactMap[name] == nil {
            exactMap[name] = index
        }
        var normalizedCounts: [String: Int] = Dictionary(
            minimumCapacity: key.columnSchema.normalizedColumns.count
        )
        var normalizedFirstIndex: [String: Int] = Dictionary(
            minimumCapacity: key.columnSchema.normalizedColumns.count
        )
        for (index, normalized) in key.columnSchema.normalizedColumns.enumerated() {
            normalizedCounts[normalized, default: 0] += 1
            if normalizedFirstIndex[normalized] == nil {
                normalizedFirstIndex[normalized] = index
            }
        }
        var uniqueNormMap: [String: Int] = Dictionary(minimumCapacity: normalizedCounts.count)
        for (normalized, count) in normalizedCounts where count == 1 {
            if let index = normalizedFirstIndex[normalized], columns.indices.contains(index) {
                uniqueNormMap[normalized] = index
            }
        }

        self.id = stableID
        self.sxmID = sxm.id
        self.sxmFilename = sxm.filename
        self.kind = key.kind
        self.experiment = ordered[0].experiment
        self.experimentIdentity = key.experimentIdentity
        self.columnSchema = key.columnSchema
        self.xLabel = ordered.first?.xLabel ?? "X"
        self.yLabel = ordered.first?.yLabel ?? "Y"
        self.spectra = ordered
        self.renderID = "\(stableID)-\(ordered.map { $0.id.uuidString }.joined(separator: ","))"
        self.spectrumIDSet = Set(ordered.map(\.id))
        self.availableColumnList = columns
        self.columnIndexByExactName = exactMap
        self.uniqueColumnIndexByNormalizedName = uniqueNormMap
    }

    private init(
        id: String,
        sxmID: SXMMetadata.ID,
        sxmFilename: String,
        kind: SpectroscopyKind,
        experiment: String,
        experimentIdentity: String,
        columnSchema: SpectroscopyColumnSchema,
        xLabel: String,
        yLabel: String,
        spectra: [SpectroscopyFile],
        renderID: String,
        spectrumIDSet: Set<SpectroscopyFile.ID>,
        availableColumnList: [String],
        columnIndexByExactName: [String: Int],
        uniqueColumnIndexByNormalizedName: [String: Int]
    ) {
        self.id = id
        self.sxmID = sxmID
        self.sxmFilename = sxmFilename
        self.kind = kind
        self.experiment = experiment
        self.experimentIdentity = experimentIdentity
        self.columnSchema = columnSchema
        self.xLabel = xLabel
        self.yLabel = yLabel
        self.spectra = spectra
        self.renderID = renderID
        self.spectrumIDSet = spectrumIDSet
        self.availableColumnList = availableColumnList
        self.columnIndexByExactName = columnIndexByExactName
        self.uniqueColumnIndexByNormalizedName = uniqueColumnIndexByNormalizedName
    }

    /// Fast substitution helper used when hydrating loaded curves into an existing group
    /// without re-sorting, re-fingerprinting, or constructing a proxy SXM.
    package func replacingSpectraPreservingOrder(
        _ updatedSpectra: [SpectroscopyFile]
    ) -> SpectroscopyGroup {
        guard updatedSpectra.count == spectra.count else { return self }
        for (existing, replacement) in zip(spectra, updatedSpectra) {
            guard existing.id == replacement.id,
                  replacement.kind == kind,
                  replacement.experimentIdentity == experimentIdentity,
                  replacement.curve.columnSchema == columnSchema else {
                return self
            }
        }
        return SpectroscopyGroup(
            id: id,
            sxmID: sxmID,
            sxmFilename: sxmFilename,
            kind: kind,
            experiment: experiment,
            experimentIdentity: experimentIdentity,
            columnSchema: columnSchema,
            xLabel: xLabel,
            yLabel: yLabel,
            spectra: updatedSpectra,
            renderID: renderID,
            spectrumIDSet: spectrumIDSet,
            availableColumnList: availableColumnList,
            columnIndexByExactName: columnIndexByExactName,
            uniqueColumnIndexByNormalizedName: uniqueColumnIndexByNormalizedName
        )
    }

    public static func compatibleGroups(
        sxm: SXMMetadata,
        spectra: [SpectroscopyFile]
    ) -> [SpectroscopyGroup] {
        let buckets = Dictionary(grouping: spectra) { spectrum in
            SpectroscopyGroupKey(
                kind: spectrum.kind,
                experiment: spectrum.experimentIdentity,
                columnSchema: spectrum.curve.columnSchema
            )
        }
        return buckets.compactMap { key, spectra in
            SpectroscopyGroup(sxm: sxm, key: key, spectra: spectra)
        }
        .sorted(by: groupOrderedBefore)
    }

    public var title: String {
        experiment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "\(kind.label) spectroscopy"
            : experiment
    }

    public var curveCountText: String {
        "\(spectra.count) line\(spectra.count == 1 ? "" : "s")"
    }

    public var availableColumns: [String] {
        availableColumnList
    }

    public func canonicalColumn(matching column: String) -> String? {
        if let exactIndex = columnIndexByExactName[column] {
            return availableColumnList[exactIndex]
        }
        let normalizedColumn = SpectroscopyColumnSchema.normalize(column)
        guard let index = uniqueColumnIndexByNormalizedName[normalizedColumn] else {
            return nil
        }
        return availableColumnList[index]
    }

    public func points(
        for spectrum: SpectroscopyFile,
        xColumn: String,
        yColumn: String
    ) -> [(x: Double, y: Double)]? {
        guard let indices = resolvedColumnIndices(
            for: spectrum,
            xColumn: xColumn,
            yColumn: yColumn
        ) else {
            return nil
        }
        return spectrum.curve.points(
            xColumnIndex: indices.xIndex,
            yColumnIndex: indices.yIndex
        )
    }

    /// Returns the stored column arrays without rebuilding a point array.
    /// Plot redraws use this to avoid allocating and copying every sample on
    /// each layout pass.
    public func columnSeries(
        for spectrum: SpectroscopyFile,
        xColumn: String,
        yColumn: String
    ) -> (x: [Double], y: [Double])? {
        guard let indices = resolvedColumnIndices(
            for: spectrum,
            xColumn: xColumn,
            yColumn: yColumn
        ),
        spectrum.curve.columns.indices.contains(indices.xIndex),
        spectrum.curve.columns.indices.contains(indices.yIndex),
        let xValues = spectrum.curve.valuesByColumn[spectrum.curve.columns[indices.xIndex]],
        let yValues = spectrum.curve.valuesByColumn[spectrum.curve.columns[indices.yIndex]] else {
            return nil
        }
        return (xValues, yValues)
    }

    package func resolvedColumnIndices(
        xColumn: String,
        yColumn: String
    ) -> (xIndex: Int, yIndex: Int)? {
        guard let xIndex = columnIndex(matching: xColumn),
              let yIndex = columnIndex(matching: yColumn) else {
            return nil
        }
        return (xIndex, yIndex)
    }

    package func columnSeries(
        for spectrum: SpectroscopyFile,
        xIndex: Int,
        yIndex: Int
    ) -> (x: [Double], y: [Double])? {
        guard spectrumIDSet.contains(spectrum.id),
              spectrum.kind == kind,
              spectrum.curve.columnSchema == columnSchema,
              spectrum.curve.columns.indices.contains(xIndex),
              spectrum.curve.columns.indices.contains(yIndex),
              let xValues = spectrum.curve.valuesByColumn[spectrum.curve.columns[xIndex]],
              let yValues = spectrum.curve.valuesByColumn[spectrum.curve.columns[yIndex]] else {
            return nil
        }
        return (xValues, yValues)
    }

    private func columnIndex(matching column: String) -> Int? {
        if let exactIndex = columnIndexByExactName[column] {
            return exactIndex
        }
        let normalizedColumn = SpectroscopyColumnSchema.normalize(column)
        return uniqueColumnIndexByNormalizedName[normalizedColumn]
    }

    private func resolvedColumnIndices(
        for spectrum: SpectroscopyFile,
        xColumn: String,
        yColumn: String
    ) -> (xIndex: Int, yIndex: Int)? {
        guard spectrumIDSet.contains(spectrum.id),
              spectrum.kind == kind,
              spectrum.curve.columnSchema == columnSchema else {
            return nil
        }
        return resolvedColumnIndices(xColumn: xColumn, yColumn: yColumn)
    }

    public static func == (lhs: SpectroscopyGroup, rhs: SpectroscopyGroup) -> Bool {
        lhs.renderID == rhs.renderID
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(renderID)
    }
}

private func groupOrderedBefore(
    _ lhs: SpectroscopyGroup,
    _ rhs: SpectroscopyGroup
) -> Bool {
    let lhsRank = spectroscopyKindRank(lhs.kind)
    let rhsRank = spectroscopyKindRank(rhs.kind)
    if lhsRank != rhsRank {
        return lhsRank < rhsRank
    }
    if lhs.experimentIdentity != rhs.experimentIdentity {
        return lhs.experimentIdentity < rhs.experimentIdentity
    }
    if lhs.columnSchema.normalizedColumns != rhs.columnSchema.normalizedColumns {
        return lhs.columnSchema.normalizedColumns.lexicographicallyPrecedes(
            rhs.columnSchema.normalizedColumns
        )
    }
    return lhs.id < rhs.id
}

private func spectroscopyKindRank(_ kind: SpectroscopyKind) -> Int {
    switch kind {
    case .z: 0
    case .bias: 1
    case .other: 2
    }
}

private func deterministicFingerprint(_ components: [String]) -> String {
    let identity = components
        .map { "\($0.utf8.count):\($0)" }
        .joined(separator: "|")
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in identity.utf8 {
        hash ^= UInt64(byte)
        hash &*= 1_099_511_628_211
    }
    return String(format: "%016llx", hash)
}
