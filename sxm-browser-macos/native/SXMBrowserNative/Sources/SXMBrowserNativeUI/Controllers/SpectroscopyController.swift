import CoreGraphics
import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore

public struct SpectroscopyAssociationResult: Sendable {
    public let groupsByFileID: [SXMMetadata.ID: [SpectroscopyGroup]]
    public let parentIDBySpectrumID: [SpectroscopyFile.ID: SXMMetadata.ID]
    public let unassociatedSpectrumIDs: Set<SpectroscopyFile.ID>
    public let spectraByFileID: [SXMMetadata.ID: [SpectroscopyFile]]
    public let associatedDATFilenamesByFileID: [SXMBrowserCore.SXMMetadata.ID: [String]]

    public init(
        groupsByFileID: [SXMMetadata.ID: [SpectroscopyGroup]],
        parentIDBySpectrumID: [SpectroscopyFile.ID: SXMMetadata.ID],
        unassociatedSpectrumIDs: Set<SpectroscopyFile.ID>,
        spectraByFileID: [SXMMetadata.ID: [SpectroscopyFile]],
        associatedDATFilenamesByFileID: [SXMBrowserCore.SXMMetadata.ID: [String]]
    ) {
        self.groupsByFileID = groupsByFileID
        self.parentIDBySpectrumID = parentIDBySpectrumID
        self.unassociatedSpectrumIDs = unassociatedSpectrumIDs
        self.spectraByFileID = spectraByFileID
        self.associatedDATFilenamesByFileID = associatedDATFilenamesByFileID
    }
}

@Observable
@MainActor
public final class SpectroscopyController {
    private struct BasenamePrefixMatcher: Sendable {
        private let sxmByLowerBase: [Substring: (file: SXMMetadata, rawCount: Int)]
        private let descendingLengths: [Int]
        private let validFirstCharacters: Set<Character>
        private let matchesEmptyBasename: Bool

        init(sxmFiles: [SXMMetadata]) {
            var map: [Substring: (file: SXMMetadata, rawCount: Int)] = Dictionary(
                minimumCapacity: sxmFiles.count
            )
            var lengths: Set<Int> = []
            var firstChars: Set<Character> = []
            var hasEmpty = false

            for file in sxmFiles {
                let rawBase = file.path.deletingPathExtension().lastPathComponent
                let lowerBase = rawBase.lowercased()
                let key = lowerBase[...]
                let rawCount = rawBase.count
                if let existing = map[key] {
                    if rawCount > existing.rawCount {
                        map[key] = (file, rawCount)
                    }
                } else {
                    map[key] = (file, rawCount)
                    lengths.insert(lowerBase.count)
                    if let first = lowerBase.first {
                        firstChars.insert(first)
                    } else {
                        hasEmpty = true
                    }
                }
            }

            self.sxmByLowerBase = map
            self.descendingLengths = lengths.sorted(by: >)
            self.validFirstCharacters = firstChars
            self.matchesEmptyBasename = hasEmpty
        }

        func match(spectrumBasenameLowercased spectrumBase: String) -> SXMMetadata? {
            if !matchesEmptyBasename {
                guard let first = spectrumBase.first,
                      validFirstCharacters.contains(first) else {
                    return nil
                }
            }
            let spectrumCount = spectrumBase.count
            for length in descendingLengths where length <= spectrumCount {
                if let match = sxmByLowerBase[spectrumBase.prefix(length)] {
                    return match.file
                }
            }
            return nil
        }
    }

    public var spectrumGroupsByFileID: [SXMMetadata.ID: [SpectroscopyGroup]] = [:]
    public var spectrumParentIDBySpectrumID: [SpectroscopyFile.ID: SXMMetadata.ID] = [:]
    public private(set) var spectraByFileID: [SXMMetadata.ID: [SpectroscopyFile]] = [:]
    public private(set) var associatedDATFilenamesByFileID: [SXMBrowserCore.SXMMetadata.ID: [String]] = [:]
    public var hiddenSpectrumIDs: Set<SpectroscopyFile.ID> = [] {
        didSet {
            presentationRevision &+= 1
        }
    }
    public var sidebarSelectedSpectrumIDs: Set<SpectroscopyFile.ID> = []
    public var unassociatedSpectrumIDs: Set<SpectroscopyFile.ID> = []
    public var showsGridSpectroscopyCards: Bool = BrowserDefaults.loadBool(
        BrowserDefaults.showsGridSpectroscopyCards,
        fallback: true
    ) {
        didSet {
            UserDefaults.standard.set(
                showsGridSpectroscopyCards,
                forKey: BrowserDefaults.showsGridSpectroscopyCards
            )
        }
    }
    public var singleSpectroscopyState = SingleSpectroscopyState(
        isExpanded: BrowserDefaults.loadBool(
            BrowserDefaults.singleSpectroscopyDrawerExpanded,
            fallback: true
        ),
        height: Double(
            BrowserDefaults.loadCGFloat(
                BrowserDefaults.singleSpectroscopyDrawerHeight,
                fallback: CGFloat(SingleSpectroscopyState.defaultHeight),
                range: CGFloat(
                    SingleSpectroscopyState.heightRange.lowerBound
                )...CGFloat(
                    SingleSpectroscopyState.heightRange.upperBound
                )
            )
        )
    )
    public var spectrumAxisState = SpectroscopyAxisState()
    public var spectrumAxisRestoreIssues: [SpectrumAxisPreferenceRestoreIssue] = []

    public internal(set) var associationRevision: UInt64 = 0
    public internal(set) var presentationRevision: UInt64 = 0

    @ObservationIgnored internal var manualAssociationProjection: ManualSpectrumAssociationProjection?
    @ObservationIgnored internal var spectrumDragPayloads: [String: [SpectroscopyFile.ID]] = [:]

    public init() {}

    public var presentedSpectrumAxisRestoreIssues: [SpectrumAxisPreferenceRestoreIssue] {
        spectrumAxisRestoreIssues.filter { issue in
            switch issue.reason {
            case .experimentUnavailable,
                 .ambiguousExperiment,
                 .incompatibleSchema,
                 .missingColumn,
                 .ambiguousColumn:
                true
            case .missingSXMPath, .groupUnavailable:
                false
            }
        }
    }

    public func visibleUnassociatedSpectra(
        in spectra: [SpectroscopyFile],
        search queryText: String
    ) -> [SpectroscopyFile] {
        let query = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        return spectra
            .filter { unassociatedSpectrumIDs.contains($0.id) }
            .filter {
                query.isEmpty
                    || $0.filename.localizedCaseInsensitiveContains(query)
            }
            .sorted {
                $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
            }
    }

    public func spectrumGroups(for file: SXMMetadata) -> [SpectroscopyGroup] {
        spectrumGroupsByFileID[file.id] ?? []
    }

    public func presentedSpectrumGroups(
        for file: SXMMetadata
    ) -> [PresentedSpectroscopyGroup] {
        SpectroscopyPresentationProjection(
            groups: spectrumGroups(for: file),
            hiddenSpectrumIDs: hiddenSpectrumIDs
        ).groups
    }

    public func spectrumXAxis(for group: SpectroscopyGroup) -> String {
        spectrumAxisState.selection(forGroupID: group.id)?.xColumn
            ?? group.canonicalColumn(matching: group.xLabel)
            ?? group.availableColumns.first
            ?? ""
    }

    public func spectrumYAxis(for group: SpectroscopyGroup) -> String {
        spectrumAxisState.selection(forGroupID: group.id)?.yColumn
            ?? group.canonicalColumn(matching: group.yLabel)
            ?? group.availableColumns.dropFirst().first
            ?? group.availableColumns.first
            ?? ""
    }

    public func spectra(for file: SXMMetadata) -> [SpectroscopyFile] {
        spectraByFileID[file.id] ?? []
    }

    public func associatedDATFilenames(for file: SXMMetadata) -> [String] {
        associatedDATFilenamesByFileID[file.id] ?? []
    }

    public func spectra(
        for file: SXMMetadata,
        in spectra: [SpectroscopyFile]
    ) -> [SpectroscopyFile] {
        if !spectraByFileID.isEmpty || spectrumParentIDBySpectrumID.isEmpty {
            return spectraByFileID[file.id] ?? []
        }
        return spectra
            .filter { spectrumParentIDBySpectrumID[$0.id] == file.id }
            .sorted {
                $0.filename.localizedStandardCompare($1.filename) == .orderedAscending
            }
    }

    public func spectraForMarkers(
        on file: SXMMetadata,
        in spectra: [SpectroscopyFile]
    ) -> [SpectroscopyFile] {
        self.spectra(for: file, in: spectra).filter(isSpectrumVisible)
    }

    public func isSpectrumVisible(_ spectrum: SpectroscopyFile) -> Bool {
        !hiddenSpectrumIDs.contains(spectrum.id)
    }

    public func dragToken(for spectrum: SpectroscopyFile) -> String {
        if !sidebarSelectedSpectrumIDs.contains(spectrum.id) {
            sidebarSelectedSpectrumIDs = [spectrum.id]
        }
        let ids = Array(sidebarSelectedSpectrumIDs)
        let token = UUID().uuidString
        spectrumDragPayloads[token] = ids
        return token
    }

    public func normalizedMarkerPosition(
        for spectrum: SpectroscopyFile,
        on file: SXMMetadata
    ) -> CGPoint? {
        guard let position = spectrum.position,
              let transform = scanCoordinateTransform(for: file),
              let physical = PhysicalScanCoordinate(x: position.x, y: position.y),
              let normalized = transform.normalizedCoordinate(for: physical) else {
            return nil
        }
        return CGPoint(x: normalized.u, y: normalized.v)
    }

    public func scanCoordinateTransform(for file: SXMMetadata) -> ScanCoordinateTransform? {
        guard let range = file.scanRange,
              let offset = file.scanOffset else {
            return nil
        }
        return ScanCoordinateTransform(
            rangeX: range.x,
            rangeY: range.y,
            offsetX: offset.x,
            offsetY: offset.y,
            angleDegrees: file.scanAngle ?? 0,
            scanDirection: file.scanDir
        )
    }

    public func applyAssociations(_ result: SpectroscopyAssociationResult) {
        spectrumParentIDBySpectrumID = result.parentIDBySpectrumID
        spectrumGroupsByFileID = result.groupsByFileID
        unassociatedSpectrumIDs = result.unassociatedSpectrumIDs
        spectraByFileID = result.spectraByFileID
        associatedDATFilenamesByFileID = result.associatedDATFilenamesByFileID
        bumpAssociationRevision()
    }

    /// Computes spectrum-to-SXM associations and compatible groups off the MainActor.
    public nonisolated static func computeAssociations(
        spectra: [SpectroscopyFile],
        sxmFiles: [SXMMetadata],
        manualAssociationProjection: ManualSpectrumAssociationProjection? = nil,
        priority: TaskPriority? = .userInitiated
    ) async throws -> SpectroscopyAssociationResult {
        try await runDetachedCancellable(priority: priority) {
            try computeAssociations(
                spectra: spectra,
                sxmFiles: sxmFiles,
                manualAssociationProjection: manualAssociationProjection,
                checkCancellation: true
            )
        }
    }

    /// Synchronous pure association computation suitable for both direct MainActor
    /// callers and `runDetachedCancellable` worker closures.
    public nonisolated static func computeAssociations(
        spectra: [SpectroscopyFile],
        sxmFiles: [SXMMetadata],
        manualAssociationProjection: ManualSpectrumAssociationProjection? = nil,
        checkCancellation: Bool = true
    ) throws -> SpectroscopyAssociationResult {
        if checkCancellation { try Task.checkCancellation() }
        guard !sxmFiles.isEmpty else {
            return SpectroscopyAssociationResult(
                groupsByFileID: [:],
                parentIDBySpectrumID: [:],
                unassociatedSpectrumIDs: Set(spectra.map(\.id)),
                spectraByFileID: [:],
                associatedDATFilenamesByFileID: [:]
            )
        }

        var sxmByID: [SXMMetadata.ID: SXMMetadata] = Dictionary(
            minimumCapacity: sxmFiles.count
        )
        for file in sxmFiles where sxmByID[file.id] == nil {
            sxmByID[file.id] = file
        }

        let sxmByTime = sxmFiles.sorted { lhs, rhs in
            if lhs.modifiedTime == rhs.modifiedTime {
                return lhs.filename.localizedStandardCompare(rhs.filename)
                    == .orderedAscending
            }
            return lhs.modifiedTime < rhs.modifiedTime
        }
        if checkCancellation { try Task.checkCancellation() }

        let prefixMatcher = BasenamePrefixMatcher(sxmFiles: sxmFiles)
        let sortedSpectra = spectra.sorted { lhs, rhs in
            lhs.filename.localizedStandardCompare(rhs.filename)
                == .orderedAscending
        }
        if checkCancellation { try Task.checkCancellation() }

        var buckets: [SXMMetadata.ID: [SpectroscopyFile]] = [:]
        var datFilenamesByFileID: [SXMMetadata.ID: [String]] = [:]
        var parents: [SpectroscopyFile.ID: SXMMetadata.ID] = Dictionary(
            minimumCapacity: sortedSpectra.count
        )
        var unassociated: Set<SpectroscopyFile.ID> = []

        for (index, spectrum) in sortedSpectra.enumerated() {
            if checkCancellation && (index & 0xff) == 0 {
                try Task.checkCancellation()
            }
            let resolution = manualAssociationProjection?
                .resolution(forDATID: spectrum.id)
                ?? .automaticAllowed
            let parent: SXMMetadata?
            switch resolution {
            case .automaticAllowed:
                let spectrumBase = spectrum.path
                    .deletingPathExtension()
                    .lastPathComponent
                    .lowercased()
                parent = prefixMatcher.match(
                    spectrumBasenameLowercased: spectrumBase
                ) ?? automaticParentByTime(
                    for: spectrum.modifiedTime,
                    in: sxmByTime
                )
            case .manual(let sxmID):
                parent = sxmByID[sxmID]
            case .missingManualTarget:
                parent = nil
            }
            guard let parent else {
                unassociated.insert(spectrum.id)
                continue
            }
            parents[spectrum.id] = parent.id
            buckets[parent.id, default: []].append(spectrum)
            datFilenamesByFileID[parent.id, default: []].append(spectrum.filename)
        }

        var groupsByFileID: [SXMMetadata.ID: [SpectroscopyGroup]] = Dictionary(
            minimumCapacity: buckets.count
        )
        for (index, file) in sxmFiles.enumerated() {
            if checkCancellation && (index & 0xff) == 0 {
                try Task.checkCancellation()
            }
            guard let fileSpectra = buckets[file.id] else { continue }
            groupsByFileID[file.id] = SpectroscopyGroup.compatibleGroups(
                sxm: file,
                spectra: fileSpectra
            )
        }

        return SpectroscopyAssociationResult(
            groupsByFileID: groupsByFileID,
            parentIDBySpectrumID: parents,
            unassociatedSpectrumIDs: unassociated,
            spectraByFileID: buckets,
            associatedDATFilenamesByFileID: datFilenamesByFileID
        )
    }

    /// Binary-searches `sxmByTime` (sorted ascending by `modifiedTime`) for the
    /// latest scan at or before `modifiedTime`, falling back to the earliest scan
    /// when every scan is newer than `modifiedTime`.
    internal nonisolated static func automaticParentByTime(
        for modifiedTime: Date,
        in sxmByTime: [SXMMetadata]
    ) -> SXMMetadata? {
        guard !sxmByTime.isEmpty else { return nil }
        var low = 0
        var high = sxmByTime.count
        while low < high {
            let mid = low + (high - low) / 2
            if sxmByTime[mid].modifiedTime <= modifiedTime {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low > 0 ? sxmByTime[low - 1] : sxmByTime[0]
    }

    public func resetForNewFolder() {
        spectrumGroupsByFileID.removeAll()
        spectrumParentIDBySpectrumID.removeAll()
        spectraByFileID.removeAll()
        associatedDATFilenamesByFileID.removeAll()
        hiddenSpectrumIDs.removeAll()
        sidebarSelectedSpectrumIDs.removeAll()
        unassociatedSpectrumIDs.removeAll()
        manualAssociationProjection = nil
        spectrumDragPayloads.removeAll()
        spectrumAxisState.clear()
        spectrumAxisRestoreIssues.removeAll()
        associationRevision &+= 1
        presentationRevision &+= 1
    }

    internal func bumpAssociationRevision() {
        associationRevision &+= 1
        presentationRevision &+= 1
    }
}
