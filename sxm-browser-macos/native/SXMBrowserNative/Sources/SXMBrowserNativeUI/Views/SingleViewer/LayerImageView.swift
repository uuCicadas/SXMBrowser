import AppKit
import CoreGraphics
import QuartzCore
import SXMBrowserAppCore
import SwiftUI

/// Draws a `CGImage` or `NSImage` through a Core Animation layer.
///
/// Pane resizing, panning, and zooming only update layer geometry, so the
/// bitmap is composited on the GPU instead of being resampled by SwiftUI on
/// every frame.
struct LayerImageView: NSViewRepresentable {
    enum Source {
        case cgImage(CGImage)
        case nsImage(NSImage)
    }

    enum Scaling {
        /// Explicit image-point scale with a top-left translation.
        case transform(scale: CGFloat, translation: CGPoint)
        /// Aspect-fit the image inside the view, used by thumbnails.
        case aspectFit
    }

    var source: Source
    var scaling: Scaling
    var filter: CALayerContentsFilter

    init(
        image: CGImage,
        scaling: Scaling,
        filter: CALayerContentsFilter
    ) {
        self.source = .cgImage(image)
        self.scaling = scaling
        self.filter = filter
    }

    init(
        image: NSImage,
        scaling: Scaling,
        filter: CALayerContentsFilter
    ) {
        self.source = .nsImage(image)
        self.scaling = scaling
        self.filter = filter
    }

    func makeNSView(context: Context) -> LayerImageNSView {
        LayerImageNSView()
    }

    func updateNSView(_ nsView: LayerImageNSView, context: Context) {
        nsView.apply(source: source, scaling: scaling, filter: filter)
    }
}

@MainActor
final class LayerImageNSView: NSView {
    private let imageLayer = CALayer()
    private var loadedImage: NSImage?
    private var loadedContents: CGImage?
    private var scaling: LayerImageView.Scaling = .aspectFit

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        imageLayer.anchorPoint = .zero
        imageLayer.contentsGravity = .resize
        imageLayer.magnificationFilter = .nearest
        imageLayer.minificationFilter = .linear
        layer?.addSublayer(imageLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isOpaque: Bool { false }

    /// Let SwiftUI gestures and buttons above the image receive the events.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func layout() {
        super.layout()
        applyScaling()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        applyScaling()
    }

    func apply(
        source: LayerImageView.Source,
        scaling: LayerImageView.Scaling,
        filter: CALayerContentsFilter
    ) {
        switch source {
        case .cgImage(let cgImage):
            if loadedImage != nil || loadedContents !== cgImage {
                loadedImage = nil
                loadedContents = cgImage
                imageLayer.contents = cgImage
                imageLayer.bounds = CGRect(
                    origin: .zero,
                    size: CGSize(
                        width: cgImage.width,
                        height: cgImage.height
                    )
                )
            }
        case .nsImage(let image):
            if loadedImage !== image {
                loadedImage = image
                if let contents = Self.contents(of: image) {
                    loadedContents = contents
                    imageLayer.contents = contents
                    imageLayer.bounds = CGRect(
                        origin: .zero,
                        size: CGSize(
                            width: contents.width,
                            height: contents.height
                        )
                    )
                } else {
                    loadedContents = nil
                    imageLayer.contents = nil
                }
            }
        }
        imageLayer.magnificationFilter = filter
        imageLayer.minificationFilter = .linear
        self.scaling = scaling
        applyScaling()
    }

    private func applyScaling() {
        guard let contents = loadedContents,
              bounds.width > 0,
              bounds.height > 0 else {
            return
        }
        let imageSize = CGSize(
            width: contents.width,
            height: contents.height
        )
        guard imageSize.width > 0, imageSize.height > 0 else { return }
        let scale: CGFloat
        let translation: CGPoint
        switch scaling {
        case .aspectFit:
            scale = min(
                bounds.width / imageSize.width,
                bounds.height / imageSize.height
            )
            translation = CGPoint(
                x: (bounds.width - imageSize.width * scale) / 2,
                y: (bounds.height - imageSize.height * scale) / 2
            )
        case let .transform(requestedScale, requestedTranslation):
            scale = requestedScale
            translation = requestedTranslation
        }
        guard scale.isFinite, scale > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.transform = CATransform3DMakeScale(scale, scale, 1)
        // AppKit layers use a bottom-left origin; callers pass top-left offsets.
        imageLayer.position = CGPoint(
            x: translation.x,
            y: bounds.height - translation.y - imageSize.height * scale
        )
        CATransaction.commit()
    }

    private static func contents(of image: NSImage) -> CGImage? {
        var proposed = CGRect(origin: .zero, size: image.size)
        if let contents = image.cgImage(
            forProposedRect: &proposed,
            context: nil,
            hints: nil
        ) {
            return contents
        }
        for representation in image.representations {
            if let bitmap = representation as? NSBitmapImageRep,
               let contents = bitmap.cgImage {
                return contents
            }
        }
        return nil
    }
}

/// Pure scroll-delta and double-click gating logic for the Single viewer canvas.
enum SingleViewerScrollZoom {
    static let discreteStepBase: Double = 1.12
    static let smoothDeltaSensitivity: Double = 0.008

    static func zoomFactor(for event: NSEvent) -> Double? {
        zoomFactor(
            scrollingDeltaY: event.scrollingDeltaY,
            scrollingDeltaX: event.scrollingDeltaX,
            deltaY: event.deltaY,
            hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
            hasMomentum: !event.momentumPhase.isEmpty,
            modifierFlags: event.modifierFlags
        )
    }

    static func zoomFactor(
        scrollingDeltaY: Double,
        scrollingDeltaX: Double,
        deltaY: Double,
        hasPreciseScrollingDeltas: Bool,
        hasMomentum: Bool,
        modifierFlags: NSEvent.ModifierFlags
    ) -> Double? {
        let disallowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard modifierFlags.intersection(disallowedModifiers).isEmpty else {
            return nil
        }

        if hasPreciseScrollingDeltas {
            guard !hasMomentum,
                  scrollingDeltaY.isFinite,
                  scrollingDeltaX.isFinite else {
                return nil
            }
            if abs(scrollingDeltaX) > abs(scrollingDeltaY) && abs(scrollingDeltaY) < 0.5 {
                return nil
            }
            guard abs(scrollingDeltaY) >= 0.01 else {
                return nil
            }
            let clamped = min(60.0, max(-60.0, scrollingDeltaY))
            let factor = exp(clamped * smoothDeltaSensitivity)
            return min(1.55, max(0.65, factor))
        }

        let rawDelta = scrollingDeltaY != 0 ? scrollingDeltaY : deltaY
        guard rawDelta.isFinite, rawDelta != 0 else {
            return nil
        }
        let step = abs(rawDelta) < 0.5
            ? copysign(1.0, rawDelta)
            : min(5.0, max(-5.0, rawDelta))
        let factor = pow(discreteStepBase, step)
        guard factor.isFinite, factor > 0 else {
            return nil
        }
        return min(2.0, max(0.5, factor))
    }

    static func shouldHandleDoubleClick(
        buttonNumber: Int,
        clickCount: Int,
        modifierFlags: NSEvent.ModifierFlags,
        locationInView: CGPoint,
        excludedRects: [CGRect],
        excludedCircles: [(center: CGPoint, radius: CGFloat)]
    ) -> Bool {
        guard buttonNumber == 0,
              clickCount == 2,
              modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty else {
            return false
        }
        if excludedRects.contains(where: { $0.contains(locationInView) }) {
            return false
        }
        if excludedCircles.contains(where: {
            hypot(locationInView.x - $0.center.x, locationInView.y - $0.center.y) <= $0.radius
        }) {
            return false
        }
        return true
    }
}

/// Passthrough AppKit event-monitoring overlay for scroll-wheel zoom and canvas double-click.
///
/// `hitTest` always returns `nil` so SwiftUI gestures (`DragGesture`, `MagnificationGesture`)
/// and interactive marker buttons continue receiving hits without obstruction.
struct SingleViewerInteractionOverlay: NSViewRepresentable {
    var isEnabled: Bool
    var excludedRects: [CGRect] = []
    var excludedCircles: [(center: CGPoint, radius: CGFloat)] = []
    let onScrollZoom: @MainActor (Double, ViewerPoint) -> Void
    let onDoubleClick: @MainActor (ViewerPoint) -> Void

    func makeNSView(context: Context) -> SingleViewerInteractionNSView {
        let view = SingleViewerInteractionNSView()
        applyConfiguration(to: view)
        return view
    }

    func updateNSView(_ nsView: SingleViewerInteractionNSView, context: Context) {
        applyConfiguration(to: nsView)
    }

    static func dismantleNSView(
        _ nsView: SingleViewerInteractionNSView,
        coordinator: ()
    ) {
        nsView.stopMonitoring()
    }

    private func applyConfiguration(to view: SingleViewerInteractionNSView) {
        view.isInteractionEnabled = isEnabled
        view.excludedRects = excludedRects
        view.excludedCircles = excludedCircles
        view.onScrollZoom = onScrollZoom
        view.onDoubleClick = onDoubleClick
    }
}

@MainActor
final class SingleViewerInteractionNSView: NSView {
    var isInteractionEnabled = true
    var excludedRects: [CGRect] = []
    var excludedCircles: [(center: CGPoint, radius: CGFloat)] = []
    var onScrollZoom: (@MainActor (Double, ViewerPoint) -> Void)?
    var onDoubleClick: (@MainActor (ViewerPoint) -> Void)?

    private weak var monitoredWindow: NSWindow?
    private var eventMonitor: Any?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    /// Never capture hits directly so SwiftUI gestures and marker buttons stay fully responsive.
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== monitoredWindow else { return }
        stopMonitoring()
        monitoredWindow = window
        if window != nil {
            installEventMonitor()
        }
    }

    private func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .leftMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            return self.handleEvent(event) ? nil : event
        }
    }

    func stopMonitoring() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
        monitoredWindow = nil
    }

    private func handleEvent(_ event: NSEvent) -> Bool {
        guard isInteractionEnabled,
              let window,
              !isHiddenOrHasHiddenAncestor,
              event.window === window else {
            return false
        }

        let localPoint = convert(event.locationInWindow, from: nil)
        guard bounds.contains(localPoint),
              visibleRect.contains(localPoint) else {
            return false
        }

        // Ignore events landing in sibling split panes, toolbars, popovers, or overlapping AppKit views.
        if let hitView = window.contentView?.hitTest(event.locationInWindow),
           !(isDescendant(of: hitView) || hitView.isDescendant(of: self)) {
            return false
        }

        let viewerPoint = ViewerPoint(
            x: Double(localPoint.x),
            y: Double(localPoint.y)
        )

        switch event.type {
        case .scrollWheel:
            guard !excludedRects.contains(where: { $0.contains(localPoint) }),
                  let factor = SingleViewerScrollZoom.zoomFactor(for: event) else {
                return false
            }
            onScrollZoom?(factor, viewerPoint)
            return true

        case .leftMouseDown:
            guard SingleViewerScrollZoom.shouldHandleDoubleClick(
                buttonNumber: event.buttonNumber,
                clickCount: event.clickCount,
                modifierFlags: event.modifierFlags,
                locationInView: localPoint,
                excludedRects: excludedRects,
                excludedCircles: excludedCircles
            ) else {
                return false
            }
            onDoubleClick?(viewerPoint)
            return true

        default:
            return false
        }
    }
}
