import AppKit
import CoreGraphics
import Foundation
@testable import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private struct StaticM5Bookmarker: FolderBookmarking {
    func createBookmark(for folderURL: URL) throws -> Data? { nil }
    func resolveBookmark(_ bookmarkData: Data?) throws -> FolderBookmarkResolution? { nil }
}

private final class M5InMemoryLegacyDefaults: LegacyTagDefaultsAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [LegacyTagDefaultsEntry]
    private var completed: Bool

    init(entries: [LegacyTagDefaultsEntry] = [], completed: Bool = true) {
        self.entries = entries
        self.completed = completed
    }

    func migrationCompleted(forKey key: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return completed
    }

    func legacyTagSnapshot(keyPrefix: String) throws -> LegacyTagDefaultsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return LegacyTagDefaultsSnapshot(entries: entries.filter { $0.key.hasPrefix(keyPrefix) })
    }

    func setMigrationCompleted(_ completed: Bool, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        self.completed = completed
    }
}

private func makeM5TempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("WaveM5UITests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeIsolatedM5Defaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM5UITests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

@MainActor
private func waitUntilM5(
    maxIterations: Int = 400,
    condition: @MainActor () -> Bool
) async {
    for _ in 0..<maxIterations {
        if condition() {
            return
        }
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private func resolveM5ExamplesDirectory(filePath: String = #filePath) -> URL? {
    let fm = FileManager.default
    if let override = ProcessInfo.processInfo.environment["SXM_BROWSER_EXAMPLES_DIR"],
       !override.isEmpty {
        let candidate = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        let graph = candidate.appendingPathComponent("example-graph", isDirectory: true)
        if fm.fileExists(atPath: graph.path) {
            return candidate
        }
    }

    var cursor = URL(fileURLWithPath: filePath).deletingLastPathComponent()
    while cursor.path != "/" {
        let direct = cursor.appendingPathComponent("examples", isDirectory: true)
        let directGraph = direct.appendingPathComponent("example-graph", isDirectory: true)
        var isGraphDir: ObjCBool = false
        if fm.fileExists(atPath: directGraph.path, isDirectory: &isGraphDir), isGraphDir.boolValue {
            return direct
        }

        let dotGit = cursor.appendingPathComponent(".git", isDirectory: false)
        var isDotGitDir: ObjCBool = false
        if fm.fileExists(atPath: dotGit.path, isDirectory: &isDotGitDir),
           !isDotGitDir.boolValue,
           let pointer = try? String(contentsOf: dotGit, encoding: .utf8) {
            for line in pointer.split(whereSeparator: \.isNewline) {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("gitdir:") else { continue }
                let rawTarget = trimmed.dropFirst("gitdir:".count)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let gitDir = rawTarget.hasPrefix("/")
                    ? URL(fileURLWithPath: rawTarget, isDirectory: true).standardizedFileURL
                    : cursor.appendingPathComponent(rawTarget, isDirectory: true).standardizedFileURL
                if let range = gitDir.path.range(of: "/.git/worktrees/") {
                    let mainRoot = URL(fileURLWithPath: String(gitDir.path[..<range.lowerBound]), isDirectory: true)
                    let mainExamples = mainRoot.appendingPathComponent("examples", isDirectory: true)
                    let mainGraph = mainExamples.appendingPathComponent("example-graph", isDirectory: true)
                    if fm.fileExists(atPath: mainGraph.path, isDirectory: &isGraphDir), isGraphDir.boolValue {
                        return mainExamples
                    }
                }
            }
        }

        let parent = cursor.deletingLastPathComponent()
        if parent.path == cursor.path { break }
        cursor = parent
    }
    return nil
}

private func writeM5TestSXM(to url: URL, modifiedDate: Date = Date()) throws {
    let header = """
    :NANONIS_VERSION:
    2
    :SCANIT_TYPE:
    FLOAT MSBFIRST
    :SCAN_DIR:
    down
    :SCAN_PIXELS:
    2 2
    :SCAN_RANGE:
    1.0E-8 1.0E-8
    :SCAN_OFFSET:
    0.0 0.0
    :SCAN_ANGLE:
    0.0
    :DATA_INFO:
    Channel\tName\tUnit\tDirection
    0\tZ\tm\tforward
    :SCANIT_END:

    """
    var data = Data(header.utf8)
    data.append(contentsOf: [0x1a, 0x04])
    for sample: Float in [1.0, 2.0, 3.0, 4.0] {
        let bits = sample.bitPattern
        data.append(UInt8((bits >> 24) & 0xff))
        data.append(UInt8((bits >> 16) & 0xff))
        data.append(UInt8((bits >> 8) & 0xff))
        data.append(UInt8(bits & 0xff))
    }
    try data.write(to: url)
    try FileManager.default.setAttributes([.modificationDate: modifiedDate], ofItemAtPath: url.path)
}

// MARK: - Real examples/ Golden Fixtures (AppModel + Pipeline + Bounds + Associations)

@MainActor
@Test
func realExamplesGraphLoadsEndToEndThroughAppModelWithBoundsAssociationsAndCurvePipeline() async throws {
    guard let examplesDir = resolveM5ExamplesDirectory() else {
        print("GoldenExamples UI skipped: examples/ absent on disk.")
        return
    }
    let graphDir = examplesDir.appendingPathComponent("example-graph", isDirectory: true)
    print("GoldenExamples UI running against \(graphDir.path)")

    let tempDir = try makeM5TempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let iso = makeIsolatedM5Defaults()
    defer { iso.cleanup() }

    let store = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("metadata-v1.json"))
    let services = SharedAppServices(metadataStore: store)
    let model = AppModel(
        services: services,
        legacyTagMigrator: LegacyTagMigrator(metadataStore: store, defaults: M5InMemoryLegacyDefaults()),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    defer { model.tearDownWindowResources() }

    model.openFolder(graphDir)
    await waitUntilM5 { model.datasetLoadState == .ready && model.activeDatasetSession != nil }

    #expect(model.datasetLoadState == .ready)
    #expect(model.scanIssues.isEmpty)
    #expect(model.files.count == 6)
    #expect(model.spectra.count == 18)
    // C-09: initial open reads .dat headers only.
    #expect(model.spectra.allSatisfy { !$0.curve.isDataLoaded })
    #expect(model.unassociatedSpectrumIDs.isEmpty)

    let expectedAssociationCounts: [String: Int] = [
        "Au1110145.sxm": 5,
        "Au1110191.sxm": 3,
        "Au1110363.sxm": 2,
        "Au1110365.sxm": 2,
        "Au1110410.sxm": 3,
        "Au1110419.sxm": 3,
    ]
    for (filename, expectedCount) in expectedAssociationCounts {
        let sxm = try #require(model.files.first { $0.filename == filename })
        let associated = model.spectra(for: sxm)
        #expect(associated.count == expectedCount)
    }

    // Verify real FrequencyShift bounds loading on AFM sample Au1110145.sxm and Single mode rendering.
    let afmSample = try #require(model.files.first { $0.filename == "Au1110145.sxm" })
    let stmSample = try #require(model.files.first { $0.filename == "Au1110365.sxm" })

    model.select(afmSample, trigger: .programmatic)
    model.setMode(.single)
    await waitUntilM5 {
        model.selectedRenderState == .ready(fileID: afmSample.id) && model.selectedImage != nil
    }
    #expect(model.selectedChannel == "OC_M1_Freq._Shift")
    #expect(model.selectedPalette == .gray)
    #expect(model.selectedImage?.size == NSSize(width: 112, height: 112))

    let fwdBoundsKey = try #require(
        model.frequencyShiftBoundsKey(for: afmSample, channel: "OC_M1_Freq._Shift", direction: .fwd)
    )
    let fwdBounds = try #require(await model.loadFrequencyShiftBounds(for: afmSample, key: fwdBoundsKey))
    #expect(fwdBounds.min.isFinite && fwdBounds.max.isFinite && fwdBounds.min < fwdBounds.max)

    // Verify STM 512x512 sample renders default Z channel with planeLinear + duskViolet.
    model.select(stmSample, trigger: .programmatic)
    await waitUntilM5 {
        model.selectedRenderState == .ready(fileID: stmSample.id) && model.selectedImage != nil
    }
    #expect(model.selectedChannel == "Z")
    #expect(model.selectedProcessing == .planeLinear)
    #expect(model.selectedPalette == .duskViolet)
    #expect(model.selectedImage?.size == NSSize(width: 512, height: 512))

    // Verify SpectroscopyCurvePipeline hydrates real .dat groups on demand and yields plottable series.
    let afmGroup = try #require(model.spectrumGroups(for: afmSample).first)
    let stmGroup = try #require(model.spectrumGroups(for: stmSample).first)
    await model.ensureCurvesLoaded(for: afmGroup)
    await model.ensureCurvesLoaded(for: stmGroup)

    let resolvedAFMGroup = model.resolvedSpectroscopyGroup(afmGroup)
    #expect(resolvedAFMGroup.spectra.count == 5)
    #expect(resolvedAFMGroup.spectra.allSatisfy { $0.curve.isDataLoaded })
    for spec in resolvedAFMGroup.spectra {
        let hydrated = try #require(model.curvePipeline.cachedCurve(for: spec))
        #expect(hydrated.isDataLoaded)
        let series = try #require(
            resolvedAFMGroup.columnSeries(
                for: spec,
                xColumn: resolvedAFMGroup.xLabel,
                yColumn: resolvedAFMGroup.yLabel
            )
        )
        #expect(series.x.count >= 2 && series.y.count == series.x.count)
        let path = SpectroscopyPlotView.curvePath(
            series: series,
            plot: CGRect(x: 0, y: 0, width: 240, height: 180),
            ranges: SpectroscopyPlotView.dataRanges(
                for: resolvedAFMGroup.spectra,
                in: resolvedAFMGroup,
                xColumn: resolvedAFMGroup.xLabel,
                yColumn: resolvedAFMGroup.yLabel
            )
        )
        #expect(!path.isEmpty)
    }

    let resolvedSTMGroup = model.resolvedSpectroscopyGroup(stmGroup)
    #expect(resolvedSTMGroup.spectra.count == 2)
    #expect(resolvedSTMGroup.spectra.allSatisfy { $0.curve.isDataLoaded })
}

// MARK: - Dark-to-Light SpectroscopyPlotView Curve Discontinuity on Intermediate NaN Samples

@MainActor
@Test
func spectroscopyPlotViewDarkToLightTransitionBreaksCurvesOnIntermediateNaNInBothStandardAndDecimatedPaths() throws {
    let sxm = makeTestSXM(filename: "nan_gap.sxm")
    let spectrumID = UUID()
    let columns = ["Bias (V)", "Current (A)", "Aux (V)"]
    let xValues = [0.0, 1.0, 2.0, 3.0, 4.0, 5.0]
    let primaryY = [0.0, 1.0, 2.0, 3.0, 4.0, 5.0]
    let auxY = [0.0, 1.0, Double.nan, 3.0, Double.infinity, 5.0]

    let curve = SpectroscopyCurve(
        id: spectrumID,
        filename: "nan_gap.dat",
        modifiedTime: .distantPast,
        columns: columns,
        valuesByColumn: [
            "Bias (V)": xValues,
            "Current (A)": primaryY,
            "Aux (V)": auxY,
        ],
        x: xValues,
        y: primaryY,
        isDataLoaded: true
    )
    let spectrum = SpectroscopyFile(
        id: spectrumID,
        path: URL(fileURLWithPath: "/tmp/m5-spec/nan_gap.dat"),
        filename: "nan_gap.dat",
        kind: .bias,
        experiment: "Bias Spectroscopy",
        modifiedTime: .distantPast,
        savedTime: nil,
        position: (0, 0),
        xLabel: "Bias (V)",
        yLabel: "Current (A)",
        colorIndex: 1, // index 1 switches both curve color (#E69F00 -> #C24F00) and badge ink (.black -> .white)
        curve: curve
    )
    let group = try #require(SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [spectrum]).first)

    // 1. Standard non-decimated curvePath breaks into 3 subpaths across NaN and Infinity.
    let auxSeries = try #require(group.columnSeries(for: spectrum, xColumn: "Bias (V)", yColumn: "Aux (V)"))
    let ranges = SpectroscopyPlotView.dataRanges(
        for: [spectrum],
        in: group,
        xColumn: "Bias (V)",
        yColumn: "Aux (V)"
    )
    #expect(ranges.xMin == 0 && ranges.xMax == 5)
    #expect(ranges.yMin <= 0 && ranges.yMax >= 5)

    let standardPath = SpectroscopyPlotView.curvePath(
        series: auxSeries,
        plot: CGRect(x: 0, y: 0, width: 200, height: 100),
        ranges: ranges,
        liveResizing: false
    )
    var moveCount = 0
    var lineCount = 0
    standardPath.forEach { element in
        switch element {
        case .move:
            moveCount += 1
        case .line:
            lineCount += 1
        default:
            break
        }
    }
    // Segments: (0,0)->(1,1), isolated (3,3), isolated (5,5) => 3 moves, 1 line.
    #expect(moveCount == 3)
    #expect(lineCount == 1)

    // 2. Decimated liveResizing path also breaks when intermediate decimation buckets are all-NaN.
    let sampleCount = 1_000
    let denseX = (0..<sampleCount).map(Double.init)
    let denseY = (0..<sampleCount).map { idx -> Double in
        (400..<600).contains(idx) ? .nan : Double(idx)
    }
    let decimatedPath = SpectroscopyPlotView.curvePath(
        series: (x: denseX, y: denseY),
        plot: CGRect(x: 0, y: 0, width: 200, height: 100),
        ranges: (xMin: 0, xMax: 999, yMin: 0, yMax: 999),
        liveResizing: true
    )
    var decimatedMoves = 0
    decimatedPath.forEach { element in
        if case .move = element { decimatedMoves += 1 }
    }
    #expect(decimatedMoves == 2)

    // 3. Dark -> Light SpectroscopyPlotView hosting & color resolution transition.
    let style = spectrumVisualStyle(for: spectrum)
    #expect(spectrumColor(style, for: .dark) != spectrumColor(style, for: .light))
    #expect(spectrumContrastForeground(style, for: .dark) == .black)
    #expect(spectrumContrastForeground(style, for: .light) == .white)

    let host = NSHostingView(
        rootView: SpectroscopyPlotView(
            group: group,
            spectra: [spectrum],
            xColumn: "Bias (V)",
            yColumn: "Aux (V)"
        )
    )
    host.frame = NSRect(x: 0, y: 0, width: 320, height: 220)
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 320, height: 220),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.contentView = host
    defer {
        window.contentView = nil
        window.orderOut(nil)
        window.close()
    }

    window.appearance = NSAppearance(named: .darkAqua)
    host.appearance = NSAppearance(named: .darkAqua)
    host.layoutSubtreeIfNeeded()

    window.appearance = NSAppearance(named: .aqua)
    host.appearance = NSAppearance(named: .aqua)
    host.layoutSubtreeIfNeeded()
}

// MARK: - WCAG 2.1 Triple-Appearance Contrast Check

@Test
func wcagTripleAppearanceContrastPassesTextBadgesCurvesAndStatusControls() throws {
    let light = try #require(NSAppearance(appearanceNamed: .aqua, bundle: nil))
    let dark = try #require(NSAppearance(appearanceNamed: .darkAqua, bundle: nil))
    let hcLight = try #require(NSAppearance(appearanceNamed: .accessibilityHighContrastAqua, bundle: nil))
    let hcDark = try #require(NSAppearance(appearanceNamed: .accessibilityHighContrastDarkAqua, bundle: nil))

    let appearances: [(appearance: NSAppearance, isDark: Bool)] = [
        (light, false),
        (dark, true),
        (hcLight, false),
        (hcDark, true),
    ]

    for (appearance, isDark) in appearances {
        // Primary & secondary text tokens >= 4.5:1 across all surfaces including bgStage.
        for textToken in [AppTheme.NS.textPrimary, AppTheme.NS.textSecondary] {
            for surface in [AppTheme.NS.bgStage, AppTheme.NS.bgCard, AppTheme.NS.bgRaised, AppTheme.NS.bgSelected] {
                let ratio = try #require(
                    AppTheme.contrastRatio(foreground: textToken, over: surface, appearance: appearance)
                )
                #expect(ratio >= 4.5)
            }
        }

        // Status text >= 4.5:1 over status background composited on bgStage / bgCard / bgRaised.
        let statusPairs: [(NSColor, NSColor)] = [
            (AppTheme.NS.statusOk, AppTheme.NS.statusOkBackground),
            (AppTheme.NS.statusWarn, AppTheme.NS.statusWarnBackground),
            (AppTheme.NS.statusError, AppTheme.NS.statusErrorBackground),
            (AppTheme.NS.statusInfo, AppTheme.NS.statusInfoBackground),
        ]
        for (fg, bg) in statusPairs {
            for backdrop in [AppTheme.NS.bgStage, AppTheme.NS.bgCard, AppTheme.NS.bgRaised] {
                let ratio = try #require(
                    AppTheme.contrastRatio(foreground: fg, over: bg, under: backdrop, appearance: appearance)
                )
                #expect(ratio >= 4.5)
            }
            // Status border/control icon >= 3.0:1 over card and raised surfaces.
            for surface in [AppTheme.NS.bgCard, AppTheme.NS.bgRaised] {
                let iconRatio = try #require(
                    AppTheme.contrastRatio(foreground: fg, over: surface, appearance: appearance)
                )
                #expect(iconRatio >= 3.0)
            }
        }

        // Control & plot borders >= 3.0:1 over card/raised/plotCanvas surfaces.
        for surface in [AppTheme.NS.bgCard, AppTheme.NS.bgRaised] {
            let borderRatio = try #require(
                AppTheme.contrastRatio(foreground: AppTheme.NS.borderStrong, over: surface, appearance: appearance)
            )
            #expect(borderRatio >= 3.0)
        }

        // SpectrumVisualStyle curve palettes >= 3.0:1 against resolved plotCanvasBackground & bgStage.
        let plotCanvas = try #require(
            AppTheme.sRGBComponents(of: AppTheme.NS.plotCanvasBackground, appearance: appearance)
        )
        let stage = try #require(
            AppTheme.sRGBComponents(of: AppTheme.NS.bgStage, appearance: appearance)
        )
        for styleIndex in 0..<7 {
            let style = SpectrumVisualStyle.resolve(index: styleIndex)
            let curveRGB = style.color(forDarkCanvas: isDark)

            let onPlot = SpectrumRGBColor.contrastRatio(
                red1: curveRGB.normalizedRed,
                green1: curveRGB.normalizedGreen,
                blue1: curveRGB.normalizedBlue,
                red2: plotCanvas.red,
                green2: plotCanvas.green,
                blue2: plotCanvas.blue
            )
            let onStage = SpectrumRGBColor.contrastRatio(
                red1: curveRGB.normalizedRed,
                green1: curveRGB.normalizedGreen,
                blue1: curveRGB.normalizedBlue,
                red2: stage.red,
                green2: stage.green,
                blue2: stage.blue
            )
            #expect(onPlot >= 3.0)
            #expect(onStage >= 3.0)

            // Spectroscopy badge digits chosen by spectrumContrastForeground must achieve >= 4.5:1.
            let fgColor = spectrumContrastForeground(style, for: isDark ? .dark : .light)
            let fgLum = fgColor == .white ? 1.0 : 0.0
            let badgeRatio = SpectrumRGBColor.contrastRatio(
                red1: fgLum,
                green1: fgLum,
                blue1: fgLum,
                red2: curveRGB.normalizedRed,
                green2: curveRGB.normalizedGreen,
                blue2: curveRGB.normalizedBlue
            )
            #expect(badgeRatio >= 4.5)
        }
    }

    // High Contrast strictly boosts subtle and strong borders over standard Light & Dark.
    #expect(
        try #require(AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: hcLight))
            > #require(AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: light))
    )
    #expect(
        try #require(AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: hcDark))
            > #require(AppTheme.contrastRatio(foreground: AppTheme.NS.borderSubtle, over: AppTheme.NS.bgCard, appearance: dark))
    )
}

// MARK: - End-to-End C-01 / C-02 / S-05 / X-03 AppModel Regression Verification

@MainActor
@Test
func endToEndAppModelC01C02S05AndX03SlotNineWorkTogetherCleanly() async throws {
    let tempDir = try makeM5TempDirectory()
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let datasetA = tempDir.appendingPathComponent("datasetA", isDirectory: true)
    let datasetB = tempDir.appendingPathComponent("datasetB", isDirectory: true)
    try FileManager.default.createDirectory(at: datasetA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: datasetB, withIntermediateDirectories: true)

    let sxmAURL = datasetA.appendingPathComponent("a_01.sxm")
    let sxmBURL = datasetB.appendingPathComponent("b_01.sxm")
    try writeM5TestSXM(to: sxmAURL)
    try writeM5TestSXM(to: sxmBURL)

    // 1. C-01 end-to-end: partial legacy migration -> delete migrated tag via sheet -> reopen -> no resurrection.
    let c01StoreURL = tempDir.appendingPathComponent("c01-metadata-v1.json")
    let c01Store = DatasetMetadataStore(fileURL: c01StoreURL)
    let legacyKey = LegacyTagMigrator.legacyKeyPrefix
        + Data(datasetA.standardizedFileURL.path.utf8).base64EncodedString()
    let legacyPayload = try JSONSerialization.data(
        withJSONObject: [
            "tagNames": ["LegacyKeep"],
            "taggedFilePathsByTag": ["LegacyKeep": [sxmAURL.path]],
            "expandedTagNames": [],
        ]
    )
    let badLegacyEntry = LegacyTagDefaultsEntry(
        key: LegacyTagMigrator.legacyKeyPrefix + "%%%",
        data: Data()
    )
    let legacyDefaults = M5InMemoryLegacyDefaults(
        entries: [
            LegacyTagDefaultsEntry(key: legacyKey, data: legacyPayload),
            badLegacyEntry,
        ],
        completed: false
    )

    let iso1 = makeIsolatedM5Defaults()
    defer { iso1.cleanup() }
    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    defer {
        window.orderOut(nil)
        window.close()
    }

    let c01Model1 = AppModel(
        services: SharedAppServices(metadataStore: c01Store),
        legacyTagMigrator: LegacyTagMigrator(metadataStore: c01Store, defaults: legacyDefaults),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso1.defaults
    )
    c01Model1.bindHostWindow(window)
    c01Model1.openFolder(datasetA)
    await waitUntilM5 { c01Model1.datasetLoadState == .ready }
    #expect(c01Model1.tags.map(\.name) == ["LegacyKeep"])
    #expect(try legacyDefaults.migrationCompleted(forKey: LegacyTagMigrator.completionKey))

    let migratedTagID = try #require(c01Model1.tags.first?.id)
    c01Model1.tagAndDeletion.deleteTag(id: migratedTagID)
    await waitUntilM5 { window.attachedSheet != nil }
    if let sheet = window.attachedSheet {
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
    }
    await waitUntilM5 { !c01Model1.isMetadataBusy && c01Model1.tags.isEmpty }
    #expect(c01Model1.tags.isEmpty)
    c01Model1.tearDownWindowResources()

    let iso2 = makeIsolatedM5Defaults()
    defer { iso2.cleanup() }
    let c01Model2 = AppModel(
        services: SharedAppServices(metadataStore: DatasetMetadataStore(fileURL: c01StoreURL)),
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: DatasetMetadataStore(fileURL: c01StoreURL),
            defaults: legacyDefaults
        ),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso2.defaults
    )
    c01Model2.openFolder(datasetA)
    await waitUntilM5 { c01Model2.datasetLoadState == .ready }
    #expect(c01Model2.tags.isEmpty)
    c01Model2.tearDownWindowResources()

    // 2. C-02 end-to-end: salvage partially corrupt store + reset truncated JSON, then unlock tag writes!
    let c02StoreURL = tempDir.appendingPathComponent("c02-metadata-v1.json")
    let validDatasetID = UUID()
    let partialJSON = """
    {
      "schemaVersion": 1,
      "datasets": [
        {
          "id": "\(validDatasetID.uuidString)",
          "lastKnownPath": "\(datasetA.standardizedFileURL.path)",
          "updatedAt": 1700000000000,
          "tags": []
        },
        {
          "id": "invalid-uuid",
          "lastKnownPath": "/tmp/bad"
        }
      ]
    }
    """
    try Data(partialJSON.utf8).write(to: c02StoreURL)
    let c02Store = DatasetMetadataStore(fileURL: c02StoreURL)
    let c02Model = AppModel(
        services: SharedAppServices(metadataStore: c02Store),
        legacyTagMigrator: LegacyTagMigrator(metadataStore: c02Store, defaults: M5InMemoryLegacyDefaults()),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso1.defaults
    )
    c02Model.openFolder(datasetA)
    await waitUntilM5 { c02Model.datasetLoadState == .ready }
    #expect(c02Model.noticePresentation.banner?.actions.contains(.revealCorruptBackup) == true)
    #expect(c02Model.dataset.corruptMetadataBackupURL != nil)

    // Subsequent tag writes succeed after salvage!
    let sxmA = try #require(c02Model.files.first)
    c02Model.tagAndDeletion.createTag(named: "PostSalvage", adding: [sxmA])
    await waitUntilM5 { !c02Model.isMetadataBusy && c02Model.tags.map(\.name) == ["PostSalvage"] }
    #expect(c02Model.tags.map(\.name) == ["PostSalvage"])

    // Corrupt syntax on disk, reopen -> reset backup unlocks subsequent writes + X-03 Option+1..9 slots!
    try Data("{corrupt-syntax".utf8).write(to: c02StoreURL)
    let c02ResetModel = AppModel(
        services: SharedAppServices(metadataStore: DatasetMetadataStore(fileURL: c02StoreURL)),
        legacyTagMigrator: LegacyTagMigrator(
            metadataStore: DatasetMetadataStore(fileURL: c02StoreURL),
            defaults: M5InMemoryLegacyDefaults()
        ),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso1.defaults
    )
    c02ResetModel.openFolder(datasetA)
    await waitUntilM5 { c02ResetModel.datasetLoadState == .ready }
    #expect(c02ResetModel.noticePresentation.banner?.actions.contains(.revealCorruptBackup) == true)

    let resetSXM = try #require(c02ResetModel.files.first)
    for slot in 1...9 {
        c02ResetModel.tagAndDeletion.createTag(named: "Slot\(slot)", adding: [])
        await waitUntilM5 { !c02ResetModel.isMetadataBusy && c02ResetModel.tags.count == slot }
    }
    c02ResetModel.select(resetSXM, trigger: .programmatic)
    c02ResetModel.toggleTagFromCommand(atSlot: 8) // Option+9
    await waitUntilM5 { !c02ResetModel.isMetadataBusy && c02ResetModel.tags[8].sxmPaths.count == 1 }
    #expect(c02ResetModel.tags[8].sxmPaths.map(\.rawValue) == ["a_01.sxm"])
    c02ResetModel.toggleTagFromCommand(atSlot: 8)
    await waitUntilM5 { !c02ResetModel.isMetadataBusy && c02ResetModel.tags[8].sxmPaths.isEmpty }
    #expect(c02ResetModel.tags[8].sxmPaths.isEmpty)
    c02ResetModel.tearDownWindowResources()

    // 3. S-05 dual independent AppModels sharing SharedAppServices (metadataStore + matrixCache).
    let sharedStore = DatasetMetadataStore(fileURL: tempDir.appendingPathComponent("s05-metadata-v1.json"))
    let sharedServices = SharedAppServices(matrixCacheByteLimit: 1024 * 1024, metadataStore: sharedStore)
    let modelW1 = AppModel(
        services: sharedServices,
        legacyTagMigrator: LegacyTagMigrator(metadataStore: sharedStore, defaults: M5InMemoryLegacyDefaults()),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso1.defaults
    )
    let modelW2 = AppModel(
        services: sharedServices,
        legacyTagMigrator: LegacyTagMigrator(metadataStore: sharedStore, defaults: M5InMemoryLegacyDefaults()),
        folderBookmarker: StaticM5Bookmarker(),
        persistsLastFolder: false,
        userDefaults: iso2.defaults
    )
    defer {
        modelW1.tearDownWindowResources()
        modelW2.tearDownWindowResources()
    }
    #expect(modelW1.viewer.renderCoordinator.matrixCache === modelW2.viewer.renderCoordinator.matrixCache)

    modelW1.openFolder(datasetA)
    modelW2.openFolder(datasetB)
    await waitUntilM5 { modelW1.datasetLoadState == .ready && modelW2.datasetLoadState == .ready }

    modelW1.setMode(.single)
    await waitUntilM5 { modelW1.selectedImage != nil }
    #expect(modelW2.mode == .grid)
    #expect(modelW2.selectedImage == nil)
    #expect(await sharedServices.matrixCache.cachedCount >= 1)

    modelW1.tagAndDeletion.createTag(named: "WindowOneOnly", adding: [])
    await waitUntilM5 { !modelW1.isMetadataBusy && modelW1.tags.count == 1 }
    let loadedDatasetA = try #require(await sharedServices.metadataStore.dataset(forFolderURL: datasetA))
    #expect(loadedDatasetA.tags.map(\.name) == ["WindowOneOnly"])
    #expect(modelW2.tags.isEmpty)
}
