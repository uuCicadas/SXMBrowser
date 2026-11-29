import AppKit
import CoreGraphics
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private func makeGridIsolatedDefaults() -> (defaults: UserDefaults, cleanup: () -> Void) {
    let suiteName = "WaveM4bGridTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
}

private func makeGridSXM(
    filename: String,
    header: [String: String] = [:],
    recordedTime: Date? = nil,
    modifiedTime: Date = Date(timeIntervalSince1970: 1_700_000_000),
    pixels: (width: Int, height: Int) = (512, 512),
    scanRange: (x: Double, y: Double)? = (4e-9, 4e-9),
    scanOffset: (x: Double, y: Double)? = (0, 0),
    channels: [SXMChannel] = [
        SXMChannel(name: "Z", unit: "m", directions: [.fwd, .bwd], kind: .topography),
    ],
    defaultChannel: String? = "Z"
) -> SXMMetadata {
    SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-grid/\(filename)"),
        filename: filename,
        header: header,
        recordedTime: recordedTime,
        modifiedTime: modifiedTime,
        pixels: pixels,
        scanRange: scanRange,
        scanOffset: scanOffset,
        scanAngle: 0,
        scanDir: "up",
        zControllerOn: true,
        channels: channels,
        defaultChannel: defaultChannel
    )
}

private func makeGridSpectrum(
    filename: String,
    position: (x: Double, y: Double)?,
    colorIndex: Int
) -> SpectroscopyFile {
    let curve = SpectroscopyCurve(
        filename: filename,
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        columns: ["Bias (V)", "Current (A)"],
        valuesByColumn: [
            "Bias (V)": [-1.0, 1.0],
            "Current (A)": [-1e-11, 1e-11],
        ],
        x: [-1.0, 1.0],
        y: [-1e-11, 1e-11]
    )
    return SpectroscopyFile(
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-grid/\(filename)"),
        filename: filename,
        kind: .bias,
        experiment: "Bias Spectroscopy",
        modifiedTime: Date(timeIntervalSince1970: 1_700_000_000),
        savedTime: nil,
        position: position,
        xLabel: "Bias (V)",
        yLabel: "Current (A)",
        colorIndex: colorIndex,
        curve: curve
    )
}

@MainActor
private func findScrollView(in view: NSView) -> NSScrollView? {
    if let scrollView = view as? NSScrollView {
        return scrollView
    }
    for subview in view.subviews {
        if let found = findScrollView(in: subview) {
            return found
        }
    }
    return nil
}

private actor ThumbnailRenderRecorder {
    struct RenderCall: Equatable, Sendable {
        let filename: String
        let channel: String
        let direction: ScanDirection
        let processing: ProcessingMode
        let palette: PaletteName
        let invert: Bool
    }

    private(set) var calls: [RenderCall] = []

    func record(_ call: RenderCall) {
        calls.append(call)
    }

    func lastCall(forFilename filename: String) -> RenderCall? {
        calls.last { $0.filename == filename }
    }
}

// MARK: - U-01 Zero Click-Induced Scroll

@MainActor
@Test
func u01PointerClicksAndGridLayoutChangesNeverTriggerScrollRevealWhileKeyboardAndSearchDo() {
    let iso = makeGridIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    model.setGridNavigationColumnCount(3)

    let files = (0..<9).map { index in
        makeGridSXM(
            filename: String(format: "scan_%02d.sxm", index),
            modifiedTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(index * 10))
        )
    }
    model.dataset.files = files

    let initialRevealID = model.selectionController.scrollRevealRequestID

    // Plain click, Cmd-click, Shift-click, and double-click pointer open do not request scroll reveal.
    model.select(files[2], modifiers: [], trigger: .pointer)
    #expect(model.selectedID == files[2].id)
    #expect(model.selectionController.lastSelectionTrigger == .pointer)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    model.select(files[5], modifiers: [.command], trigger: .pointer)
    #expect(model.selectedIDs == Set([files[2].id, files[5].id]))
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    model.select(files[7], modifiers: [.shift], trigger: .pointer)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    model.select(files[4], trigger: .pointer)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // Changing sort order, density, or column count does not trigger scroll reveal.
    let previousDensity = model.gridDensity
    defer { model.gridDensity = previousDensity }
    model.gridDensity = .large
    model.dataset.sortMode = .modifiedTime
    model.dataset.sortAscending = false
    model.setGridNavigationColumnCount(2)
    #expect(model.selectionController.scrollRevealRequestID == initialRevealID)

    // Keyboard navigation and search jump DO increment scrollRevealRequestID.
    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    model.moveSelectionForArrow(.right)
    let afterRightRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterRightRevealID != initialRevealID)

    model.moveSelectionForArrow(.down)
    let afterDownRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterDownRevealID != afterRightRevealID)

    model.jumpToBoundary(start: false)
    let afterEndRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterEndRevealID != afterDownRevealID)

    model.stepPage(forward: false)
    let afterPageRevealID = model.selectionController.scrollRevealRequestID
    #expect(afterPageRevealID != afterEndRevealID)

    model.dataset.filenameSearch = "scan_06"
    model.jumpToFilenameSearch()
    #expect(model.selectedID == files[6].id)
    #expect(model.selectionController.scrollRevealRequestID != afterPageRevealID)
}

@MainActor
@Test
func u01HostedGridBrowserViewKeepsZeroScrollOffsetOnPointerClick() async throws {
    let iso = makeGridIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    model.dataset.sortMode = .name
    model.dataset.sortAscending = true
    model.dataset.files = (0..<24).map { index in
        makeGridSXM(
            filename: String(format: "grid_item_%02d.sxm", index),
            modifiedTime: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
        )
    }

    let hostingView = NSHostingView(rootView: GridBrowserView(model: model))
    hostingView.frame = NSRect(x: 0, y: 0, width: 520, height: 340)

    let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 520, height: 340),
        styleMask: [.titled],
        backing: .buffered,
        defer: false
    )
    window.contentView = hostingView
    model.bindHostWindow(window)
    hostingView.layoutSubtreeIfNeeded()
    await Task.yield()
    try? await Task.sleep(for: .milliseconds(30))
    hostingView.layoutSubtreeIfNeeded()

    let scrollView = try #require(findScrollView(in: hostingView))
    // Scroll partway down so clicking an item would previously have jumped scrollTo(.center).
    scrollView.contentView.scroll(to: NSPoint(x: 0, y: 80))
    scrollView.reflectScrolledClipView(scrollView.contentView)
    let originBeforeClick = scrollView.contentView.bounds.origin
    #expect(originBeforeClick.y > 0)

    let revealBefore = model.selectionController.scrollRevealRequestID
    model.select(model.visibleFiles[4], modifiers: [], trigger: .pointer)
    #expect(model.selectionController.scrollRevealRequestID == revealBefore)

    try? await Task.sleep(for: .milliseconds(40))
    hostingView.layoutSubtreeIfNeeded()

    let originAfterClick = scrollView.contentView.bounds.origin
    #expect(abs(originAfterClick.x - originBeforeClick.x) < 0.01)
    #expect(abs(originAfterClick.y - originBeforeClick.y) < 0.01)
}

// MARK: - U-02 Value-Typed ThumbnailCard, Summary Cache & Uniform Channel Rendering

@MainActor
@Test
func u02ThumbnailCardEquatableSkipsUnchangedCardsAndSummaryCacheReusesPerInventoryRevision() {
    let f1 = makeGridSXM(
        filename: "alpha.sxm",
        header: ["BIAS": "-0.25", "Z-CONTROLLER": "Name\ton\tSetpoint\nlog\t1\t30e-12 A"]
    )
    let f2 = makeGridSXM(
        filename: "beta.sxm",
        header: ["BIAS": "1.0", "Z-CONTROLLER": "Name\ton\tSetpoint\nlog\t1\t50e-12 A"]
    )
    let f3 = makeGridSXM(
        filename: "gamma.sxm",
        header: ["BIAS": "0.5", "Z-CONTROLLER": "Name\ton\tSetpoint\nlog\t1\t20e-12 A"]
    )

    let cache = GridCardSummaryCache()
    let revA = UUID()
    let s1 = cache.summary(for: f1, inventoryRevisionID: revA, inventoryRevision: 1)
    let s2 = cache.summary(for: f2, inventoryRevisionID: revA, inventoryRevision: 1)
    let s3 = cache.summary(for: f3, inventoryRevisionID: revA, inventoryRevision: 1)
    #expect(cache.computeCount == 3)

    // Re-querying inside the same inventory revision hits cache cleanly without recomputation.
    _ = cache.summary(for: f1, inventoryRevisionID: revA, inventoryRevision: 1)
    _ = cache.summary(for: f2, inventoryRevisionID: revA, inventoryRevision: 1)
    _ = cache.summary(for: f3, inventoryRevisionID: revA, inventoryRevision: 1)
    #expect(cache.computeCount == 3)

    // Changing either inventoryRevisionID or inventoryRevision invalidates the summary cache.
    let revB = UUID()
    _ = cache.summary(for: f1, inventoryRevisionID: revB, inventoryRevision: 1)
    #expect(cache.computeCount == 4)
    _ = cache.summary(for: f1, inventoryRevisionID: revB, inventoryRevision: 2)
    #expect(cache.computeCount == 5)

    // Selection changes from f1 to f2 -> only f1 and f2 ThumbnailCards become unequal; f3 stays equal!
    let marker = SpectroscopyMarker(
        id: UUID(),
        normalizedPosition: CGPoint(x: 0.25, y: 0.75),
        visualStyle: SpectrumVisualStyle.resolve(index: 0),
        displayIndex: 1
    )

    let card1Before = ThumbnailCard(
        file: f1,
        cardSummary: s1,
        isSelected: true,
        isCurrent: true,
        spectrumCount: 1,
        markers: [marker],
        previewPalette: .duskViolet,
        invalidationToken: 0
    )
    let card2Before = ThumbnailCard(
        file: f2,
        cardSummary: s2,
        isSelected: false,
        isCurrent: false,
        spectrumCount: 0,
        markers: [],
        previewPalette: .duskViolet,
        invalidationToken: 0
    )
    let card3Before = ThumbnailCard(
        file: f3,
        cardSummary: s3,
        isSelected: false,
        isCurrent: false,
        spectrumCount: 0,
        markers: [],
        previewPalette: .duskViolet,
        invalidationToken: 0
    )

    let card1After = ThumbnailCard(
        file: f1,
        cardSummary: s1,
        isSelected: false,
        isCurrent: false,
        spectrumCount: 1,
        markers: [marker],
        previewPalette: .duskViolet,
        invalidationToken: 0
    )
    let card2After = ThumbnailCard(
        file: f2,
        cardSummary: s2,
        isSelected: true,
        isCurrent: true,
        spectrumCount: 0,
        markers: [],
        previewPalette: .duskViolet,
        invalidationToken: 0
    )
    let card3After = ThumbnailCard(
        file: f3,
        cardSummary: s3,
        isSelected: false,
        isCurrent: false,
        spectrumCount: 0,
        markers: [],
        previewPalette: .duskViolet,
        invalidationToken: 0
    )

    #expect(card1Before != card1After)
    #expect(card2Before != card2After)
    #expect(card3Before == card3After)

    // Updating preview palette or invalidationToken triggers inequality only for affected cards.
    let card3PaletteChanged = ThumbnailCard(
        file: f3,
        cardSummary: s3,
        isSelected: false,
        isCurrent: false,
        spectrumCount: 0,
        markers: [],
        previewPalette: .ember,
        invalidationToken: 0
    )
    let card3TokenChanged = ThumbnailCard(
        file: f3,
        cardSummary: s3,
        isSelected: false,
        isCurrent: false,
        spectrumCount: 0,
        markers: [],
        previewPalette: .duskViolet,
        invalidationToken: 1
    )
    #expect(card3Before != card3PaletteChanged)
    #expect(card3Before != card3TokenChanged)
}

@MainActor
@Test
func u02GridThumbnailRenderingIsUniformAcrossCurrentAndNeighborCards() async throws {
    let iso = makeGridIsolatedDefaults()
    defer { iso.cleanup() }

    let recorder = ThumbnailRenderRecorder()
    let cgImage = makeTestImage(width: 8, height: 8)
    let pipeline = ThumbnailPipeline { file, channel, direction, processing, palette, invert in
        await recorder.record(
            ThumbnailRenderRecorder.RenderCall(
                filename: file.filename,
                channel: channel,
                direction: direction,
                processing: processing,
                palette: palette,
                invert: invert
            )
        )
        return cgImage
    }
    let model = AppModel(
        thumbnailPipeline: pipeline,
        persistsLastFolder: false,
        userDefaults: iso.defaults
    )
    defer { model.tearDownWindowResources() }

    let stmCurrent = makeGridSXM(filename: "stm_current.sxm")
    let stmNeighbor = makeGridSXM(filename: "stm_neighbor.sxm")
    let afmNeighbor = makeGridSXM(
        filename: "afm_neighbor.sxm",
        channels: [
            SXMChannel(name: "OC_M1_Freq._Shift", unit: "Hz", directions: [.fwd, .bwd], kind: .afm),
        ],
        defaultChannel: "OC_M1_Freq._Shift"
    )
    model.dataset.files = [stmCurrent, stmNeighbor, afmNeighbor]
    model.select(stmCurrent, trigger: .pointer)

    // Mutate single/inspector state with `.currentImage` scope; Grid uniform thumbnails ignore overrides.
    model.selectedProcessing = .raw
    model.invertPalette = true
    model.applyPalette(.ember, scope: .currentImage)

    #expect(model.viewer.previewPalette(for: "Z") == .duskViolet)
    #expect(model.viewer.previewPalette(for: "OC_M1_Freq._Shift") == .gray)

    let currentImg = await model.thumbnail(for: stmCurrent, usingSelection: false)
    let neighborImg = await model.thumbnail(for: stmNeighbor, usingSelection: false)
    let afmImg = await model.thumbnail(for: afmNeighbor, usingSelection: false)
    #expect(currentImg != nil)
    #expect(neighborImg != nil)
    #expect(afmImg != nil)

    let currentCall = try #require(await recorder.lastCall(forFilename: "stm_current.sxm"))
    let neighborCall = try #require(await recorder.lastCall(forFilename: "stm_neighbor.sxm"))
    let afmCall = try #require(await recorder.lastCall(forFilename: "afm_neighbor.sxm"))

    #expect(currentCall.palette == .duskViolet)
    #expect(neighborCall.palette == .duskViolet)
    #expect(currentCall.processing == .planeLinear)
    #expect(neighborCall.processing == .planeLinear)
    #expect(currentCall.invert == false)
    #expect(neighborCall.invert == false)
    #expect(afmCall.palette == .gray)

    // Per-file invalidation updates only the targeted file's packed UInt64 token.
    let tokenBeforeCurrent = GridBrowserView.packedInvalidationToken(
        from: model.thumbnails.invalidationToken(for: stmCurrent.id)
    )
    let tokenBeforeNeighbor = GridBrowserView.packedInvalidationToken(
        from: model.thumbnails.invalidationToken(for: stmNeighbor.id)
    )
    model.thumbnails.invalidate(standardizedPath: stmCurrent.path.standardizedFileURL.path)
    let tokenAfterCurrent = GridBrowserView.packedInvalidationToken(
        from: model.thumbnails.invalidationToken(for: stmCurrent.id)
    )
    let tokenAfterNeighbor = GridBrowserView.packedInvalidationToken(
        from: model.thumbnails.invalidationToken(for: stmNeighbor.id)
    )
    #expect(tokenAfterCurrent != tokenBeforeCurrent)
    #expect(tokenAfterNeighbor == tokenBeforeNeighbor)

    // Applying palette with `.allSimilarChannels` syncs STM grid cards uniformly while leaving AFM unchanged.
    model.applyPalette(.coolwarm, scope: .allSimilarChannels)
    #expect(model.viewer.previewPalette(for: "Z") == .coolwarm)
    #expect(model.viewer.previewPalette(for: "OC_M1_Freq._Shift") == .gray)
    _ = await model.thumbnail(for: stmCurrent, usingSelection: false)
    _ = await model.thumbnail(for: stmNeighbor, usingSelection: false)
    let updatedCurrentCall = try #require(await recorder.lastCall(forFilename: "stm_current.sxm"))
    let updatedNeighborCall = try #require(await recorder.lastCall(forFilename: "stm_neighbor.sxm"))
    #expect(updatedCurrentCall.palette == .coolwarm)
    #expect(updatedNeighborCall.palette == .coolwarm)
}

// MARK: - U-14 & U-12 2-Line Card Metadata Formatting & Markers

@MainActor
@Test
func u14AndU12CardFooterMetadataFormatsTwoCompactLinesAndNumberedMarkers() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!

    let referenceDate = calendar.date(
        from: DateComponents(year: 2026, month: 11, day: 29, hour: 18, minute: 0)
    )!
    let sameDayDate = calendar.date(
        from: DateComponents(year: 2026, month: 11, day: 29, hour: 14, minute: 22)
    )!
    let sameYearDate = calendar.date(
        from: DateComponents(year: 2026, month: 6, day: 22, hour: 22, minute: 35)
    )!
    let priorYearDate = calendar.date(
        from: DateComponents(year: 2025, month: 10, day: 1, hour: 9, minute: 15)
    )!

    // 1. Standard square STM scan with same-day recorded timestamp.
    let stmFile = makeGridSXM(
        filename: "Au1110365.sxm",
        header: [
            "BIAS": "-0.25",
            "Z-CONTROLLER": "Name\ton\tSetpoint\nlog Current\t1\t3.000E-11 A",
        ],
        recordedTime: sameDayDate,
        pixels: (512, 512),
        scanRange: (4e-9, 4e-9),
        channels: [SXMChannel(name: "Z", unit: "m", directions: [.fwd], kind: .topography)],
        defaultChannel: "Z"
    )
    let stmSummary = SXMCardSummary(metadata: stmFile)
    #expect(GridCardMetadataFormatter.detailLine1(for: stmFile) == "Z · 4 × 4 nm · 512²")
    #expect(
        GridCardMetadataFormatter.detailLine2(
            for: stmSummary,
            relativeTo: referenceDate,
            calendar: calendar
        ) == "-250 mV · 30 pA · 14:22"
    )

    // 2. AFM frequency-shift scan abbreviates channel to Δf and formats same-year date.
    let afmFile = makeGridSXM(
        filename: "Au1110363.sxm",
        header: [
            "Bias>Bias (V)": "1.5",
            "Z-Controller>Setpoint": "1.2n",
            "Z-Controller>Setpoint unit": "A",
        ],
        recordedTime: sameYearDate,
        pixels: (112, 112),
        scanRange: (4.5e-9, 4.5e-9),
        channels: [
            SXMChannel(name: "OC_M1_Freq._Shift", unit: "Hz", directions: [.fwd], kind: .afm),
        ],
        defaultChannel: "OC_M1_Freq._Shift"
    )
    let afmSummary = SXMCardSummary(metadata: afmFile)
    #expect(GridCardMetadataFormatter.detailLine1(for: afmFile) == "Δf · 4.5 × 4.5 nm · 112²")
    #expect(
        GridCardMetadataFormatter.detailLine2(
            for: afmSummary,
            relativeTo: referenceDate,
            calendar: calendar
        ) == "1.5 V · 1.2 nA · 06-22 22:35"
    )

    // 3. Rectangular scan with missing bias/setpoint falls back cleanly to prior-year date.
    let rectFile = makeGridSXM(
        filename: "rect_current.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: priorYearDate,
        pixels: (256, 128),
        scanRange: (10e-9, 5e-9),
        channels: [
            SXMChannel(name: "Current", unit: "A", directions: [.fwd], kind: .conductanceOrCurrent),
        ],
        defaultChannel: "Current"
    )
    let rectSummary = SXMCardSummary(metadata: rectFile)
    #expect(GridCardMetadataFormatter.detailLine1(for: rectFile) == "Current · 10 × 5 nm · 256×128")
    #expect(
        GridCardMetadataFormatter.detailLine2(
            for: rectSummary,
            relativeTo: referenceDate,
            calendar: calendar
        ) == "2025-10-01"
    )

    // 4. Distant-past timestamp omits "—", and empty metadata returns "—".
    let noTimeFile = makeGridSXM(
        filename: "notime.sxm",
        header: ["BIAS": "0.1"],
        recordedTime: nil,
        modifiedTime: .distantPast,
        pixels: (0, 0),
        scanRange: nil,
        channels: [],
        defaultChannel: nil
    )
    let noTimeSummary = SXMCardSummary(metadata: noTimeFile)
    #expect(GridCardMetadataFormatter.detailLine1(for: noTimeFile) == "—")
    #expect(
        GridCardMetadataFormatter.detailLine2(
            for: noTimeSummary,
            relativeTo: referenceDate,
            calendar: calendar
        ) == "100 mV"
    )

    let emptyFile = makeGridSXM(
        filename: "empty.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: .distantPast,
        pixels: (0, 0),
        scanRange: nil,
        channels: [],
        defaultChannel: nil
    )
    let emptySummary = SXMCardSummary(metadata: emptyFile)
    #expect(GridCardMetadataFormatter.detailLine1(for: emptyFile) == "—")
    #expect(
        GridCardMetadataFormatter.detailLine2(
            for: emptySummary,
            relativeTo: referenceDate,
            calendar: calendar
        ) == "—"
    )

    // 5. Numbered grid thumbnail markers map 1...N only for spectra inside scan bounds.
    let iso = makeGridIsolatedDefaults()
    defer { iso.cleanup() }
    let model = AppModel(persistsLastFolder: false, userDefaults: iso.defaults)
    defer { model.tearDownWindowResources() }

    let spec1 = makeGridSpectrum(filename: "spec_01.dat", position: (x: -1e-9, y: 1e-9), colorIndex: 0)
    let spec2 = makeGridSpectrum(filename: "spec_02.dat", position: (x: 1e-9, y: -1e-9), colorIndex: 1)
    let specNoPos = makeGridSpectrum(filename: "spec_03.dat", position: nil, colorIndex: 2)
    let group = try #require(
        SpectroscopyGroup.compatibleGroups(sxm: stmFile, spectra: [spec1, spec2, specNoPos]).first
    )
    model.dataset.files = [stmFile]
    model.spectroscopy.spectrumGroupsByFileID[stmFile.id] = [group]

    let markers = GridBrowserView.markers(for: stmFile, model: model)
    #expect(markers.count == 2)
    #expect(markers.map(\.displayIndex) == [1, 2])
    #expect(markers[0].id == spec1.id)
    #expect(markers[1].id == spec2.id)
    #expect(markers[0].visualStyle == SpectrumVisualStyle.resolve(index: 0))
    #expect(markers[1].visualStyle == SpectrumVisualStyle.resolve(index: 1))
}
