import AppKit
import CoreGraphics
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private func makeNamedAppearance(_ name: NSAppearance.Name) throws -> NSAppearance {
    try #require(NSAppearance(appearanceNamed: name, bundle: nil))
}

private func expectHex(
    _ color: NSColor,
    equals expectedHex: UInt32,
    appearance: NSAppearance,
    tolerance: Double = 1.0 / 255.0
) throws {
    let components = try #require(
        AppTheme.sRGBComponents(of: color, appearance: appearance)
    )
    let expectedRed = Double((expectedHex >> 16) & 0xFF) / 255.0
    let expectedGreen = Double((expectedHex >> 8) & 0xFF) / 255.0
    let expectedBlue = Double(expectedHex & 0xFF) / 255.0

    #expect(abs(components.red - expectedRed) <= tolerance)
    #expect(abs(components.green - expectedGreen) <= tolerance)
    #expect(abs(components.blue - expectedBlue) <= tolerance)
}

private func makeMockCGImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(
        data: nil,
        width: max(1, width),
        height: max(1, height),
        bitsPerComponent: 8,
        bytesPerRow: max(1, width) * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return context.makeImage()!
}

private actor InMemorySampleReader: SXMMatrixReading {
    let matrix: Matrix

    init(matrix: Matrix) {
        self.matrix = matrix
    }

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        matrix
    }
}

private actor InMemorySampleBackend: RenderBackend {
    let delta: Float

    init(delta: Float = 0) {
        self.delta = delta
    }

    func process(_ matrix: Matrix, mode: ProcessingMode) async throws -> Matrix {
        Matrix(
            width: matrix.width,
            height: matrix.height,
            values: matrix.values.map { $0.isFinite ? $0 + delta : $0 }
        )
    }

    func statistics(_ matrix: Matrix) async throws -> MatrixStatistics? {
        let finite = matrix.values.filter(\.isFinite).map(Double.init)
        guard let minVal = finite.min(), let maxVal = finite.max() else { return nil }
        return MatrixStatistics(
            count: finite.count,
            min: minVal,
            max: maxVal,
            p1: minVal,
            p99: maxVal,
            mean: minVal,
            std: 0
        )
    }

    func histogram(
        _ matrix: Matrix,
        statistics: MatrixStatistics,
        bins: Int
    ) async throws -> HistogramDistribution {
        HistogramDistribution(
            bins: bins,
            counts: Array(repeating: 1, count: max(1, bins)),
            edges: [statistics.min, statistics.max]
        )
    }

    func image(_ matrix: Matrix, options: RenderOptions) async throws -> CGImage {
        makeMockCGImage(width: matrix.width, height: matrix.height)
    }
}

@Test
func dynamicColorTokensResolveAcrossAllFourAppearancesWithNeutralStageAndBoostedBorders() throws {
    let light = try makeNamedAppearance(.aqua)
    let dark = try makeNamedAppearance(.darkAqua)
    let hcLight = try makeNamedAppearance(.accessibilityHighContrastAqua)
    let hcDark = try makeNamedAppearance(.accessibilityHighContrastDarkAqua)

    // Stage is pure neutral gray (no blue tint) and unified across legacy wrappers.
    try expectHex(AppTheme.NS.bgStage, equals: 0xE9E9EA, appearance: light)
    try expectHex(AppTheme.NS.bgStage, equals: 0x161617, appearance: dark)
    try expectHex(AppTheme.NS.bgStage, equals: 0xE9E9EA, appearance: hcLight)
    try expectHex(AppTheme.NS.bgStage, equals: 0x161617, appearance: hcDark)

    let stageLight = try #require(AppTheme.sRGBComponents(of: NSColor(AppTheme.stage), appearance: light))
    let stageDark = try #require(AppTheme.sRGBComponents(of: NSColor(AppTheme.gridStage(for: .dark)), appearance: dark))
    #expect(abs(stageLight.blue - stageLight.red) <= 1.0 / 255.0)
    #expect(abs(stageDark.blue - stageDark.red) <= 1.0 / 255.0)

    // Card and raised surfaces.
    try expectHex(AppTheme.NS.bgCard, equals: 0xFFFFFF, appearance: light)
    try expectHex(AppTheme.NS.bgCard, equals: 0x222224, appearance: dark)
    try expectHex(AppTheme.NS.bgRaised, equals: 0xF6F6F7, appearance: light)
    try expectHex(AppTheme.NS.bgRaised, equals: 0x1C1C1E, appearance: dark)

    // Missing data checkerboard tiles are pure neutral grayscale (R == G == B) in all 4 appearances.
    for appearance in [light, dark, hcLight, hcDark] {
        let tileLight = try #require(
            AppTheme.sRGBComponents(of: AppTheme.NS.missingDataLightTile, appearance: appearance)
        )
        let tileDark = try #require(
            AppTheme.sRGBComponents(of: AppTheme.NS.missingDataDarkTile, appearance: appearance)
        )
        #expect(abs(tileLight.red - tileLight.green) < 1e-6)
        #expect(abs(tileLight.green - tileLight.blue) < 1e-6)
        #expect(abs(tileDark.red - tileDark.green) < 1e-6)
        #expect(abs(tileDark.green - tileDark.blue) < 1e-6)
        #expect(tileLight.red > tileDark.red)
    }

    // Borders boost contrast under High Contrast appearances.
    let subtleLightRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: light)
    )
    let subtleHCLightRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: hcLight)
    )
    #expect(subtleHCLightRatio > subtleLightRatio)

    let subtleDarkRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: dark)
    )
    let subtleHCDarkRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: hcDark)
    )
    #expect(subtleHCDarkRatio > subtleDarkRatio)

    let strongLightRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderStrong, over: AppTheme.NS.bgCard, appearance: light)
    )
    let strongHCLightRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderStrong, over: AppTheme.NS.bgCard, appearance: hcLight)
    )
    #expect(strongHCLightRatio > strongLightRatio)

    let strongDarkRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderStrong, over: AppTheme.NS.bgCard, appearance: dark)
    )
    let strongHCDarkRatio = try #require(
        AppTheme.contrastRatio(foreground: AppTheme.NS.borderStrong, over: AppTheme.NS.bgCard, appearance: hcDark)
    )
    #expect(strongHCDarkRatio > strongDarkRatio)

    // Selected surface resolves dynamically over Card and differs from Card in all appearances.
    for appearance in [light, dark, hcLight, hcDark] {
        let sel = try #require(AppTheme.sRGBComponents(of: AppTheme.NS.bgSelected, appearance: appearance))
        let card = try #require(AppTheme.sRGBComponents(of: AppTheme.NS.bgCard, appearance: appearance))
        #expect(sel.alpha == 1.0)
        #expect(abs(sel.red - card.red) > 0.005 || abs(sel.blue - card.blue) > 0.005)
    }

    // SwiftUI Environment resolution for MissingDataBackdrop helper covers all 4 combinations.
    #expect(AppTheme.appearanceName(for: .light, contrast: .standard) == .aqua)
    #expect(AppTheme.appearanceName(for: .dark, contrast: .standard) == .darkAqua)
    #expect(AppTheme.appearanceName(for: .light, contrast: .increased) == .accessibilityHighContrastAqua)
    #expect(AppTheme.appearanceName(for: .dark, contrast: .increased) == .accessibilityHighContrastDarkAqua)
}

@Test
func wcagAAContrastPassesForAllTextStatusPlotAndSpectrumTokensAcrossAppearances() throws {
    let appearances = [
        try makeNamedAppearance(.aqua),
        try makeNamedAppearance(.darkAqua),
        try makeNamedAppearance(.accessibilityHighContrastAqua),
        try makeNamedAppearance(.accessibilityHighContrastDarkAqua),
    ]

    for appearance in appearances {
        // Text tokens >= 4.5:1 on Card, Raised, and Selected surfaces.
        for textToken in [AppTheme.NS.textPrimary, AppTheme.NS.textSecondary, AppTheme.NS.textTertiary] {
            let onCard = try #require(
                AppTheme.contrastRatio(foreground: textToken, over: AppTheme.NS.bgCard, appearance: appearance)
            )
            let onRaised = try #require(
                AppTheme.contrastRatio(foreground: textToken, over: AppTheme.NS.bgRaised, appearance: appearance)
            )
            #expect(onCard >= 4.5)
            #expect(onRaised >= 4.5)
        }

        for selectedText in [AppTheme.NS.textPrimary, AppTheme.NS.textSecondary] {
            let onSelected = try #require(
                AppTheme.contrastRatio(foreground: selectedText, over: AppTheme.NS.bgSelected, appearance: appearance)
            )
            #expect(onSelected >= 4.5)
        }

        // Semantic status foreground/background pairs >= 4.5:1 over Card and Raised.
        let statusPairs: [(NSColor, NSColor)] = [
            (AppTheme.NS.statusOk, AppTheme.NS.statusOkBackground),
            (AppTheme.NS.statusWarn, AppTheme.NS.statusWarnBackground),
            (AppTheme.NS.statusError, AppTheme.NS.statusErrorBackground),
            (AppTheme.NS.statusInfo, AppTheme.NS.statusInfoBackground),
        ]
        for (fg, bg) in statusPairs {
            let overCard = try #require(
                AppTheme.contrastRatio(foreground: fg, over: bg, under: AppTheme.NS.bgCard, appearance: appearance)
            )
            let overRaised = try #require(
                AppTheme.contrastRatio(foreground: fg, over: bg, under: AppTheme.NS.bgRaised, appearance: appearance)
            )
            #expect(overCard >= 4.5)
            #expect(overRaised >= 4.5)
        }

        // Plot axis text >= 4.5:1; plot border & histogram graphics >= 3.0:1 against plot canvas.
        let axisRatio = try #require(
            AppTheme.contrastRatio(
                foreground: AppTheme.NS.plotAxisText,
                over: AppTheme.NS.plotCanvasBackground,
                appearance: appearance
            )
        )
        #expect(axisRatio >= 4.5)

        for graphic in [
            AppTheme.NS.plotBorder,
            AppTheme.NS.histogramBarStroke,
            AppTheme.NS.histogramHandleStroke,
        ] {
            let ratio = try #require(
                AppTheme.contrastRatio(
                    foreground: graphic,
                    over: AppTheme.NS.plotCanvasBackground,
                    appearance: appearance
                )
            )
            #expect(ratio >= 3.0)
        }
    }

    // Spectrum curve palettes >= 3.0:1 against light & dark canvases.
    let lightCanvas = SpectrumRGBColor(red: 0xFF, green: 0xFF, blue: 0xFF)
    let darkCanvas = SpectrumRGBColor(red: 0x16, green: 0x16, blue: 0x17)
    for styleIndex in 0..<7 {
        let style = SpectrumVisualStyle.resolve(index: styleIndex)
        #expect(style.color(forDarkCanvas: false).contrastRatio(against: lightCanvas) >= 3.0)
        #expect(style.color(forDarkCanvas: true).contrastRatio(against: darkCanvas) >= 3.0)
    }
}

@Test
func constrainedDesignScaleTokensAndMotionMatchDesignSpec() {
    #expect(AppTheme.Typography.plotAxisSize == 10)
    #expect(AppTheme.Typography.metaSize == 11)
    #expect(AppTheme.Typography.secondarySize == 12)
    #expect(AppTheme.Typography.bodySize == 13)
    #expect(AppTheme.Typography.sectionSize == 13)
    #expect(AppTheme.Typography.emptyTitleSize == 15)

    let spacings = [
        AppTheme.Spacing.xs,
        AppTheme.Spacing.sm,
        AppTheme.Spacing.md,
        AppTheme.Spacing.lg,
        AppTheme.Spacing.xl,
        AppTheme.Spacing.xxl,
    ]
    #expect(spacings == [4, 8, 12, 16, 24, 32])
    #expect(spacings.allSatisfy { Int($0).isMultiple(of: Int(AppTheme.Spacing.gridStep)) })

    let radii = [
        AppTheme.Radius.badge,
        AppTheme.Radius.control,
        AppTheme.Radius.card,
        AppTheme.Radius.modal,
    ]
    #expect(radii == [4, 6, 10, 14])

    #expect(AppTheme.Opacity.hoverTint > 0 && AppTheme.Opacity.hoverTint < 1)
    #expect(AppTheme.Opacity.stalePlaceholder > 0 && AppTheme.Opacity.stalePlaceholder < 1)

    #expect(BrowserMotion.feedback.duration == 0.12)
    #expect(BrowserMotion.navigation.duration == 0.18)
    #expect(BrowserMotion.disclosure.duration == 0.20)
    #expect(BrowserMotion.feedback.animation(reduceMotion: true) == nil)
    #expect(BrowserMotion.feedback.animation(reduceMotion: false) != nil)
    #expect(BrowserMotion.navigation.animation(reduceMotion: false) != nil)
}

@Test
func cardSummaryParsesOnlyBiasAndZControllerSetpointWithoutNormalizingRawHeader() {
    var largeDirtyHeader: [String: String] = [
        "BIAS": "-2.500E-1",
        "Z-CONTROLLER": "Name\ton\tSetpoint\tP-gain\nlog Current\t1\t3.000E-11 A\t5.0E-12 m",
        "": "empty key should never be normalized",
        ":   :": "whitespace key",
    ]
    for index in 0..<500 {
        largeDirtyHeader["UNRELATED_\(index)"] = "value_\(index)"
    }

    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let recorded = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 14, minute: 22))!
    let modified = calendar.date(from: DateComponents(year: 2026, month: 11, day: 28, hour: 9, minute: 5))!

    let metadata = SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/card-summary.sxm"),
        filename: "card-summary.sxm",
        header: largeDirtyHeader,
        recordedTime: recorded,
        modifiedTime: modified,
        pixels: (width: 256, height: 256),
        scanRange: (x: 20e-9, y: 20e-9),
        scanOffset: nil,
        scanAngle: nil,
        scanDir: "down",
        zControllerOn: true,
        channels: [
            SXMChannel(name: "Z", unit: "m", directions: [.fwd], kind: .topography),
        ],
        defaultChannel: "Z"
    )

    let summary = SXMCardSummary(metadata: metadata)
    #expect(summary.sampleBiasVolts == -0.25)
    #expect(summary.setpointValue == 30e-12)
    #expect(summary.setpointUnit == "A")
    #expect(summary.setpointRawText == "3.000E-11 A")
    #expect(summary.timestamp == recorded)
    #expect(summary.formattedBias == "-250 mV")
    #expect(summary.formattedSetpoint == "30 pA")
    #expect(summary.formattedBiasAndSetpoint == "-250 mV · 30 pA")

    let sameDayRef = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 18, minute: 0))!
    let sameYearRef = calendar.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 10, minute: 0))!
    let nextYearRef = calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 10, minute: 0))!
    #expect(summary.formattedTimestamp(relativeTo: sameDayRef, calendar: calendar) == "14:22")
    #expect(summary.formattedTimestamp(relativeTo: sameYearRef, calendar: calendar) == "11-29 14:22")
    #expect(summary.formattedTimestamp(relativeTo: nextYearRef, calendar: calendar) == "2026-11-29")

    // Wrapped colons and explicit Z-Controller>Setpoint fallback.
    let explicitMetadata = SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/card-summary-explicit.sxm"),
        filename: "card-summary-explicit.sxm",
        header: [
            ":BIAS:": "1.5",
            ":Z-Controller>Setpoint:": "1.2n",
            ":Z-Controller>Setpoint unit:": "A",
        ],
        recordedTime: nil,
        modifiedTime: .distantPast,
        pixels: (width: 128, height: 128),
        scanRange: nil,
        scanOffset: nil,
        scanAngle: nil,
        scanDir: nil,
        zControllerOn: nil,
        channels: [],
        defaultChannel: nil
    )
    let explicitSummary = SXMCardSummary(metadata: explicitMetadata)
    #expect(explicitSummary.sampleBiasVolts == 1.5)
    #expect(explicitSummary.formattedBias == "1.5 V")
    #expect(explicitSummary.setpointValue == 1.2e-9)
    #expect(explicitSummary.formattedSetpoint == "1.2 nA")
    #expect(explicitSummary.formattedTimestamp(relativeTo: sameDayRef, calendar: calendar) == "—")

    // Missing fields yield nil cleanly.
    let emptySummary = SXMCardSummary(metadata: makeTestSXM(filename: "empty.sxm"))
    #expect(emptySummary.sampleBiasVolts == nil)
    #expect(emptySummary.setpointValue == nil)
    #expect(emptySummary.formattedBias == nil)
    #expect(emptySummary.formattedSetpoint == nil)
    #expect(emptySummary.formattedBiasAndSetpoint == nil)
}

@MainActor
@Test
func renderCoordinatorProcessedSampleLooksUpCoordinatesAndGuardsBounds() async {
    let sourceMatrix = Matrix(
        width: 3,
        height: 2,
        values: [
            1.0, 2.0, 3.0,
            4.0, .nan, 6.0,
        ]
    )
    let coordinator = RenderCoordinator(
        matrixReader: InMemorySampleReader(matrix: sourceMatrix),
        backend: InMemorySampleBackend(delta: 10.0)
    )
    let file = makeTestSXM(filename: "sample-lookup.sxm")
    let config = SelectedRenderConfiguration(
        channel: "Z",
        direction: .fwd,
        processing: .planeLinear,
        palette: .duskViolet,
        invert: false,
        histogramBins: 32,
        scale: .automatic
    )

    var didRenderImage = false
    coordinator.onEvent = { event in
        if case .imageReady = event {
            didRenderImage = true
        }
    }

    let request = coordinator.render(file: file, configuration: config)
    let processedKey = request.processedKey

    // Not ready yet while processing task has not completed.
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: processedKey) == nil)

    for _ in 0..<200 where !didRenderImage {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    #expect(didRenderImage)

    // Exact row-major (x, y) lookup of processed values (+10 delta).
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: processedKey) == 11.0)
    #expect(coordinator.processedSample(atPixelX: 1, y: 0, for: processedKey) == 12.0)
    #expect(coordinator.processedSample(atPixelX: 2, y: 0, for: processedKey) == 13.0)
    #expect(coordinator.processedSample(atPixelX: 0, y: 1, for: processedKey) == 14.0)
    #expect(coordinator.processedSample(atPixelX: 2, y: 1, for: processedKey) == 16.0)

    let nanSample = coordinator.processedSample(atPixelX: 1, y: 1, for: processedKey)
    #expect(nanSample?.isNaN == true)

    // Bounds guards: 0..<width (0..<3), 0..<height (0..<2).
    #expect(coordinator.processedSample(atPixelX: -1, y: 0, for: processedKey) == nil)
    #expect(coordinator.processedSample(atPixelX: 0, y: -1, for: processedKey) == nil)
    #expect(coordinator.processedSample(atPixelX: 3, y: 0, for: processedKey) == nil)
    #expect(coordinator.processedSample(atPixelX: 0, y: 2, for: processedKey) == nil)
    #expect(coordinator.processedSample(atPixelX: 3, y: 2, for: processedKey) == nil)

    // Mismatched key guards.
    let otherDirectionKey = ProcessedRenderKey(
        datasetRevision: processedKey.datasetRevision,
        fileID: processedKey.fileID,
        configuration: ProcessedRenderConfiguration(
            channel: "Z",
            direction: .bwd,
            processing: .planeLinear
        )
    )
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: otherDirectionKey) == nil)

    coordinator.discardProcessedData()
    #expect(coordinator.processedSample(atPixelX: 0, y: 0, for: processedKey) == nil)
}

@MainActor
@Test
func paletteScopeAndPreviewDefaultsSyncMatchingChannelsAndPersistPreferences() throws {
    let suiteName = "WaveM4aPaletteTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(persistsLastFolder: false, userDefaults: defaults)
    #expect(model.paletteScope == .currentImage)
    #expect(model.afmPreviewPalette == .gray)
    #expect(model.showsScreenColorbar == false)
    #expect(model.showsHoverReadout == false)
    #expect(model.previewPalette(for: "Z") == .duskViolet)
    #expect(model.previewPalette(for: "OC_M1_Freq._Shift") == .gray)

    let stmFile = makeTestSXM(filename: "stm.sxm")
    let afmFile = SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-test/afm.sxm"),
        filename: "afm.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        pixels: (width: 112, height: 112),
        scanRange: (x: 4e-9, y: 4e-9),
        scanOffset: nil,
        scanAngle: nil,
        scanDir: "down",
        zControllerOn: false,
        channels: [
            SXMChannel(
                name: "OC_M1_Freq._Shift",
                unit: "Hz",
                directions: [.fwd, .bwd],
                kind: .afm
            ),
        ],
        defaultChannel: "OC_M1_Freq._Shift"
    )
    model.dataset.files = [stmFile, afmFile]
    model.select(stmFile)

    let initialToken = model.thumbnails.invalidationToken(for: stmFile.id)

    // Applying a palette under `.currentImage` updates only selectedPalette without invalidating grid thumbnails.
    model.applyPalette(.ember, scope: .currentImage)
    #expect(model.paletteScope == .currentImage)
    #expect(model.selectedPalette == .ember)
    #expect(model.stmPreviewPalette == .duskViolet)
    #expect(model.afmPreviewPalette == .gray)
    #expect(model.thumbnails.invalidationToken(for: stmFile.id) == initialToken)

    // Switching scope to `.allSimilarChannels` syncs `stmPreviewPalette` to `selectedPalette` and invalidates thumbnails.
    model.setPaletteScope(.allSimilarChannels)
    #expect(model.paletteScope == .allSimilarChannels)
    #expect(model.stmPreviewPalette == .ember)
    #expect(model.previewPalette(for: "Z") == .ember)
    #expect(model.afmPreviewPalette == .gray)
    let afterSTMToken = model.thumbnails.invalidationToken(for: stmFile.id)
    #expect(afterSTMToken != initialToken)

    // Applying palette on an AFM channel with `.allSimilarChannels` updates `afmPreviewPalette` only.
    model.select(afmFile)
    #expect(model.selectedChannel == "OC_M1_Freq._Shift")
    model.applyPalette(.coolwarm, scope: .allSimilarChannels)
    #expect(model.selectedPalette == .coolwarm)
    #expect(model.afmPreviewPalette == .coolwarm)
    #expect(model.previewPalette(for: "OC_M1_Freq._Shift") == .coolwarm)
    #expect(model.stmPreviewPalette == .ember)
    #expect(model.thumbnails.invalidationToken(for: afmFile.id) != afterSTMToken)

    // Toggles and preferences reload cleanly from UserDefaults.
    model.showsScreenColorbar = true
    model.showsHoverReadout = true
    let reloaded = AppModel(persistsLastFolder: false, userDefaults: defaults)
    #expect(reloaded.paletteScope == .allSimilarChannels)
    #expect(reloaded.stmPreviewPalette == .ember)
    #expect(reloaded.afmPreviewPalette == .coolwarm)
    #expect(reloaded.showsScreenColorbar == true)
    #expect(reloaded.showsHoverReadout == true)
}

@MainActor
@Test
func viewerCursorAnchoredZoomAndFitActualSizeTogglePreserveAnchorAndMode() async throws {
    let sourceMatrix = Matrix(
        width: 200,
        height: 100,
        values: Array(repeating: 1.0, count: 20_000)
    )
    let coordinator = RenderCoordinator(
        matrixReader: InMemorySampleReader(matrix: sourceMatrix),
        backend: InMemorySampleBackend()
    )
    let suiteName = "WaveM4aZoomTests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: defaults
    )
    let file = makeTestSXM(filename: "zoom-anchor.sxm")
    model.dataset.files = [file]
    model.select(file)
    model.setMode(.single)

    for _ in 0..<200 where model.selectedImage == nil {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    #expect(model.selectedImage != nil)

    model.reconcileViewerGeometry(
        imageSize: CGSize(width: 200, height: 100),
        viewportSize: CGSize(width: 400, height: 200)
    )
    #expect(model.viewerTransform.mode == .fit)
    #expect(abs(model.viewerTransform.scale - 2.0) < 1e-6)

    // Toggling from `.fit` switches to 100% (`.custom` at scale 1.0).
    let anchor = ViewerPoint(x: 120, y: 70)
    model.toggleViewerFitOrActualSize(around: anchor)
    #expect(model.viewerTransform.mode == .custom)
    #expect(abs(model.viewerTransform.scale - 1.0) < 1e-6)

    // Zooming in by 2x around an off-center anchor keeps the underlying image point pinned under the cursor.
    model.zoomViewer(by: 2.0, around: anchor)
    let zoomedImagePoint = try #require(model.viewerTransform.imagePoint(at: anchor))
    model.zoomViewer(by: 2.0, around: anchor)
    let furtherZoomedImagePoint = try #require(model.viewerTransform.imagePoint(at: anchor))
    #expect(abs(model.viewerTransform.scale - 4.0) < 1e-6)
    #expect(abs(zoomedImagePoint.x - furtherZoomedImagePoint.x) < 1e-6)
    #expect(abs(zoomedImagePoint.y - furtherZoomedImagePoint.y) < 1e-6)

    // Toggling again from `.custom` returns to `.fit`.
    model.toggleViewerFitOrActualSize(around: anchor)
    #expect(model.viewerTransform.mode == .fit)
    #expect(abs(model.viewerTransform.scale - 2.0) < 1e-6)
}
