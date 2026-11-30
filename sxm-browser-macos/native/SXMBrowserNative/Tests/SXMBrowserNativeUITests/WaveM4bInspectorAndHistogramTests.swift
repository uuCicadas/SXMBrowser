import AppKit
import CoreGraphics
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private struct M4bStaticMatrixReader: SXMMatrixReading {
    let matrices: [MatrixKey: Matrix]

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        guard let matrix = matrices[key] else {
            throw SXMParserError.matrixNotFound(
                metadata.path,
                channel: key.channel,
                direction: key.direction
            )
        }
        return matrix
    }
}

private struct M4bImmediateBackend: RenderBackend {
    func process(_ matrix: Matrix, mode: ProcessingMode) async throws -> Matrix {
        matrix
    }

    func statistics(_ matrix: Matrix) async throws -> MatrixStatistics? {
        try SXMRenderer.statistics(matrix, cancellation: .task)
    }

    func histogram(
        _ matrix: Matrix,
        statistics: MatrixStatistics,
        bins: Int
    ) async throws -> HistogramDistribution {
        try SXMRenderer.histogram(
            matrix,
            statistics: statistics,
            bins: bins,
            cancellation: .task
        )
    }

    func image(_ matrix: Matrix, options: RenderOptions) async throws -> CGImage {
        makeTestImage(width: matrix.width, height: matrix.height)
    }
}

private func makeIsolatedM4bDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM4bInspectorTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

private func makeM4bFrequencyShiftSXM(filename: String = "afm_m4b.sxm") -> SXMMetadata {
    SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-test/\(filename)"),
        filename: filename,
        header: [
            "BIAS": "-0.15",
            "Z-CONTROLLER": "Name\ton\tSetpoint\nlog Current\t0\t3.0E-11 A",
        ],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        pixels: (width: 4, height: 4),
        scanRange: (x: 5e-9, y: 5e-9),
        scanOffset: (x: 1e-9, y: -2e-9),
        scanAngle: 15,
        scanDir: "down",
        zControllerOn: false,
        channels: [
            SXMChannel(
                name: "Z",
                unit: "m",
                directions: [.fwd, .bwd],
                kind: .topography
            ),
            SXMChannel(
                name: "OC_M1_Freq._Shift",
                unit: "Hz",
                directions: [.fwd, .bwd],
                kind: .afm
            ),
        ],
        defaultChannel: "OC_M1_Freq._Shift"
    )
}

@Test
func inspectorTabEnumerationCoversThreeGroupedTabsInDisplayInfoSpectraOrder() {
    #expect(InspectorTab.allCases == [.display, .info, .spectra])
    #expect(InspectorTab.allCases.map(\.label) == ["Display", "Info", "Spectra"])
    #expect(InspectorTab.display.id == "display")
    #expect(InspectorTab.info.id == "info")
    #expect(InspectorTab.spectra.id == "spectra")
}

@MainActor
@Test
func rangePresetExcludesManualFourthSegmentAndShowsCustomPillOnlyWhenManual() async {
    #expect(InspectorView.rangePresetOptions == [.full, .percentile, .sigma])
    #expect(!InspectorView.rangePresetOptions.contains(.manual))
    #expect(InspectorView.segmentedRangeSelection(for: .full) == .full)
    #expect(InspectorView.segmentedRangeSelection(for: .percentile) == .percentile)
    #expect(InspectorView.segmentedRangeSelection(for: .sigma) == .sigma)
    #expect(InspectorView.segmentedRangeSelection(for: .manual) == nil)
    #expect(!InspectorView.showsCustomScaleBadge(for: .full))
    #expect(!InspectorView.showsCustomScaleBadge(for: .percentile))
    #expect(!InspectorView.showsCustomScaleBadge(for: .sigma))
    #expect(InspectorView.showsCustomScaleBadge(for: .manual))

    let iso = makeIsolatedM4bDefaults()
    defer { iso.cleanup() }
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let reader = M4bStaticMatrixReader(matrices: [
        MatrixKey(channel: "Z", direction: .fwd): matrix,
    ])
    let coordinator = RenderCoordinator(matrixReader: reader, backend: M4bImmediateBackend())
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    let file = makeTestSXM(filename: "range_preset.sxm")
    model.dataset.files = [file]
    model.mode = .single
    model.select(file)

    for _ in 0..<200 where model.selectedStats == nil {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.selectedStats != nil)
    #expect(model.scalePreset == .full)
    #expect(!InspectorView.showsCustomScaleBadge(for: model.scalePreset))

    model.applyScalePreset(.percentile)
    #expect(model.scalePreset == .percentile)
    #expect(InspectorView.segmentedRangeSelection(for: model.scalePreset) == .percentile)
    #expect(!InspectorView.showsCustomScaleBadge(for: model.scalePreset))

    model.applyScalePreset(.sigma)
    #expect(model.scalePreset == .sigma)
    #expect(InspectorView.segmentedRangeSelection(for: model.scalePreset) == .sigma)
    #expect(!InspectorView.showsCustomScaleBadge(for: model.scalePreset))

    model.updateScale(min: 2.0, max: 11.0)
    #expect(model.scalePreset == .manual)
    #expect(InspectorView.segmentedRangeSelection(for: model.scalePreset) == nil)
    #expect(InspectorView.showsCustomScaleBadge(for: model.scalePreset))

    model.applyScalePreset(.full)
    #expect(model.scalePreset == .full)
    #expect(InspectorView.segmentedRangeSelection(for: model.scalePreset) == .full)
    #expect(!InspectorView.showsCustomScaleBadge(for: model.scalePreset))
}

@Test
func histogramLogYStateAndTickGenerationScaleSmallBinsAndPreserveBounds() {
    #expect(HistogramView.barHeightFraction(count: 0, maxCount: 1_000, isLogY: false) == 0)
    #expect(HistogramView.barHeightFraction(count: 0, maxCount: 1_000, isLogY: true) == 0)
    #expect(HistogramView.barHeightFraction(count: 500, maxCount: 1_000, isLogY: false) == 0.5)
    #expect(HistogramView.barHeightFraction(count: 1_000, maxCount: 1_000, isLogY: false) == 1.0)
    #expect(HistogramView.barHeightFraction(count: 1_000, maxCount: 1_000, isLogY: true) == 1.0)

    let linearSmall = HistogramView.barHeightFraction(count: 10, maxCount: 1_000, isLogY: false)
    let logSmall = HistogramView.barHeightFraction(count: 10, maxCount: 1_000, isLogY: true)
    #expect(abs(linearSmall - 0.01) < 1e-9)
    let expectedLogSmall = log10(11.0) / log10(1_001.0)
    #expect(abs(logSmall - expectedLogSmall) < 1e-9)
    #expect(logSmall > linearSmall * 10)

    let linearTicks = HistogramView.yAxisTicks(maxCount: 1_000, isLogY: false)
    #expect(linearTicks.map(\.label) == ["0", "500", "1k"])
    #expect(linearTicks.first?.fraction == 0)
    #expect(linearTicks.last?.fraction == 1.0)

    let logTicks = HistogramView.yAxisTicks(maxCount: 1_000, isLogY: true)
    #expect(logTicks.map(\.label) == ["0", "10", "100", "1k"])
    #expect(logTicks.first?.fraction == 0)
    #expect(logTicks.last?.fraction == 1.0)
    #expect(HistogramView.formattedCountTick(262_144) == "262k")
    #expect(HistogramView.formattedCountTick(1_500_000) == "1.5M")
}

@Test
func histogramHandleAdjustableStepMovesOnePercentOfDataRangeAndEnforcesMinLessThanMax() throws {
    // Standard 1% stepping on [0, 100] with active window [20, 80].
    let incMin = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .increment,
            currentMin: 20,
            currentMax: 80,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(abs(incMin.min - 21) < 1e-9)
    #expect(incMin.max == 80)

    let decMin = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .decrement,
            currentMin: 20,
            currentMax: 80,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(abs(decMin.min - 19) < 1e-9)
    #expect(decMin.max == 80)

    let incMax = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .maximum,
            direction: .increment,
            currentMin: 20,
            currentMax: 80,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(incMax.min == 20)
    #expect(abs(incMax.max - 81) < 1e-9)

    let decMax = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .maximum,
            direction: .decrement,
            currentMin: 20,
            currentMax: 80,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(decMax.min == 20)
    #expect(abs(decMax.max - 79) < 1e-9)

    // Clamping at data bounds.
    let clampedFloor = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .decrement,
            currentMin: 0.2,
            currentMax: 80,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(clampedFloor.min == 0)

    let clampedCeiling = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .maximum,
            direction: .increment,
            currentMin: 20,
            currentMax: 99.6,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(clampedCeiling.max == 100)

    // Crossing guard: minimum cannot reach or pass maximum, and maximum cannot pass minimum.
    let minNearMax = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .increment,
            currentMin: 49.8,
            currentMax: 50.0,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(minNearMax.min < minNearMax.max)
    #expect(minNearMax.max == 50.0)

    let maxNearMin = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .maximum,
            direction: .decrement,
            currentMin: 50.0,
            currentMax: 50.2,
            dataMin: 0,
            dataMax: 100
        )
    )
    #expect(maxNearMin.min < maxNearMin.max)
    #expect(maxNearMin.min == 50.0)

    // Picometer scale (1e-12) and huge scale (1e6) both keep exact min < max separation.
    let picoStep = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .increment,
            currentMin: -50e-12,
            currentMax: 50e-12,
            dataMin: -100e-12,
            dataMax: 100e-12
        )
    )
    #expect(abs(picoStep.min - (-48e-12)) < 1e-20)
    #expect(picoStep.min < picoStep.max)

    let megaCross = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .increment,
            currentMin: 1.5e6,
            currentMax: 1.5001e6,
            dataMin: 1e6,
            dataMax: 2e6
        )
    )
    #expect(megaCross.min < megaCross.max)

    // Degenerate or non-finite inputs return nil safely.
    #expect(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .increment,
            currentMin: 1,
            currentMax: 1,
            dataMin: 1,
            dataMax: 1
        ) == nil
    )
    #expect(
        HistogramView.adjustedScaleBounds(
            handle: .maximum,
            direction: .decrement,
            currentMin: .nan,
            currentMax: 10,
            dataMin: 0,
            dataMax: 10
        ) == nil
    )
}

@Test
func paletteStripRailGradientAndScaleFieldDraftKeepUnitExternalToTextField() {
    let normalStops = PaletteStrip.railGradientStops(
        palette: .duskViolet,
        invert: false,
        dataMin: 0,
        dataMax: 100,
        scaleMin: 20,
        scaleMax: 80
    )
    #expect(normalStops.first?.location == 0)
    #expect(normalStops.last?.location == 1)
    #expect(zip(normalStops, normalStops.dropFirst()).allSatisfy { $0.location < $1.location })

    let expandedStops = PaletteStrip.railGradientStops(
        palette: .coolwarm,
        invert: true,
        dataMin: 20,
        dataMax: 80,
        scaleMin: 0,
        scaleMax: 100
    )
    #expect(expandedStops.first?.location == 0)
    #expect(expandedStops.last?.location == 1)
    #expect(zip(expandedStops, expandedStops.dropFirst()).allSatisfy { $0.location < $1.location })

    // ScaleField formats without appending channel unit inside the TextField so "m" never parses as milli.
    let formattedPico = ScaleField.formattedValue(-46.9e-12)
    #expect(formattedPico == "-46.9 p")
    #expect(!formattedPico.contains("pm"))
    let parsedPico = ScaleField.parseDraft(formattedPico)
    #expect(parsedPico != nil)
    if let parsedPico {
        #expect(abs(parsedPico - (-46.9e-12)) < 1e-18)
    }
    #expect(ScaleField.parseDraft("") == nil)
    #expect(ScaleField.parseDraft("NaN") == nil)
}

@MainActor
@Test
func inspectorAndHistogramViewsHostCleanlyAndPreserveFrequencyShiftBoundsCompatibility() async throws {
    let iso = makeIsolatedM4bDefaults()
    defer { iso.cleanup() }
    let fwdMatrix = Matrix(
        width: 4,
        height: 4,
        values: (0..<16).map { Float($0) - 10.25 }
    )
    let bwdMatrix = Matrix(
        width: 4,
        height: 4,
        values: (0..<16).map { Float($0) - 12.5 }
    )
    let reader = M4bStaticMatrixReader(matrices: [
        MatrixKey(channel: "OC_M1_Freq._Shift", direction: .fwd): fwdMatrix,
        MatrixKey(channel: "OC_M1_Freq._Shift", direction: .bwd): bwdMatrix,
    ])
    let coordinator = RenderCoordinator(matrixReader: reader, backend: M4bImmediateBackend())
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    let file = makeM4bFrequencyShiftSXM()
    model.dataset.files = [file]
    model.mode = .single
    model.actualInspectorVisible = true
    model.select(file)

    for _ in 0..<200 where model.selectedStats == nil {
        try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.selectedStats != nil)

    // Verify bidirectional palette + scope APIs used by InspectorView & Toolbar.
    model.viewer.applyPalette(.coolwarm, scope: .allSimilarChannels)
    #expect(model.selectedPalette == .coolwarm)
    #expect(model.paletteScope == .allSimilarChannels)
    #expect(model.afmPreviewPalette == .coolwarm)

    model.viewer.setPaletteScope(.currentImage)
    #expect(model.paletteScope == .currentImage)

    // Verify FrequencyShiftBounds key & loading stay intact alongside InspectorView.
    let fwdBoundsKey = try #require(
        model.frequencyShiftBoundsKey(
            for: file,
            channel: "OC_M1_Freq._Shift",
            direction: .fwd
        )
    )
    let fwdBounds = try #require(await model.loadFrequencyShiftBounds(for: file, key: fwdBoundsKey))
    #expect(AppTheme.formattedFrequencyShift(fwdBounds.min, unit: "Hz") == "-10.2 Hz")
    #expect(AppTheme.formattedFrequencyShift(fwdBounds.max, unit: "Hz") == "4.8 Hz")

    // Host InspectorView across all 3 tabs (Single + Manual + Grid + Spectra) & HistogramView at 1280x800 Inspector geometry.
    let spectrum = SpectroscopyFile(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000401")!,
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-test/spec_01.dat"),
        filename: "spec_01.dat",
        kind: .bias,
        experiment: "Bias Spectroscopy",
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        savedTime: nil,
        position: nil,
        xLabel: "Bias",
        yLabel: "Current",
        colorIndex: 0,
        curve: SpectroscopyCurve(
            filename: "spec_01.dat",
            modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
            columns: ["Bias", "Current"],
            valuesByColumn: ["Bias": [-1, 1], "Current": [-2e-11, 2e-11]],
            x: [-1, 1],
            y: [-2e-11, 2e-11]
        )
    )
    let group = SpectroscopyGroup.compatibleGroups(sxm: file, spectra: [spectrum])[0]
    model.spectroscopy.spectrumGroupsByFileID[file.id] = [group]
    model.spectroscopy.spectrumParentIDBySpectrumID[spectrum.id] = file.id
    model.updateScale(min: -8.0, max: 2.0)

    let hostingWindow = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 740),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    for tab in InspectorTab.allCases {
        let inspectorHost = NSHostingView(
            rootView: InspectorView(model: model, initialTab: tab, initialIsLogY: tab == .display)
        )
        inspectorHost.frame = NSRect(x: 0, y: 0, width: 320, height: 740)
        hostingWindow.contentView = inspectorHost
        inspectorHost.layoutSubtreeIfNeeded()

        if tab == .display {
            let scrollView = try #require(findFirstScrollView(in: inspectorHost))
            let documentView = try #require(scrollView.documentView)
            // At 1280x800 (~740 pt Inspector height), Display tab content should fit without vertical scrolling.
            #expect(documentView.frame.height <= scrollView.contentView.bounds.height + 1.0)
        }
    }

    // Host at minimum inspector width (260 pt) and in Grid mode as well.
    let narrowHost = NSHostingView(rootView: InspectorView(model: model))
    narrowHost.frame = NSRect(x: 0, y: 0, width: 260, height: 740)
    hostingWindow.contentView = narrowHost
    narrowHost.layoutSubtreeIfNeeded()

    // Host HistogramView in Single mode and verify interactive + accessibility stepping through AppModel.
    let histogramHost = NSHostingView(
        rootView: HistogramView(model: model, isLogY: true, channelUnit: "Hz")
    )
    histogramHost.frame = NSRect(x: 0, y: 0, width: 260, height: 120)
    hostingWindow.contentView = histogramHost
    histogramHost.layoutSubtreeIfNeeded()

    let stats = try #require(model.selectedStats)
    let stepped = try #require(
        HistogramView.adjustedScaleBounds(
            handle: .minimum,
            direction: .increment,
            currentMin: model.scaleMin ?? stats.p1,
            currentMax: model.scaleMax ?? stats.p99,
            dataMin: stats.min,
            dataMax: stats.max
        )
    )
    model.updateScale(min: stepped.min, max: stepped.max)
    #expect(model.scalePreset == .manual)
    #expect((model.scaleMin ?? -8.0) > -8.0)
    #expect((model.scaleMin ?? 0) < (model.scaleMax ?? 0))

    // Host InspectorView in Grid mode as well.
    model.setMode(.grid)
    let gridInspectorHost = NSHostingView(rootView: InspectorView(model: model))
    gridInspectorHost.frame = NSRect(x: 0, y: 0, width: 320, height: 740)
    hostingWindow.contentView = gridInspectorHost
    gridInspectorHost.layoutSubtreeIfNeeded()

    hostingWindow.orderOut(nil)
}

@MainActor
@Test
func processingPickerUsesDisplayCasesAndPreservesLegacySelection() async throws {
    let expectedDisplayCases: [ProcessingMode] = [
        .raw,
        .gwyddionMeanPlane,
        .planeLinear,
        .lineLinear,
    ]
    #expect(ProcessingMode.displayCases == expectedDisplayCases)
    for mode in expectedDisplayCases {
        #expect(InspectorView.processingMenuCases(for: mode) == expectedDisplayCases)
    }

    for legacy in [ProcessingMode.lineMean, .lineSlope, .lineDerivative] {
        #expect(InspectorView.processingMenuCases(for: legacy) == expectedDisplayCases + [legacy])
    }

    let iso = makeIsolatedM4bDefaults()
    defer { iso.cleanup() }
    let matrix = Matrix(width: 4, height: 4, values: (0..<16).map(Float.init))
    let reader = M4bStaticMatrixReader(matrices: [
        MatrixKey(channel: "Z", direction: .fwd): matrix,
    ])
    let coordinator = RenderCoordinator(matrixReader: reader, backend: M4bImmediateBackend())
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    let file = makeTestSXM(filename: "processing_picker.sxm")
    model.dataset.files = [file]
    model.mode = .single
    model.select(file)
    model.selectedProcessing = .gwyddionMeanPlane

    for _ in 0..<200 where model.selectedStats == nil {
        try? await Task.sleep(for: .milliseconds(5))
    }

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 740),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    defer {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    for width in [260.0, 320.0] {
        for mode in [ProcessingMode.gwyddionMeanPlane, .lineMean] {
            model.selectedProcessing = mode
            let host = NSHostingView(rootView: InspectorView(model: model))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 740)
            window.setContentSize(NSSize(width: width, height: 740))
            window.contentView = host
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
        }
    }
}

@Test
func scaleFieldDraftStatePreventsSpuriousManualFlipOnBlurAndResetsOnSelectionChange() throws {
    // 1. Focus + blur without user edit must NOT commit or flip auto scale to .manual.
    var state = ScaleFieldDraftState(initialValue: -61.234e-12)
    #expect(state.draftText == "-61.2 p")
    #expect(!state.isDirty)
    #expect(state.commitIfEdited(currentValue: -61.234e-12) == nil)
    #expect(state.draftText == "-61.2 p")
    #expect(!state.isDirty)

    // 2. Passive focus (without edits) still accepts external value updates.
    state.syncFromExternalValue(-42.0e-12, isFocused: true)
    #expect(state.draftText == "-42 p")
    #expect(!state.isDirty)

    // 3. Active dirty edit ignores external sync until committed or context changes.
    state.draftText = "-50 p"
    #expect(state.isDirty)
    state.syncFromExternalValue(-30.0e-12, isFocused: true)
    #expect(state.draftText == "-50 p")

    // 4. Valid dirty edit commits parsed value and normalizes baseline.
    let maybeCommitted = state.commitIfEdited(currentValue: -42.0e-12)
    let committed = try #require(maybeCommitted)
    #expect(abs(committed - (-50e-12)) < 1e-18)
    #expect(!state.isDirty)
    #expect(state.draftText == "-50 p")
    // Subsequent unedited blur is a no-op.
    #expect(state.commitIfEdited(currentValue: committed) == nil)

    // 5. Invalid edit reverts cleanly to current value without committing.
    state.draftText = "not-a-number"
    #expect(state.isDirty)
    #expect(state.commitIfEdited(currentValue: committed) == nil)
    #expect(state.draftText == "-50 p")
    #expect(!state.isDirty)

    // 6. Selection/file/channel/preset change discards dirty draft from previous file
    //    so subsequent blur cannot write File A's draft onto File B.
    state.draftText = "-999 p"
    #expect(state.isDirty)
    state.resetForContextChange(to: 12.5)
    #expect(state.draftText == "12.5")
    #expect(!state.isDirty)
    #expect(state.commitIfEdited(currentValue: 12.5) == nil)
}

@MainActor
@Test
func scaleFieldsAlignOnSingleHorizontalBaselineAcrossInspectorWidthsAndHistogramRendersCleanly() async throws {
    let iso = makeIsolatedM4bDefaults()
    defer { iso.cleanup() }
    let zMatrix = Matrix(
        width: 16,
        height: 16,
        values: (0..<256).map { Float($0 - 105) * 4e-12 }
    )
    let afmMatrix = Matrix(
        width: 16,
        height: 16,
        values: (0..<256).map { Float($0) * 0.1 - 15.0 }
    )
    let zFile = makeTestSXM(filename: "inspector_z.sxm")
    let afmFile = makeM4bFrequencyShiftSXM(filename: "inspector_afm.sxm")
    let reader = M4bStaticMatrixReader(matrices: [
        MatrixKey(channel: "Z", direction: .fwd): zMatrix,
        MatrixKey(channel: "OC_M1_Freq._Shift", direction: .fwd): afmMatrix,
    ])
    let coordinator = RenderCoordinator(matrixReader: reader, backend: M4bImmediateBackend())
    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    model.dataset.files = [zFile, afmFile]
    model.mode = .single
    model.actualInspectorVisible = true

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 760),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    defer {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    let scenarios: [(file: SXMMetadata, unit: String, bins: Int)] = [
        (zFile, "m", 256),
        (afmFile, "Hz", 1024),
    ]

    for scenario in scenarios {
        model.histogramBins = scenario.bins
        model.select(scenario.file)
        for _ in 0..<200 where model.selectedFile?.id != scenario.file.id || model.selectedStats == nil {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.selectedStats != nil)

        for width in [260.0, 300.0, 320.0] {
            let host = NSHostingView(rootView: InspectorView(model: model))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 760)
            window.setContentSize(NSSize(width: width, height: 760))
            window.contentView = host
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
            window.layoutIfNeeded()
            host.layoutSubtreeIfNeeded()

            let editableFields = collectTextFields(in: host)
                .filter(\.isEditable)
                .sorted { $0.convert($0.bounds, to: host).minX < $1.convert($1.bounds, to: host).minX }
            #expect(editableFields.count == 2)

            let minField = editableFields[0]
            let maxField = editableFields[1]
            let minRect = minField.convert(minField.bounds, to: host)
            let maxRect = maxField.convert(maxField.bounds, to: host)

            // Min and Max text fields must sit on the exact same horizontal row, height, and baseline.
            #expect(abs(minRect.minY - maxRect.minY) <= 0.5)
            #expect(abs(minRect.height - maxRect.height) <= 0.5)
            #expect(minRect.maxX < maxRect.minX)
            #expect(abs(minRect.width - maxRect.width) <= 6.0)
            #expect(minRect.minX >= 0 && maxRect.maxX <= width)

            let minBaselineY = minRect.minY + minField.baselineOffsetFromBottom
            let maxBaselineY = maxRect.minY + maxField.baselineOffsetFromBottom
            #expect(abs(minBaselineY - maxBaselineY) <= 0.5)

            if width == 320.0 {
                let scrollView = try #require(findFirstScrollView(in: host))
                let documentView = try #require(scrollView.documentView)
                #expect(documentView.frame.height <= scrollView.contentView.bounds.height + 1.0)
            }
        }

        let histogramHost = NSHostingView(
            rootView: HistogramView(model: model, isLogY: scenario.bins == 1024, channelUnit: scenario.unit)
        )
        histogramHost.frame = NSRect(x: 0, y: 0, width: 200, height: 112)
        window.contentView = histogramHost
        histogramHost.layoutSubtreeIfNeeded()
        if let rep = histogramHost.bitmapImageRepForCachingDisplay(in: histogramHost.bounds) {
            histogramHost.cacheDisplay(in: histogramHost.bounds, to: rep)
            #expect(rep.pixelsWide > 0 && rep.pixelsHigh > 0)
        }
    }
}

@MainActor
private func collectTextFields(in view: NSView) -> [NSTextField] {
    var result: [NSTextField] = []
    if let tf = view as? NSTextField {
        result.append(tf)
    }
    for sub in view.subviews {
        result.append(contentsOf: collectTextFields(in: sub))
    }
    return result
}

@MainActor
private func findFirstScrollView(in view: NSView) -> NSScrollView? {
    if let scrollView = view as? NSScrollView {
        return scrollView
    }
    for subview in view.subviews {
        if let found = findFirstScrollView(in: subview) {
            return found
        }
    }
    return nil
}
