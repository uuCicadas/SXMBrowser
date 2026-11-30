import AppKit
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
    public static let maxDragPayloads = 16

    internal struct ResolvedPlotContext {
        let group: SpectroscopyGroup
        let visibleSpectra: [SpectroscopyFile]
        let xColumn: String
        let yColumn: String
        let curveErrors: [SpectroscopyFile.ID: String]
        let loadTaskID: String?
        let errorMessages: [String]
    }

    private struct VisibleDisplayItemsCache {
        let visibleFilesVersion: UInt64
        let showsCards: Bool
        let presentationRevision: UInt64?
        let items: [GridDisplayItem]
    }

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

    public var spectrumGroupsByFileID: [SXMMetadata.ID: [SpectroscopyGroup]] = [:] {
        didSet {
            presentationRevision &+= 1
        }
    }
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
            onMenuStateInvalidated?()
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
    @ObservationIgnored private var spectrumDragOrder: [String] = []
    @ObservationIgnored private var cachedVisibleDisplayItems: VisibleDisplayItemsCache?

    @ObservationIgnored internal weak var dataset: DatasetSessionController?
    @ObservationIgnored internal weak var selection: SelectionController?
    @ObservationIgnored internal weak var curvePipeline: SpectroscopyCurvePipeline?
    @ObservationIgnored internal var onMenuStateInvalidated: (() -> Void)?

    public init() {}

    // MARK: - Queries & Projections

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

    public func visibleDisplayItems(
        for visibleFiles: [SXMMetadata],
        version: UInt64
    ) -> [GridDisplayItem] {
        let showsCards = showsGridSpectroscopyCards
        let currentPresentationRevision: UInt64? = showsCards ? presentationRevision : nil

        if let cached = cachedVisibleDisplayItems,
           cached.visibleFilesVersion == version,
           cached.showsCards == showsCards,
           cached.presentationRevision == currentPresentationRevision {
            return cached.items
        }

        let items: [GridDisplayItem] = visibleFiles.flatMap { file -> [GridDisplayItem] in
            var row: [GridDisplayItem] = [.sxm(file)]
            if showsCards {
                row.append(
                    contentsOf: presentedSpectrumGroups(for: file)
                        .filter(\.shouldShowGridCard)
                        .map(GridDisplayItem.spectroscopy)
                )
            }
            return row
        }
        cachedVisibleDisplayItems = VisibleDisplayItemsCache(
            visibleFilesVersion: version,
            showsCards: showsCards,
            presentationRevision: currentPresentationRevision,
            items: items
        )
        return items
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
        if !spectraByFileID.isEmpty || spectrumParentIDBySpectrumID.isEmpty {
            return spectraByFileID[file.id] ?? []
        }
        guard let dataset else { return [] }
        return spectra(for: file, in: dataset.spectra)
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

    public func spectraForMarkers(on file: SXMMetadata) -> [SpectroscopyFile] {
        SpectroscopyPresentationProjection(
            groups: spectrumGroups(for: file),
            hiddenSpectrumIDs: hiddenSpectrumIDs
        ).markerSpectra
    }

    public func spectraForMarkers(
        on file: SXMMetadata,
        in spectra: [SpectroscopyFile]
    ) -> [SpectroscopyFile] {
        let grouped = spectraForMarkers(on: file)
        if !grouped.isEmpty || !spectrumGroups(for: file).isEmpty {
            return grouped
        }
        return self.spectra(for: file, in: spectra).filter(isSpectrumVisible)
    }

    public func isSpectrumVisible(_ spectrum: SpectroscopyFile) -> Bool {
        !hiddenSpectrumIDs.contains(spectrum.id)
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

    // MARK: - Curve Hydration & Drawer State

    public func toggleGridSpectroscopyCards() {
        setGridSpectroscopyCardsVisible(!showsGridSpectroscopyCards)
    }

    public func setGridSpectroscopyCardsVisible(_ value: Bool) {
        guard showsGridSpectroscopyCards != value else { return }
        showsGridSpectroscopyCards = value
        dataset?.status = showsGridSpectroscopyCards
            ? "Spectrum cards visible in Grid."
            : "Spectrum cards hidden in Grid."
    }

    public func setSingleSpectroscopyDrawerExpanded(_ value: Bool) {
        singleSpectroscopyState.setExpanded(value)
        UserDefaults.standard.set(
            singleSpectroscopyState.isExpanded,
            forKey: BrowserDefaults.singleSpectroscopyDrawerExpanded
        )
    }

    public func setSingleSpectroscopyDrawerHeight(_ value: CGFloat) {
        singleSpectroscopyState.setHeight(Double(value))
        UserDefaults.standard.set(
            singleSpectroscopyState.height,
            forKey: BrowserDefaults.singleSpectroscopyDrawerHeight
        )
    }

    public func activateSingleSpectroscopyGroup(_ id: String?) {
        singleSpectroscopyState.activateGroup(id)
        reconcileSingleSpectroscopyState()
    }

    public func focusSingleSpectrum(_ spectrum: SpectroscopyFile) {
        guard let parentID = spectrumParentIDBySpectrumID[spectrum.id],
              let parent = selection?.file(for: parentID) else {
            return
        }
        if selection?.selectedID != parentID {
            selection?.select(parent, trigger: .programmatic)
        }
        guard selection?.selectedID == parentID else {
            reconcileSingleSpectroscopyState()
            return
        }

        let groups = presentedSpectrumGroups(for: parent)
        guard let plan = SpectrumFocusPlan.resolve(
            spectrumID: spectrum.id,
            groups: groups
        ) else {
            reconcileSingleSpectroscopyState()
            return
        }
        singleSpectroscopyState.activateGroup(plan.groupID)
        singleSpectroscopyState.focusSpectrum(plan.spectrumID)
        singleSpectroscopyState.reconcile(with: groups)
    }

    public func ensureCurvesLoaded(for group: SpectroscopyGroup) async {
        guard let curvePipeline else { return }
        let visibleSpectra = group.spectra.filter { isSpectrumVisible($0) }
        let targets = visibleSpectra.isEmpty ? group.spectra : visibleSpectra
        await curvePipeline.loadCurves(for: targets)
    }

    public func resolvedSpectroscopyGroup(
        _ group: SpectroscopyGroup
    ) -> SpectroscopyGroup {
        curvePipeline?.resolveGroup(group) ?? group
    }

    internal func resolvedPlotContext(
        for presentation: PresentedSpectroscopyGroup
    ) -> ResolvedPlotContext {
        let resolvedGroup: SpectroscopyGroup
        let visibleSpectra: [SpectroscopyFile]
        let curveErrors: [SpectroscopyFile.ID: String]
        let scopedToken: UInt64

        if let curvePipeline {
            let plotState = curvePipeline.resolvedPlotState(
                for: presentation.group,
                visibleSpectra: presentation.visibleSpectra
            )
            resolvedGroup = plotState.resolvedGroup
            visibleSpectra = plotState.visibleSpectra
            curveErrors = plotState.curveErrors
            scopedToken = plotState.scopedInvalidationToken
        } else {
            resolvedGroup = presentation.group
            visibleSpectra = resolvedVisibleSpectra(
                in: resolvedGroup,
                presentation: presentation
            )
            curveErrors = [:]
            scopedToken = 0
        }

        let needsCurveLoad = visibleSpectra.contains {
            !$0.curve.isDataLoaded && curveErrors[$0.id] == nil
        }
        let loadTaskID: String? = needsCurveLoad
            ? "\(presentation.renderID)|\(scopedToken)"
            : nil
        let errorMessages = visibleSpectra.compactMap { spectrum -> String? in
            guard !spectrum.curve.isDataLoaded else { return nil }
            return curveErrors[spectrum.id]
        }
        return ResolvedPlotContext(
            group: resolvedGroup,
            visibleSpectra: visibleSpectra,
            xColumn: spectrumXAxis(for: resolvedGroup),
            yColumn: spectrumYAxis(for: resolvedGroup),
            curveErrors: curveErrors,
            loadTaskID: loadTaskID,
            errorMessages: errorMessages
        )
    }

    internal func resolvedVisibleSpectra(
        in resolvedGroup: SpectroscopyGroup,
        presentation: PresentedSpectroscopyGroup
    ) -> [SpectroscopyFile] {
        let visibleIDs = Set(presentation.visibleSpectra.map(\.id))
        return resolvedGroup.spectra.filter { visibleIDs.contains($0.id) }
    }

    internal func curveErrorMessage(for spectrum: SpectroscopyFile) -> String? {
        guard !spectrum.curve.isDataLoaded else { return nil }
        return curvePipeline?.errorMessage(for: spectrum)
    }

    internal func curveErrorMessages(
        for spectra: [SpectroscopyFile]
    ) -> [SpectroscopyFile.ID: String] {
        guard let curvePipeline else { return [:] }
        var errors: [SpectroscopyFile.ID: String] = [:]
        for spectrum in spectra where !spectrum.curve.isDataLoaded {
            if let message = curvePipeline.errorMessage(for: spectrum) {
                errors[spectrum.id] = message
            }
        }
        return errors
    }

    // MARK: - Axis Preferences, Visibility & Row Selection

    public func setSpectrumXAxis(_ column: String, for group: SpectroscopyGroup) {
        setSpectrumAxis(.x, to: column, for: group)
    }

    public func setSpectrumYAxis(_ column: String, for group: SpectroscopyGroup) {
        setSpectrumAxis(.y, to: column, for: group)
    }

    internal func setSpectrumAxis(
        _ axis: SpectrumAxis,
        to column: String,
        for group: SpectroscopyGroup
    ) {
        guard let dataset else { return }
        guard let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Axis preferences unavailable",
                message: DatasetSessionController.metadataUnavailableForSpectrumAxesMessage,
                severity: .warning
            )
            return
        }
        guard !dataset.isLoading else {
            dataset.reportValidationRejection(
                title: "Folder scan in progress",
                message: "Wait for the folder scan to finish.",
                severity: .warning
            )
            return
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }
        guard let currentGroup = spectrumGroupsByFileID.values
            .flatMap({ $0 })
            .first(where: { $0.id == group.id }) else {
            dataset.reportValidationRejection(
                title: "Spectroscopy group unavailable",
                message: "The spectroscopy group is no longer available.",
                severity: .warning
            )
            return
        }

        let currentSelection = AxisSelection(
            xColumn: spectrumXAxis(for: currentGroup),
            yColumn: spectrumYAxis(for: currentGroup)
        )
        let currentColumn = axis == .x
            ? currentSelection.xColumn
            : currentSelection.yColumn
        guard column != currentColumn else { return }

        let plan: SpectrumAxisPreferenceUpdatePlan
        do {
            plan = try SpectrumAxisPreferenceUpdatePlan(
                group: SpectrumAxisRuntimeGroup(currentGroup),
                changing: axis,
                to: column,
                currentSelection: currentSelection,
                pathIndex: session.pathIndex
            )
        } catch {
            dataset.reportValidationRejection(
                title: "Spectrum axes could not be updated",
                message: error.localizedDescription,
                severity: .warning
            )
            return
        }

        let updatedAt = Date()
        let successMessage =
            "Using \(plan.selection.xColumn) vs "
            + "\(plan.selection.yColumn) for \(currentGroup.title)."
        dataset.performMetadataMutation(
            unavailableMessage: DatasetSessionController.metadataUnavailableForSpectrumAxesMessage,
            successMessage: successMessage,
            failurePrefix: "Spectrum axes could not be updated",
            mutation: { record in
                let updated = try plan.applying(
                    to: record.spectrumAxisPreferences
                )
                try record.replaceSpectrumAxisPreferences(
                    with: updated,
                    updatedAt: updatedAt
                )
            },
            onVerified: { [weak self] _ in
                self?.restoreSpectrumAxisPreferences()
            }
        )
    }

    public func setSpectrum(_ spectrum: SpectroscopyFile, visible: Bool) {
        guard let dataset else { return }
        guard let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Visibility metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForSpectrumVisibilityMessage,
                severity: .warning
            )
            return
        }
        guard !dataset.isLoading else {
            dataset.reportValidationRejection(
                title: "Folder scan in progress",
                message: "Wait for the folder scan to finish.",
                severity: .warning
            )
            return
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }
        guard dataset.spectra.contains(where: { $0.id == spectrum.id }) else {
            dataset.reportValidationRejection(
                title: "Spectrum unavailable",
                message: "The spectrum is no longer available.",
                severity: .warning
            )
            return
        }
        guard visible != isSpectrumVisible(spectrum) else { return }

        let plan: HiddenSpectrumUpdatePlan
        do {
            plan = try HiddenSpectrumUpdatePlan(
                datID: spectrum.id,
                visible: visible,
                pathIndex: session.pathIndex
            )
        } catch {
            dataset.reportValidationRejection(
                title: "Spectrum visibility could not be updated",
                message: error.localizedDescription,
                severity: .warning
            )
            return
        }

        let updatedAt = Date()
        dataset.performMetadataMutation(
            unavailableMessage: DatasetSessionController.metadataUnavailableForSpectrumVisibilityMessage,
            successMessage: visible
                ? "Showing \(spectrum.filename)."
                : "Hidden \(spectrum.filename).",
            failurePrefix: "Spectrum visibility could not be updated",
            mutation: { record in
                let updated = try plan.applying(
                    to: record.hiddenDATPaths
                )
                try record.replaceHiddenDATPaths(
                    with: updated,
                    updatedAt: updatedAt
                )
            },
            onVerified: { [weak self] _ in
                guard let self else { return }
                restoreHiddenSpectrumVisibility()
                reconcileSingleSpectroscopyState()
            }
        )
    }

    public func selectSpectrumRow(
        _ spectrum: SpectroscopyFile,
        modifiers: NSEvent.ModifierFlags,
        tagContext: UUID? = nil
    ) {
        let relevantModifiers = modifiers.intersection([.command, .shift])
        let rowModifier: SpectrumRowModifier
        if relevantModifiers.contains(.command) {
            rowModifier = .command
        } else if relevantModifiers.contains(.shift) {
            rowModifier = .shift
        } else {
            rowModifier = .plain
        }
        let interaction = SpectrumRowInteractionPlan(
            existingAssociationIDs: sidebarSelectedSpectrumIDs,
            clickedID: spectrum.id,
            modifier: rowModifier,
            clickedIsVisible: isSpectrumVisible(spectrum)
        )
        sidebarSelectedSpectrumIDs = interaction.associationIDs

        if let parentID = spectrumParentIDBySpectrumID[spectrum.id],
           let parent = selection?.file(for: parentID) {
            if selection?.selectedID != parent.id {
                selection?.select(parent, tagContext: tagContext, trigger: .pointer)
            }
        }
        if interaction.shouldFocusClickedSpectrum {
            focusSingleSpectrum(spectrum)
        }
    }

    // MARK: - Drag Payloads (S-11 Bounded FIFO) & Manual Associations (D10)

    public func dragToken(for spectrum: SpectroscopyFile) -> String {
        if !sidebarSelectedSpectrumIDs.contains(spectrum.id) {
            sidebarSelectedSpectrumIDs = [spectrum.id]
        }
        let ids = Array(sidebarSelectedSpectrumIDs)
        let token = UUID().uuidString
        spectrumDragPayloads[token] = ids
        spectrumDragOrder.append(token)
        while spectrumDragOrder.count > Self.maxDragPayloads {
            let evicted = spectrumDragOrder.removeFirst()
            spectrumDragPayloads.removeValue(forKey: evicted)
        }
        return token
    }

    public func clearDragPayload(forToken token: String) {
        spectrumDragPayloads.removeValue(forKey: token)
        spectrumDragOrder.removeAll { $0 == token }
    }

    public func clearAllDragPayloads() {
        spectrumDragPayloads.removeAll()
        spectrumDragOrder.removeAll()
    }

    public func associateSpectra(
        fromDragToken token: String,
        to file: SXMMetadata,
        tagContext: UUID? = nil
    ) -> Bool {
        defer {
            clearDragPayload(forToken: token)
        }
        guard let ids = spectrumDragPayloads[token], !ids.isEmpty else {
            dataset?.reportValidationRejection(
                title: "Drag selection expired",
                message: "Drag the spectrum again to associate it.",
                severity: .information
            )
            return false
        }
        guard let dataset else { return false }
        guard let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Association metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForSpectrumChangesMessage,
                severity: .warning
            )
            return false
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return false
        }
        let currentSpectrumIDs = Set(dataset.spectra.map(\.id))
        guard currentSpectrumIDs.isSuperset(of: ids),
              selection?.file(for: file.id) != nil else {
            dataset.reportValidationRejection(
                title: "Selection unavailable",
                message: "The association selection is no longer available.",
                severity: .warning
            )
            return false
        }

        let plan: ManualAssociationUpdatePlan
        do {
            plan = try ManualAssociationUpdatePlan(
                datIDs: ids,
                targetSXMID: file.id,
                pathIndex: session.pathIndex
            )
        } catch {
            dataset.reportValidationRejection(
                title: "Spectra could not be associated",
                message: error.localizedDescription,
                severity: .warning
            )
            return false
        }

        let updatedAt = Date()
        let successMessage =
            "Associated \(ids.count) spectrum file"
            + (ids.count == 1 ? "" : "s")
            + " with \(file.filename)."
        dataset.performMetadataMutation(
            unavailableMessage: DatasetSessionController.metadataUnavailableForSpectrumChangesMessage,
            successMessage: successMessage,
            failurePrefix: "Spectra could not be associated",
            mutation: { record in
                let updated = try plan.applying(
                    to: record.manualAssociations
                )
                try record.replaceManualAssociations(
                    with: updated,
                    updatedAt: updatedAt
                )
            },
            onVerified: { [weak self] _ in
                guard let self else { return }
                restoreManualSpectrumAssociations()
                rebuildSpectrumGroups()
                dataset.activateTagContextIfNeeded(tagContext)
                sidebarSelectedSpectrumIDs = Set(ids)
                selection?.updateSelection(trigger: .programmatic) { state, visibleIDs in
                    state.selectOnly(file.id, in: visibleIDs)
                }
            }
        )
        return true
    }

    public func manualAssociationResolution(
        for spectrum: SpectroscopyFile
    ) -> ManualSpectrumAssociationResolution {
        manualAssociationProjection?.resolution(forDATID: spectrum.id) ?? .automaticAllowed
    }

    public func resetManualSpectrumAssociation(for spectrum: SpectroscopyFile) {
        resetManualSpectrumAssociations(for: [spectrum])
    }

    public func resetManualSpectrumAssociations(for targets: [SpectroscopyFile]) {
        guard !targets.isEmpty else {
            dataset?.reportValidationRejection(
                title: "No spectra selected",
                message: "Select one or more spectra to reset manual associations.",
                severity: .information
            )
            return
        }
        guard let dataset else { return }
        guard let session = dataset.activeDatasetSession else {
            dataset.reportValidationRejection(
                title: "Association metadata unavailable",
                message: DatasetSessionController.metadataUnavailableForSpectrumChangesMessage,
                severity: .warning
            )
            return
        }
        guard !dataset.isLoading else {
            dataset.reportValidationRejection(
                title: "Folder scan in progress",
                message: "Wait for the folder scan to finish.",
                severity: .warning
            )
            return
        }
        guard !dataset.isMetadataBusy else {
            dataset.reportValidationRejection(
                title: "Metadata operation in progress",
                message: "Wait for the current metadata operation to finish.",
                severity: .warning
            )
            return
        }

        var collectedTargetIDs: Set<SpectroscopyFile.ID> = []
        for spectrum in targets {
            guard session.pathIndex.datPath(for: spectrum.id) != nil else {
                dataset.reportValidationRejection(
                    title: "Spectrum not indexed",
                    message: "“\(spectrum.filename)” is not in the active dataset.",
                    severity: .warning
                )
                return
            }
            collectedTargetIDs.insert(spectrum.id)
        }
        let targetIDs = collectedTargetIDs

        let pathIndex = session.pathIndex
        let preflightPlan = ManualAssociationRemovalPlan(
            datIDs: targetIDs,
            pathIndex: pathIndex,
            existing: session.verifiedRecord.manualAssociations
        )
        guard preflightPlan.removedCount > 0 else {
            dataset.reportValidationRejection(
                title: "Already automatic",
                message: "Selected spectra already use automatic association.",
                severity: .information
            )
            return
        }

        let removedCount = preflightPlan.removedCount
        let updatedAt = Date()
        let successMessage =
            "Restored automatic association for \(removedCount) spectrum file"
            + (removedCount == 1 ? "" : "s")
            + "."
        dataset.performMetadataMutation(
            unavailableMessage: DatasetSessionController.metadataUnavailableForSpectrumChangesMessage,
            successMessage: successMessage,
            failurePrefix: "Manual spectrum association could not be reset",
            mutation: { record in
                let plan = ManualAssociationRemovalPlan(
                    datIDs: targetIDs,
                    pathIndex: pathIndex,
                    existing: record.manualAssociations
                )
                try record.replaceManualAssociations(
                    with: plan.associations,
                    updatedAt: updatedAt
                )
            },
            onVerified: { [weak self] _ in
                guard let self else { return }
                restoreManualSpectrumAssociations()
                rebuildSpectrumGroups()
            }
        )
    }

    // MARK: - Association & Preference Restoration

    public func applyAssociations(_ result: SpectroscopyAssociationResult) {
        spectrumParentIDBySpectrumID = result.parentIDBySpectrumID
        spectrumGroupsByFileID = result.groupsByFileID
        unassociatedSpectrumIDs = result.unassociatedSpectrumIDs
        spectraByFileID = result.spectraByFileID
        associatedDATFilenamesByFileID = result.associatedDATFilenamesByFileID
        bumpAssociationRevision()
    }

    internal func applySpectrumAssociations(_ result: SpectroscopyAssociationResult) {
        if let dataset, dataset.associatedDATFilenamesProvider == nil {
            dataset.associatedDATFilenamesProvider = { [weak self] file in
                self?.associatedDATFilenamesByFileID[file.id] ?? []
            }
        }
        applyAssociations(result)
        restoreSpectrumAxisPreferences()
        reconcileSingleSpectroscopyState()
    }

    internal func restoreManualSpectrumAssociations() {
        guard let dataset,
              let session = dataset.activeDatasetSession else {
            manualAssociationProjection = nil
            return
        }
        manualAssociationProjection = ManualSpectrumAssociationProjection(
            associations: session.verifiedRecord.manualAssociations,
            pathIndex: session.pathIndex,
            availableSXMIDs: Set(dataset.files.map(\.id))
        )
    }

    internal func restoreHiddenSpectrumVisibility() {
        guard let session = dataset?.activeDatasetSession else {
            hiddenSpectrumIDs = []
            return
        }
        let projection = HiddenSpectrumProjection(
            hiddenDATPaths: session.verifiedRecord.hiddenDATPaths,
            pathIndex: session.pathIndex
        )
        hiddenSpectrumIDs = projection.hiddenDATIDs
    }

    internal func rebuildSpectrumGroups() {
        guard let dataset else { return }
        let associated = (try? Self.computeAssociations(
            spectra: dataset.spectra,
            sxmFiles: dataset.files,
            manualAssociationProjection: manualAssociationProjection,
            checkCancellation: false
        )) ?? SpectroscopyAssociationResult(
            groupsByFileID: [:],
            parentIDBySpectrumID: [:],
            unassociatedSpectrumIDs: Set(dataset.spectra.map(\.id)),
            spectraByFileID: [:],
            associatedDATFilenamesByFileID: [:]
        )
        applySpectrumAssociations(associated)
    }

    internal func reconcileSingleSpectroscopyState() {
        let groups = selection?.selectedFile.map {
            presentedSpectrumGroups(for: $0)
        } ?? []
        singleSpectroscopyState.reconcile(with: groups)
    }

    internal func restoreSpectrumAxisPreferences() {
        let groups = spectrumGroupsByFileID.values
            .flatMap { $0 }
            .map(SpectrumAxisRuntimeGroup.init)
        guard let session = dataset?.activeDatasetSession else {
            spectrumAxisState = SpectrumAxisPreferenceProjection.safeDefaults(
                for: groups
            )
            spectrumAxisRestoreIssues = []
            return
        }
        let projection = SpectrumAxisPreferenceProjection(
            preferences: session.verifiedRecord.spectrumAxisPreferences,
            groups: groups,
            pathIndex: session.pathIndex
        )
        spectrumAxisState = projection.axisState
        spectrumAxisRestoreIssues = projection.issues
    }

    // MARK: - Off-MainActor Association Computation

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

    /// Returns automatic SXM parent IDs for each spectrum (filename prefix first,
    /// then binary-searched timestamp fallback), shared by association and metadata import.
    internal nonisolated static func automaticParentIDs(
        spectra: [SpectroscopyFile],
        sxmFiles: [SXMMetadata]
    ) -> [SpectroscopyFile.ID: SXMMetadata.ID] {
        guard !sxmFiles.isEmpty else { return [:] }
        let sxmByTime = sxmFiles.sorted { lhs, rhs in
            if lhs.modifiedTime == rhs.modifiedTime {
                return lhs.filename.localizedStandardCompare(rhs.filename)
                    == .orderedAscending
            }
            return lhs.modifiedTime < rhs.modifiedTime
        }
        let prefixMatcher = BasenamePrefixMatcher(sxmFiles: sxmFiles)
        var result: [SpectroscopyFile.ID: SXMMetadata.ID] = Dictionary(
            minimumCapacity: spectra.count
        )
        for spectrum in spectra {
            let spectrumBase = spectrum.path
                .deletingPathExtension()
                .lastPathComponent
                .lowercased()
            if let parent = prefixMatcher.match(spectrumBasenameLowercased: spectrumBase)
                ?? automaticParentByTime(for: spectrum.modifiedTime, in: sxmByTime) {
                result[spectrum.id] = parent.id
            }
        }
        return result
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
        clearAllDragPayloads()
        cachedVisibleDisplayItems = nil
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
