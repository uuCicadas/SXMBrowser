import Foundation
import Observation
import SXMBrowserAppCore
import SXMBrowserCore
import Testing
@testable import SXMBrowserNativeUI

@MainActor
@Test
func derivedListsMemoizeAcrossRepeatedReadsAndUnrelatedMutations() {
    let model = AppModel()
    let f1 = makeTestSXM(filename: "b_scan.sxm", modifiedOffset: 10)
    let f2 = makeTestSXM(filename: "a_scan.sxm", modifiedOffset: 20)
    let f3 = makeTestSXM(filename: "c_bias.sxm", modifiedOffset: 30)
    model.dataset.files = [f1, f2, f3]

    let sorted1 = model.dataset.sortedFiles
    let sorted2 = model.dataset.sortedFiles
    #expect(sorted1.map(\.id) == sorted2.map(\.id))
    #expect(model.dataset.sortedFilesComputeCount == 1)

    let visible1 = model.dataset.visibleFiles
    let visible2 = model.dataset.visibleFiles
    #expect(visible1.map(\.id) == visible2.map(\.id))
    #expect(model.dataset.visibleFilesComputeCount == 1)

    // Unrelated viewer and status mutations must not recompute sorted/visible lists.
    model.viewer.scaleMin = -1.25
    model.viewer.scaleMax = 2.5
    model.dataset.status = "Rendered preview."
    _ = model.dataset.sortedFiles
    _ = model.dataset.visibleFiles
    #expect(model.dataset.sortedFilesComputeCount == 1)
    #expect(model.dataset.visibleFilesComputeCount == 1)

    // Changing search filters visibleFiles without re-sorting.
    model.dataset.appliedFilenameSearch = "scan"
    let filtered = model.dataset.visibleFiles
    #expect(filtered.map(\.filename).contains("b_scan.sxm"))
    #expect(filtered.map(\.filename).contains("a_scan.sxm"))
    #expect(!filtered.map(\.filename).contains("c_bias.sxm"))
    #expect(model.dataset.sortedFilesComputeCount == 1)
    #expect(model.dataset.visibleFilesComputeCount == 2)

    // Toggling sort order invalidates both sortedFiles and visibleFiles cleanly.
    let previousSortAscending = model.dataset.sortAscending
    defer {
        model.dataset.sortAscending = previousSortAscending
    }
    model.dataset.sortAscending = !previousSortAscending
    _ = model.dataset.sortedFiles
    _ = model.dataset.visibleFiles
    #expect(model.dataset.sortedFilesComputeCount == 2)
    #expect(model.dataset.visibleFilesComputeCount == 3)
}

@MainActor
@Test
func observableControllersIsolateCrossDomainUpdates() {
    let model = AppModel()
    model.dataset.files = [makeTestSXM(filename: "sample_001.sxm")]

    // 1. Mutating viewer.scaleMin must not invalidate dataset status, visibleFiles, or spectroscopy.
    let statusChangedOnScale = LockedFlag()
    let visibleChangedOnScale = LockedFlag()
    let spectroscopyChangedOnScale = LockedFlag()
    let scaleChanged = LockedFlag()

    withObservationTracking {
        _ = model.dataset.status
    } onChange: {
        statusChangedOnScale.trigger()
    }
    withObservationTracking {
        _ = model.dataset.visibleFiles
    } onChange: {
        visibleChangedOnScale.trigger()
    }
    withObservationTracking {
        _ = model.spectroscopy.singleSpectroscopyState
    } onChange: {
        spectroscopyChangedOnScale.trigger()
    }
    withObservationTracking {
        _ = model.viewer.scaleMin
    } onChange: {
        scaleChanged.trigger()
    }

    model.viewer.scaleMin = -0.42
    #expect(scaleChanged.isTriggered)
    #expect(!statusChangedOnScale.isTriggered)
    #expect(!visibleChangedOnScale.isTriggered)
    #expect(!spectroscopyChangedOnScale.isTriggered)

    // 2. Mutating dataset.status must only fire status observer, not visibleFiles or viewer frame.
    let statusChanged = LockedFlag()
    let visibleChangedOnStatus = LockedFlag()
    let frameChangedOnStatus = LockedFlag()

    withObservationTracking {
        _ = model.dataset.status
    } onChange: {
        statusChanged.trigger()
    }
    withObservationTracking {
        _ = model.dataset.visibleFiles
    } onChange: {
        visibleChangedOnStatus.trigger()
    }
    withObservationTracking {
        _ = model.viewer.renderedFrame
    } onChange: {
        frameChangedOnStatus.trigger()
    }

    model.dataset.status = "Loaded folder."
    #expect(statusChanged.isTriggered)
    #expect(!visibleChangedOnStatus.isTriggered)
    #expect(!frameChangedOnStatus.isTriggered)

    // 3. Mutating spectroscopy.singleSpectroscopyState must not invalidate viewer.scaleMax or sortedFiles.
    let spectroscopyChanged = LockedFlag()
    let scaleMaxChangedOnSpec = LockedFlag()
    let sortedChangedOnSpec = LockedFlag()

    withObservationTracking {
        _ = model.spectroscopy.singleSpectroscopyState
    } onChange: {
        spectroscopyChanged.trigger()
    }
    withObservationTracking {
        _ = model.viewer.scaleMax
    } onChange: {
        scaleMaxChangedOnSpec.trigger()
    }
    withObservationTracking {
        _ = model.dataset.sortedFiles
    } onChange: {
        sortedChangedOnSpec.trigger()
    }

    model.spectroscopy.singleSpectroscopyState.activateGroup("g1")
    #expect(spectroscopyChanged.isTriggered)
    #expect(!scaleMaxChangedOnSpec.isTriggered)
    #expect(!sortedChangedOnSpec.isTriggered)
}

private func makeTestSpectrum(
    id: UUID = UUID(),
    folderPath: String = "/tmp/sxm-test",
    filename: String,
    modifiedOffset: TimeInterval
) -> SpectroscopyFile {
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    let modifiedTime = baseDate.addingTimeInterval(modifiedOffset)
    let curve = SpectroscopyCurve(
        id: id,
        filename: filename,
        modifiedTime: modifiedTime,
        columns: ["Bias", "Current"],
        valuesByColumn: [
            "Bias": [-1.0, 1.0],
            "Current": [-2.0, 2.0],
        ],
        x: [-1.0, 1.0],
        y: [-2.0, 2.0]
    )
    return SpectroscopyFile(
        id: id,
        path: URL(fileURLWithPath: "\(folderPath)/\(filename)"),
        filename: filename,
        kind: .bias,
        experiment: "Bias",
        modifiedTime: modifiedTime,
        savedTime: nil,
        position: nil,
        xLabel: "Bias",
        yLabel: "Current",
        colorIndex: 0,
        curve: curve
    )
}

@MainActor
@Test
func spectroscopyComputeAssociationsPopulatesO1IndicesAndUpdatesSearchCache() async throws {
    let folderURL = URL(fileURLWithPath: "/tmp/sxm-test")
    let s1 = makeTestSXM(filename: "scan_01.sxm", modifiedOffset: 100)
    let s2 = makeTestSXM(filename: "scan_01_detail.sxm", modifiedOffset: 200)
    let s3 = makeTestSXM(filename: "other.sxm", modifiedOffset: 300)

    let dPrefix = makeTestSpectrum(
        filename: "SCAN_01_DETAIL_iv_10.dat",
        modifiedOffset: 50
    )
    let dPrefixFirst = makeTestSpectrum(
        filename: "SCAN_01_DETAIL_iv_2.dat",
        modifiedOffset: 55
    )
    let dTime = makeTestSpectrum(
        filename: "unmatched_bias.dat",
        modifiedOffset: 250
    )
    let dEarly = makeTestSpectrum(
        filename: "very_early.dat",
        modifiedOffset: 10
    )
    let dManual = makeTestSpectrum(
        filename: "manual_override.dat",
        modifiedOffset: 110
    )
    let dMissingManual = makeTestSpectrum(
        filename: "missing_target.dat",
        modifiedOffset: 120
    )

    let sxmFiles = [s1, s2, s3]
    let spectra = [dPrefix, dPrefixFirst, dTime, dEarly, dManual, dMissingManual]

    let pathIndex = try DatasetPathIndex(
        folderURL: folderURL,
        sxmFiles: sxmFiles,
        spectroscopyFiles: spectra
    )
    let projection = ManualSpectrumAssociationProjection(
        associations: [
            try DatasetManualAssociationV1(
                datPath: "manual_override.dat",
                sxmPath: "other.sxm"
            ),
            try DatasetManualAssociationV1(
                datPath: "missing_target.dat",
                sxmPath: "deleted.sxm"
            ),
        ],
        pathIndex: pathIndex,
        availableSXMIDs: Set(sxmFiles.map(\.id))
    )

    let asyncResult = try await SpectroscopyController.computeAssociations(
        spectra: spectra,
        sxmFiles: sxmFiles,
        manualAssociationProjection: projection
    )
    let detachedResult = try await runDetachedCancellable {
        try SpectroscopyController.computeAssociations(
            spectra: spectra,
            sxmFiles: sxmFiles,
            manualAssociationProjection: projection
        )
    }

    #expect(asyncResult.parentIDBySpectrumID == detachedResult.parentIDBySpectrumID)
    #expect(asyncResult.unassociatedSpectrumIDs == detachedResult.unassociatedSpectrumIDs)

    let model = AppModel()
    model.dataset.files = sxmFiles
    model.dataset.spectra = spectra
    model.applySpectrumAssociations(asyncResult)

    // Pre-sorted O(1) dictionary checks (localizedStandardCompare orders _2 before _10).
    #expect(
        model.spectroscopy.spectraByFileID[s2.id]?.map(\.filename)
            == ["SCAN_01_DETAIL_iv_2.dat", "SCAN_01_DETAIL_iv_10.dat", "unmatched_bias.dat"]
    )
    #expect(
        model.spectroscopy.associatedDATFilenamesByFileID[s2.id]
            == ["SCAN_01_DETAIL_iv_2.dat", "SCAN_01_DETAIL_iv_10.dat", "unmatched_bias.dat"]
    )
    #expect(model.spectra(for: s2).map(\.id) == [dPrefixFirst.id, dPrefix.id, dTime.id])
    #expect(model.spectroscopy.spectra(for: s1).map(\.id) == [dEarly.id])
    #expect(model.spectroscopy.spectra(for: s3).map(\.id) == [dManual.id])
    #expect(model.spectroscopy.unassociatedSpectrumIDs == [dMissingManual.id])

    // Search reads O(1) associatedDATFilenamesByFileID and invalidates on association updates.
    model.dataset.appliedFilenameSearch = "unmatched_bias"
    #expect(model.dataset.visibleFiles.map(\.id) == [s2.id])

    // Rebuilding with cleared manual projection reassigns manual_override.dat and missing_target.dat by timestamp to s1.
    model.manualAssociationProjection = nil
    model.rebuildSpectrumGroups()
    #expect(
        model.spectroscopy.spectraByFileID[s1.id]?.map(\.id)
            == [dManual.id, dMissingManual.id, dEarly.id]
    )
    model.dataset.appliedFilenameSearch = "manual_override"
    #expect(model.dataset.visibleFiles.map(\.id) == [s1.id])

    // Pre-cancelled worker throws CancellationError.
    let cancelledTask = Task {
        try await SpectroscopyController.computeAssociations(
            spectra: spectra,
            sxmFiles: sxmFiles
        )
    }
    cancelledTask.cancel()
    await #expect(throws: CancellationError.self) {
        _ = try await cancelledTask.value
    }
}

@MainActor
@Test
func largeDatasetSortDecorateUndecorateAndSpectroscopySearchCorrectness() async throws {
    let sxmCount = 1_000
    let spectraCount = 3_000
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

    var sxmFiles: [SXMMetadata] = []
    sxmFiles.reserveCapacity(sxmCount)
    for index in (0..<sxmCount).reversed() {
        let filename = String(format: "au111_%04d.sxm", index)
        let path = URL(fileURLWithPath: "/tmp/sxm-test/sub/../\(filename)")
        let recordedOffset: TimeInterval? = index.isMultiple(of: 5) ? nil : TimeInterval((sxmCount - index) * 3)
        let metadata = SXMMetadata(
            path: path,
            filename: filename,
            header: [:],
            recordedTime: recordedOffset.map { baseDate.addingTimeInterval($0) },
            modifiedTime: baseDate.addingTimeInterval(TimeInterval(index * 10)),
            pixels: (width: 128, height: 128),
            scanRange: (x: 10e-9, y: 10e-9),
            scanOffset: (x: 0, y: 0),
            scanAngle: 0,
            scanDir: "up",
            zControllerOn: true,
            channels: [
                SXMChannel(
                    name: "Z",
                    unit: "m",
                    directions: [.fwd],
                    kind: .topography
                )
            ],
            defaultChannel: "Z"
        )
        sxmFiles.append(metadata)
    }

    var spectra: [SpectroscopyFile] = []
    spectra.reserveCapacity(spectraCount)
    for index in 0..<spectraCount {
        let targetSXMIndex = index % sxmCount
        let filename: String
        let modifiedOffset: TimeInterval
        if index.isMultiple(of: 3) {
            filename = String(format: "au111_%04d_spec_%04d.dat", targetSXMIndex, index)
            modifiedOffset = 0
        } else {
            filename = String(format: "bias_curve_%04d.dat", index)
            modifiedOffset = TimeInterval(targetSXMIndex * 10 + 4)
        }
        spectra.append(
            makeTestSpectrum(
                filename: filename,
                modifiedOffset: modifiedOffset
            )
        )
    }

    let model = AppModel()
    let prevSortMode = model.dataset.sortMode
    let prevSortAscending = model.dataset.sortAscending
    defer {
        model.dataset.sortMode = prevSortMode
        model.dataset.sortAscending = prevSortAscending
    }

    model.dataset.files = sxmFiles
    model.dataset.spectra = spectra

    // Verify decorate-sort-undecorate across all sort modes and directions.
    for sortMode in [SortMode.name, .modifiedTime, .recordedTime] {
        for ascending in [true, false] {
            model.dataset.sortMode = sortMode
            model.dataset.sortAscending = ascending
            let actual = model.dataset.sortedFiles
            let expected = sxmFiles.sorted { lhs, rhs in
                FileSortComparator.orderedBefore(
                    FileSortValue(
                        identity: lhs.path.standardizedFileURL.path,
                        filename: lhs.filename,
                        modifiedTime: lhs.modifiedTime,
                        recordedTime: lhs.recordedTime
                    ),
                    FileSortValue(
                        identity: rhs.path.standardizedFileURL.path,
                        filename: rhs.filename,
                        modifiedTime: rhs.modifiedTime,
                        recordedTime: rhs.recordedTime
                    ),
                    criterion: sortMode.sortCriterion,
                    ascending: ascending
                )
            }
            #expect(actual.map(\.id) == expected.map(\.id))
            if sortMode == .recordedTime {
                let firstNilIndex = actual.firstIndex { $0.recordedTime == nil }
                #expect(firstNilIndex == 800)
                #expect(actual.suffix(from: 800).allSatisfy { $0.recordedTime == nil })
            }
        }
    }

    let associations = try await SpectroscopyController.computeAssociations(
        spectra: spectra,
        sxmFiles: sxmFiles
    )
    model.applySpectrumAssociations(associations)

    #expect(model.spectroscopy.unassociatedSpectrumIDs.isEmpty)
    #expect(model.spectroscopy.spectraByFileID.count == sxmCount)
    #expect(model.spectroscopy.associatedDATFilenamesByFileID.count == sxmCount)

    // Verify search matches both SXM filename and associated DAT filename accurately.
    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    model.dataset.appliedFilenameSearch = "au111_0427"
    #expect(model.dataset.visibleFiles.map(\.filename) == ["au111_0427.sxm"])

    // bias_curve_0427.dat has targetSXMIndex = 427 (427 % 3 != 0) -> timestamp-matched to au111_0427.sxm.
    model.dataset.appliedFilenameSearch = "bias_curve_0427"
    #expect(model.dataset.visibleFiles.map(\.filename) == ["au111_0427.sxm"])
}
