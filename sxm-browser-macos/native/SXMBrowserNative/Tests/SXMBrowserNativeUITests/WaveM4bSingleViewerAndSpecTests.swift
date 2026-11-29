import AppKit
import CoreGraphics
import Foundation
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI
import Testing
@testable import SXMBrowserNativeUI

private func makeWaveM4bMockImage(width: Int, height: Int) -> CGImage {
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

private actor WaveM4bStaticReader: SXMMatrixReading {
    let matrix: Matrix

    init(matrix: Matrix) {
        self.matrix = matrix
    }

    func loadMatrix(_ metadata: SXMMetadata, key: MatrixKey) async throws -> Matrix {
        matrix
    }
}

private actor WaveM4bIdentityBackend: RenderBackend {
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
        makeWaveM4bMockImage(width: matrix.width, height: matrix.height)
    }
}

private func makeWaveM4bSpectrum(
    id: UUID = UUID(),
    filename: String,
    kind: SpectroscopyKind = .bias,
    colorIndex: Int,
    columns: [String] = ["Bias (V)", "Current (A)"],
    xValues: [Double] = [-1.0, 0.0, 1.0],
    yValues: [Double] = [-2e-10, 0.0, 2e-10]
) -> SpectroscopyFile {
    let xCol = columns[0]
    let yCol = columns[1]
    let curve = SpectroscopyCurve(
        filename: filename,
        modifiedTime: .distantPast,
        columns: columns,
        valuesByColumn: [
            xCol: xValues,
            yCol: yValues,
        ],
        x: xValues,
        y: yValues
    )
    return SpectroscopyFile(
        id: id,
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-test/\(filename)"),
        filename: filename,
        kind: kind,
        experiment: kind == .z ? "Z Spectroscopy" : "Bias Spectroscopy",
        modifiedTime: .distantPast,
        savedTime: nil,
        position: (x: 0.0, y: 0.0),
        xLabel: xCol,
        yLabel: yCol,
        colorIndex: colorIndex,
        curve: curve
    )
}

// MARK: - U-08 Scroll-Wheel Cursor-Anchored Zoom, Double-Click & Collision-Free Overlay Layout

@Test
func scrollZoomMathHandlesDiscreteWheelSmoothTrackpadAndModifierKeys() {
    // Discrete mouse wheel up/down.
    let zoomIn = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: 1.0,
        scrollingDeltaX: 0,
        deltaY: 1.0,
        hasPreciseScrollingDeltas: false,
        hasMomentum: false,
        modifierFlags: []
    )
    let zoomOut = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: -1.0,
        scrollingDeltaX: 0,
        deltaY: -1.0,
        hasPreciseScrollingDeltas: false,
        hasMomentum: false,
        modifierFlags: []
    )
    #expect(zoomIn != nil && abs(zoomIn! - 1.12) < 1e-6)
    #expect(zoomOut != nil && abs(zoomOut! - (1.0 / 1.12)) < 1e-6)

    // Tiny sub-unit discrete wheel ticks still step cleanly; extreme flicks are clamped.
    let subUnit = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: 0.1,
        scrollingDeltaX: 0,
        deltaY: 0.1,
        hasPreciseScrollingDeltas: false,
        hasMomentum: false,
        modifierFlags: []
    )
    #expect(subUnit != nil && abs(subUnit! - 1.12) < 1e-6)

    let largeDiscrete = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: 40.0,
        scrollingDeltaX: 0,
        deltaY: 40.0,
        hasPreciseScrollingDeltas: false,
        hasMomentum: false,
        modifierFlags: []
    )
    #expect(largeDiscrete != nil && largeDiscrete! <= 2.0)

    // Smooth trackpad deltas scale gently, ignore momentum, and ignore horizontal swipes.
    let smoothIn = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: 10.0,
        scrollingDeltaX: 0,
        deltaY: 0,
        hasPreciseScrollingDeltas: true,
        hasMomentum: false,
        modifierFlags: []
    )
    #expect(smoothIn != nil && smoothIn! > 1.05 && smoothIn! < 1.12)

    let momentumIgnored = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: 10.0,
        scrollingDeltaX: 0,
        deltaY: 0,
        hasPreciseScrollingDeltas: true,
        hasMomentum: true,
        modifierFlags: []
    )
    #expect(momentumIgnored == nil)

    let horizontalIgnored = SingleViewerScrollZoom.zoomFactor(
        scrollingDeltaY: 0.2,
        scrollingDeltaX: 14.0,
        deltaY: 0,
        hasPreciseScrollingDeltas: true,
        hasMomentum: false,
        modifierFlags: []
    )
    #expect(horizontalIgnored == nil)

    // Modifier keys are never hijacked.
    for modifier in [
        NSEvent.ModifierFlags.command,
        .option,
        .control,
        .shift,
    ] {
        #expect(
            SingleViewerScrollZoom.zoomFactor(
                scrollingDeltaY: 1.0,
                scrollingDeltaX: 0,
                deltaY: 1.0,
                hasPreciseScrollingDeltas: false,
                hasMomentum: false,
                modifierFlags: modifier
            ) == nil
        )
    }
}

@Test
func doubleClickGatingExcludesMarkerCirclesZoomCapsuleAndModifiers() {
    let capsuleRect = CGRect(x: 10, y: 260, width: 140, height: 30)
    let markerCircle = (center: CGPoint(x: 150, y: 120), radius: CGFloat(15.5))

    // Open canvas plain left double-click activates.
    #expect(
        SingleViewerScrollZoom.shouldHandleDoubleClick(
            buttonNumber: 0,
            clickCount: 2,
            modifierFlags: [],
            locationInView: CGPoint(x: 200, y: 200),
            excludedRects: [capsuleRect],
            excludedCircles: [markerCircle]
        )
    )

    // Single click, triple click, and secondary buttons do not toggle.
    #expect(
        !SingleViewerScrollZoom.shouldHandleDoubleClick(
            buttonNumber: 0,
            clickCount: 1,
            modifierFlags: [],
            locationInView: CGPoint(x: 200, y: 200),
            excludedRects: [capsuleRect],
            excludedCircles: [markerCircle]
        )
    )
    #expect(
        !SingleViewerScrollZoom.shouldHandleDoubleClick(
            buttonNumber: 1,
            clickCount: 2,
            modifierFlags: [],
            locationInView: CGPoint(x: 200, y: 200),
            excludedRects: [capsuleRect],
            excludedCircles: [markerCircle]
        )
    )

    // Double-clicking inside marker circle or zoom capsule or with modifiers is ignored.
    #expect(
        !SingleViewerScrollZoom.shouldHandleDoubleClick(
            buttonNumber: 0,
            clickCount: 2,
            modifierFlags: [],
            locationInView: CGPoint(x: 155, y: 122),
            excludedRects: [capsuleRect],
            excludedCircles: [markerCircle]
        )
    )
    #expect(
        !SingleViewerScrollZoom.shouldHandleDoubleClick(
            buttonNumber: 0,
            clickCount: 2,
            modifierFlags: [],
            locationInView: CGPoint(x: 50, y: 275),
            excludedRects: [capsuleRect],
            excludedCircles: [markerCircle]
        )
    )
    #expect(
        !SingleViewerScrollZoom.shouldHandleDoubleClick(
            buttonNumber: 0,
            clickCount: 2,
            modifierFlags: [.command],
            locationInView: CGPoint(x: 200, y: 200),
            excludedRects: [capsuleRect],
            excludedCircles: [markerCircle]
        )
    )
}

@MainActor
@Test
func scrollZoomAndDoubleClickKeepCursorImageAnchorPinnedOnViewer() async throws {
    let matrix = Matrix(width: 128, height: 128, values: Array(repeating: 0, count: 128 * 128))
    let coordinator = RenderCoordinator(
        matrixReader: WaveM4bStaticReader(matrix: matrix),
        backend: WaveM4bIdentityBackend()
    )
    let suiteName = "WaveM4bZoomAnchor-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(
        renderCoordinator: coordinator,
        persistsLastFolder: false,
        userDefaults: defaults
    )
    let file = makeTestSXM(filename: "cursor-zoom.sxm")
    model.dataset.files = [file]
    model.select(file)
    model.setMode(.single)

    for _ in 0..<200 where model.selectedImage == nil {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    #expect(model.selectedImage != nil)

    model.reconcileViewerGeometry(
        imageSize: CGSize(width: 128, height: 128),
        viewportSize: CGSize(width: 512, height: 512)
    )
    #expect(model.viewerTransform.mode == .fit)
    #expect(abs(model.viewerTransform.scale - 4.0) < 1e-6)

    // First double-click toggles Fit (400%) -> 100% (`scale = 1.0`).
    let anchor = ViewerPoint(x: 200, y: 180)
    model.toggleViewerFitOrActualSize(around: anchor)
    #expect(model.viewerTransform.mode == .custom)
    #expect(abs(model.viewerTransform.scale - 1.0) < 1e-6)

    let factor = try #require(
        SingleViewerScrollZoom.zoomFactor(
            scrollingDeltaY: 2.0,
            scrollingDeltaX: 0,
            deltaY: 2.0,
            hasPreciseScrollingDeltas: false,
            hasMomentum: false,
            modifierFlags: []
        )
    )
    // Zoom above Fit (scale = 5.0 -> 640x640 > 512x512) so anchor isn't centered-clamped,
    // then apply scroll zoom and verify the underlying image point stays pinned under cursor.
    model.zoomViewer(by: 5.0, around: anchor)
    let beforePoint = try #require(model.viewerTransform.imagePoint(at: anchor))
    model.zoomViewer(by: factor, around: anchor)
    let afterPoint = try #require(model.viewerTransform.imagePoint(at: anchor))
    #expect(abs(beforePoint.x - afterPoint.x) < 1e-6)
    #expect(abs(beforePoint.y - afterPoint.y) < 1e-6)

    // Second double-click restores Fit mode.
    model.toggleViewerFitOrActualSize(around: anchor)
    #expect(model.viewerTransform.mode == .fit)
    #expect(abs(model.viewerTransform.scale - 4.0) < 1e-6)
}

@Test
func scaleBarNeverCollidesWithZoomCapsuleAcrossViewportWidths() throws {
    let file = makeTestSXM(filename: "scale-collision.sxm")

    // Wide viewport: both scale bar (bottom-right) and zoom capsule (bottom-left) fit cleanly.
    var wideTransform = ViewerTransform(
        imageSize: ViewerSize(width: 128, height: 128),
        viewportSize: ViewerSize(width: 600, height: 400)
    )
    wideTransform.setCustomScale(4.0, around: ViewerPoint(x: 300, y: 200))
    let wideVisibleRect = CGRect(x: 0, y: 0, width: 600, height: 400)
    let wideAvoided = CGRect(x: -6, y: 360, width: 150, height: 28)
    let wideBar = try #require(
        SingleViewerOverlayLayout.resolvedScaleBar(
            for: file,
            transform: wideTransform,
            visibleImageRect: wideVisibleRect,
            avoidedRectInViewport: wideAvoided
        )
    )
    let wideFrame = SingleViewerOverlayLayout.scaleBarFrame(
        for: wideBar,
        visibleImageRect: wideVisibleRect
    )
    #expect(!wideFrame.intersects(wideAvoided))

    // Tight viewport where zoom capsule occupies most of the bottom row: scale bar shrinks or hides cleanly.
    var tightTransform = ViewerTransform(
        imageSize: ViewerSize(width: 128, height: 128),
        viewportSize: ViewerSize(width: 210, height: 210)
    )
    tightTransform.setCustomScale(2.0, around: ViewerPoint(x: 105, y: 105))
    let tightVisibleRect = CGRect(x: 0, y: 0, width: 210, height: 210)
    let tightAvoided = CGRect(x: 0, y: 174, width: 150, height: 28)
    if let tightBar = SingleViewerOverlayLayout.resolvedScaleBar(
        for: file,
        transform: tightTransform,
        visibleImageRect: tightVisibleRect,
        avoidedRectInViewport: tightAvoided
    ) {
        let tightFrame = SingleViewerOverlayLayout.scaleBarFrame(
            for: tightBar,
            visibleImageRect: tightVisibleRect
        )
        #expect(!tightFrame.intersects(tightAvoided))
    }
}

// MARK: - U-17 Screen Colorbar & Bottom Hover Readout Formatting (Including NaN & Out-of-Bounds)

@Test
func colorbarModelResolvesBoundsInvertedStopsAndSIFormatting() {
    let normalStops = SingleViewerColorbarModel.gradientStops(for: .duskViolet, invert: false)
    let invertedStops = SingleViewerColorbarModel.gradientStops(for: .duskViolet, invert: true)
    let paletteStops = PaletteStore.shared.stops(for: .duskViolet)

    #expect(normalStops.count == paletteStops.count)
    #expect(invertedStops.count == paletteStops.count)
    #expect(abs(normalStops.first!.location - 0.0) < 1e-9)
    #expect(abs(normalStops.last!.location - 1.0) < 1e-9)
    #expect(abs(invertedStops.first!.location - 0.0) < 1e-9)
    #expect(abs(invertedStops.last!.location - 1.0) < 1e-9)
    #expect(invertedStops.first!.color == normalStops.last!.color)

    #expect(SingleViewerColorbarModel.formatPhysicalValue(1.5e-9, unit: "m") == "1.5 nm")
    #expect(SingleViewerColorbarModel.formatPhysicalValue(-2.5e-11, unit: "m") == "-25 pm")
    #expect(SingleViewerColorbarModel.formatPhysicalValue(Double.nan, unit: "m") == "—")
    #expect(SingleViewerColorbarModel.formatPhysicalValue(nil, unit: "Hz") == "—")

    let image = makeWaveM4bMockImage(width: 16, height: 16)
    let requestAuto = RenderRequestIdentity<SXMMetadata.ID>(
        datasetRevision: UUID(),
        fileID: UUID(),
        configuration: ImageRenderConfiguration(
            processed: ProcessedRenderConfiguration(channel: "Z", direction: .fwd, processing: .planeLinear),
            palette: .duskViolet,
            invert: false,
            scale: .automatic
        )
    )
    let autoFrame = CoordinatorRenderedFrame(
        request: requestAuto,
        configuration: SelectedRenderConfiguration(
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false,
            histogramBins: 64,
            scale: .automatic
        ),
        image: image,
        stats: nil,
        automaticScaleMin: -2e-11,
        automaticScaleMax: 5e-11
    )
    let autoBounds = SingleViewerColorbarModel.resolvedBounds(for: autoFrame)
    #expect(autoBounds?.vmin == -2e-11)
    #expect(autoBounds?.vmax == 5e-11)

    let lockedFrame = CoordinatorRenderedFrame(
        request: requestAuto,
        configuration: SelectedRenderConfiguration(
            channel: "Z",
            direction: .fwd,
            processing: .planeLinear,
            palette: .duskViolet,
            invert: false,
            histogramBins: 64,
            scale: .locked(min: -1e-11, max: 3e-11)
        ),
        image: image,
        stats: nil,
        automaticScaleMin: -2e-11,
        automaticScaleMax: 5e-11
    )
    let lockedBounds = SingleViewerColorbarModel.resolvedBounds(for: lockedFrame)
    #expect(lockedBounds?.vmin == -1e-11)
    #expect(lockedBounds?.vmax == 3e-11)
}

@MainActor
@Test
func hoverReadoutMapsViewportPointsToPhysicalCoordinatesProcessedSamplesAndHandlesNaNAndOutOfBounds() async throws {
    // 4x2 image: row 0 = [1e-11, 2e-11, 3e-11, 4e-11], row 1 = [5e-11, NaN, 7e-11, 8e-11]
    let matrix = Matrix(
        width: 4,
        height: 2,
        values: [
            1e-11, 2e-11, 3e-11, 4e-11,
            5e-11, .nan, 7e-11, 8e-11,
        ]
    )
    let coordinator = RenderCoordinator(
        matrixReader: WaveM4bStaticReader(matrix: matrix),
        backend: WaveM4bIdentityBackend()
    )
    let file = SXMMetadata(
        path: URL(fileURLWithPath: "/tmp/sxm-m4b-test/hover-readout.sxm"),
        filename: "hover-readout.sxm",
        header: [:],
        recordedTime: nil,
        modifiedTime: .distantPast,
        pixels: (width: 4, height: 2),
        scanRange: (x: 4e-9, y: 2e-9),
        scanOffset: (x: 0, y: 0),
        scanAngle: 0,
        scanDir: "up",
        zControllerOn: true,
        channels: [
            SXMChannel(name: "Z", unit: "m", directions: [.fwd], kind: .topography),
        ],
        defaultChannel: "Z"
    )
    let config = SelectedRenderConfiguration(
        channel: "Z",
        direction: .fwd,
        processing: .raw,
        palette: .duskViolet,
        invert: false,
        histogramBins: 32,
        scale: .automatic
    )

    var readyFrame: CoordinatorRenderedFrame?
    coordinator.onEvent = { event in
        if case .imageReady(let frame) = event {
            readyFrame = frame
        }
    }
    _ = coordinator.render(file: file, configuration: config)
    for _ in 0..<200 where readyFrame == nil {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(2))
    }
    let frame = try #require(readyFrame)

    // Viewport 40x20 -> Fit scale is 10x, centered at (0, 0).
    let transform = ViewerTransform(
        imageSize: ViewerSize(width: 4, height: 2),
        viewportSize: ViewerSize(width: 40, height: 20)
    )
    #expect(abs(transform.scale - 10.0) < 1e-6)

    // Center of pixel (2, 0): imagePoint = (2.5, 0.5) -> viewport = (25, 5).
    // u = 2.5/4 = 0.625 -> x = (0.625 - 0.5) * 4 nm = 0.5 nm = 500 pm
    // v = 0.5/2 = 0.25  -> y = (0.5 - 0.25) * 2 nm = 0.5 nm = 500 pm
    // z = 3e-11 m = 30 pm
    let validReadout = SingleViewerHoverReadout.resolve(
        atViewportPoint: CGPoint(x: 25, y: 5),
        transform: transform,
        file: file,
        frame: frame,
        renderCoordinator: coordinator,
        channelName: "Z",
        channelUnit: "m"
    )
    #expect(validReadout.pixelX == 2)
    #expect(validReadout.pixelY == 0)
    #expect(validReadout.xText == "500 pm")
    #expect(validReadout.yText == "500 pm")
    #expect(validReadout.zText == "30 pm")
    #expect(validReadout.pixelText == "(2, 0)")

    // Center of NaN pixel (1, 1): viewport = (15, 15).
    // Physical (x, y) remain valid, zText reports "—".
    let nanReadout = SingleViewerHoverReadout.resolve(
        atViewportPoint: CGPoint(x: 15, y: 15),
        transform: transform,
        file: file,
        frame: frame,
        renderCoordinator: coordinator,
        channelName: "Z",
        channelUnit: "m"
    )
    #expect(nanReadout.pixelX == 1)
    #expect(nanReadout.pixelY == 1)
    #expect(nanReadout.xText != "—")
    #expect(nanReadout.yText != "—")
    #expect(nanReadout.zText == "—")

    // Outside bounds (negative or >= image width/height or nil).
    for outPoint in [
        CGPoint(x: -1, y: 5),
        CGPoint(x: 40, y: 5),
        CGPoint(x: 10, y: 20),
    ] {
        let outReadout = SingleViewerHoverReadout.resolve(
            atViewportPoint: outPoint,
            transform: transform,
            file: file,
            frame: frame,
            renderCoordinator: coordinator,
            channelName: "Z",
            channelUnit: "m"
        )
        #expect(outReadout.pixelX == nil)
        #expect(outReadout.xText == "—")
        #expect(outReadout.yText == "—")
        #expect(outReadout.zText == "—")
        #expect(outReadout.pixelText == "—")
    }

    let nilReadout = SingleViewerHoverReadout.resolve(
        atViewportPoint: nil,
        transform: transform,
        file: file,
        frame: frame,
        renderCoordinator: coordinator,
        channelName: "Z",
        channelUnit: "m"
    )
    #expect(nilReadout.xText == "—")
    #expect(nilReadout.zText == "—")
}

// MARK: - U-06 / U-11 / U-12 Numbered Markers, Legend 1:1 Mapping, Contrast & Plot Crosshair

@MainActor
@Test
func numberedMarkerAndLegendMappingMatchesOneToOneAcrossHiddenCurvesAndMultipleGroups() {
    let sxm = makeTestSXM(filename: "markers.sxm")
    let b1 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000001001")!,
        filename: "01_bias.dat",
        kind: .bias,
        colorIndex: 0
    )
    let b2 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000001002")!,
        filename: "02_bias.dat",
        kind: .bias,
        colorIndex: 1
    )
    let b3 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000001003")!,
        filename: "03_bias.dat",
        kind: .bias,
        colorIndex: 2
    )
    let z1 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000001004")!,
        filename: "04_z.dat",
        kind: .z,
        colorIndex: 3,
        columns: ["Z (m)", "Current (A)"]
    )

    let groups = SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [b1, b2, b3, z1])
    #expect(groups.count == 2)

    let suiteName = "WaveM4bLegendTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(persistsLastFolder: false, userDefaults: defaults)
    model.dataset.files = [sxm]
    model.spectroscopy.spectrumGroupsByFileID[sxm.id] = groups
    model.spectroscopy.hiddenSpectrumIDs = [b2.id]
    model.select(sxm)

    let markerIndices = SpectroscopyMarkerIndexing.indexMap(for: sxm, model: model)
    // Group ordering places .z before .bias -> z1 is 1, b1 is 2, b2 is 3 (hidden), b3 is 4.
    let zGroup = groups.first { $0.kind == .z }!
    let biasGroup = groups.first { $0.kind == .bias }!

    let zPresentation = PresentedSpectroscopyGroup(
        group: zGroup,
        visibleSpectra: zGroup.spectra
    )
    let biasPresentation = PresentedSpectroscopyGroup(
        group: biasGroup,
        visibleSpectra: [b1, b3]
    )

    let zLegend = SpectroscopyLegend(model: model, presentation: zPresentation)
    let biasLegend = SpectroscopyLegend(model: model, presentation: biasPresentation)

    #expect(markerIndices[z1.id] == 1)
    #expect(markerIndices[b1.id] == 2)
    #expect(markerIndices[b2.id] == 3)
    #expect(markerIndices[b3.id] == 4)

    // Legend rows match marker indices 1:1 even when b2 is hidden!
    #expect(zLegend.displayIndexBySpectrumID == markerIndices)
    #expect(biasLegend.displayIndexBySpectrumID == markerIndices)
    #expect(biasLegend.displayIndexBySpectrumID[b1.id] == 2)
    #expect(biasLegend.displayIndexBySpectrumID[b3.id] == 4)

    // Equatable contract preserved (UIv26RegressionTests compatibility).
    let biasLegendCopy = SpectroscopyLegend(model: model, presentation: biasPresentation)
    #expect(biasLegend == biasLegendCopy)
    let biasOnlyB1 = PresentedSpectroscopyGroup(group: biasGroup, visibleSpectra: [b1])
    let biasOnlyB3 = PresentedSpectroscopyGroup(group: biasGroup, visibleSpectra: [b3])
    #expect(
        SpectroscopyLegend(model: model, presentation: biasOnlyB1)
            != SpectroscopyLegend(model: model, presentation: biasOnlyB3)
    )
}

@Test
func spectrumColorAndBadgeTextContrastMeetWCAGForLightAndDarkCanvases() {
    let white = SpectrumRGBColor(red: 0xFF, green: 0xFF, blue: 0xFF)
    let black = SpectrumRGBColor(red: 0x00, green: 0x00, blue: 0x00)

    for index in 0..<7 {
        let style = SpectrumVisualStyle.resolve(index: index)
        let lightColor = style.color(forDarkCanvas: false)
        let darkColor = style.color(forDarkCanvas: true)

        #expect(spectrumColor(style, for: .light) == Color(.sRGB, red: lightColor.normalizedRed, green: lightColor.normalizedGreen, blue: lightColor.normalizedBlue, opacity: 1))
        #expect(spectrumColor(style, for: .dark) == Color(.sRGB, red: darkColor.normalizedRed, green: darkColor.normalizedGreen, blue: darkColor.normalizedBlue, opacity: 1))

        let bestLightContrast = max(
            lightColor.contrastRatio(against: white),
            lightColor.contrastRatio(against: black)
        )
        let bestDarkContrast = max(
            darkColor.contrastRatio(against: white),
            darkColor.contrastRatio(against: black)
        )
        #expect(bestLightContrast >= 4.5)
        #expect(bestDarkContrast >= 4.5)

        // Bright dark-mode badges (#F0E442 yellow & #E6E9EE off-white) must select black ink, not white.
        if index == 4 || index == 6 {
            #expect(darkColor.contrastRatio(against: black) > darkColor.contrastRatio(against: white))
            #expect(spectrumContrastForeground(style, for: .dark) == .black)
        }
    }
}

@Test
func spectroscopyPlotPhysicalUnitExtractionAndNearestSampleSnapWorkCorrectly() throws {
    #expect(SpectroscopyPlotView.extractedPhysicalUnit(from: "Bias (V)") == "V")
    #expect(SpectroscopyPlotView.extractedPhysicalUnit(from: "Current [bwd] (A)") == "A")
    #expect(SpectroscopyPlotView.extractedPhysicalUnit(from: "OC M1 Freq. Shift (Hz)") == "Hz")
    #expect(SpectroscopyPlotView.extractedPhysicalUnit(from: "Bias (V) (2)") == "V")
    #expect(SpectroscopyPlotView.extractedPhysicalUnit(from: "Index") == "")

    #expect(SpectroscopyPlotView.formattedCoordinateValue(-0.25, columnName: "Bias (V)") == "-250 mV")
    #expect(SpectroscopyPlotView.formattedCoordinateValue(3e-11, columnName: "Current (A)") == "30 pA")
    #expect(SpectroscopyPlotView.formattedCoordinateValue(0.5, columnName: "Index") == "0.5")

    let sxm = makeTestSXM(filename: "plot-snap.sxm")
    let s1 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000002001")!,
        filename: "01.dat",
        colorIndex: 0,
        columns: ["Bias (V)", "Current (A)"],
        xValues: [-1.0, 0.0, 0.5, 1.0],
        yValues: [-1e-9, 0.0, .nan, 1e-9]
    )
    let s2 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000002002")!,
        filename: "02.dat",
        colorIndex: 1,
        columns: ["Bias (V)", "Current (A)"],
        xValues: [-1.0, 0.0, 1.0],
        yValues: [1e-9, 0.5e-9, -1e-9]
    )
    let group = SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [s1, s2])[0]
    let plot = CGRect(x: 50, y: 20, width: 200, height: 100)
    let ranges = (xMin: -1.0, xMax: 1.0, yMin: -1e-9, yMax: 1e-9)

    // Hover near x = 0.0, y = 0.0 (plot point (150, 70)) with s1 focused -> snaps to (0.0, 0.0) on s1, ignoring NaN at x=0.5.
    let focusedSnap = try #require(
        SpectroscopyPlotView.nearestSample(
            at: CGPoint(x: 170, y: 68),
            plot: plot,
            ranges: ranges,
            group: group,
            spectra: [s1, s2],
            focusedSpectrumID: s1.id,
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        )
    )
    #expect(focusedSnap.spectrumID == s1.id)
    #expect(focusedSnap.xValue == 0.0)
    #expect(focusedSnap.yValue == 0.0)

    // Hover near s2's midpoint (x = 0.0, y = 0.5e-9 -> plot (150, 45)) without focus -> snaps to s2.
    let unfocusedSnap = try #require(
        SpectroscopyPlotView.nearestSample(
            at: CGPoint(x: 150, y: 45),
            plot: plot,
            ranges: ranges,
            group: group,
            spectra: [s1, s2],
            focusedSpectrumID: nil,
            xColumn: "Bias (V)",
            yColumn: "Current (A)"
        )
    )
    #expect(unfocusedSnap.spectrumID == s2.id)
    #expect(unfocusedSnap.xValue == 0.0)
    #expect(unfocusedSnap.yValue == 0.5e-9)
}

@MainActor
@Test
func interactiveMarkerCirclesAndPNGExportStayIsolatedFromScreenOverlays() throws {
    let sxm = makeTestSXM(filename: "marker-circles.sxm")
    let s1 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000003001")!,
        filename: "01.dat",
        colorIndex: 0
    )
    let s2 = makeWaveM4bSpectrum(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000003002")!,
        filename: "02.dat",
        colorIndex: 1
    )
    let group = SpectroscopyGroup.compatibleGroups(sxm: sxm, spectra: [s1, s2])[0]

    let suiteName = "WaveM4bMarkerCircles-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let model = AppModel(persistsLastFolder: false, userDefaults: defaults)
    model.dataset.files = [sxm]
    model.spectroscopy.spectrumGroupsByFileID[sxm.id] = [group]
    model.spectroscopy.hiddenSpectrumIDs = [s2.id]

    let rect = CGRect(x: 20, y: 40, width: 200, height: 200)
    let circles = SpectroscopyMarkerLayer.interactiveMarkerCircles(
        model: model,
        file: sxm,
        in: rect
    )
    #expect(circles.count == 1)
    #expect(abs(circles[0].center.x - 120) < 1e-6)
    #expect(abs(circles[0].center.y - 140) < 1e-6)
    #expect(circles[0].radius >= 15)

    // Verify SXMRenderer.pngData stays strictly raw pixels (never embeds screen colorbar or readout).
    let matrix = Matrix(width: 8, height: 6, values: Array(repeating: 1.0, count: 48))
    let pngData = try SXMRenderer.pngData(
        matrix: matrix,
        options: RenderOptions(
            channel: "Z",
            direction: .fwd,
            processing: .raw,
            palette: .duskViolet
        )
    )
    let source = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
    let cgImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(cgImage.width == 8)
    #expect(cgImage.height == 6)
}

