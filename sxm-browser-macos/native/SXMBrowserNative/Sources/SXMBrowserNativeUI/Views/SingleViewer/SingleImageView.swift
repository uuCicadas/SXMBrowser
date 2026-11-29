import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

private enum SingleViewerStageCoordinateSpace {
    static let stage = "SingleViewerStageSpace"
}

private struct ZoomCapsuleFramePreferenceKey: PreferenceKey {
    static let defaultValue: CGRect = .zero

    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if !next.isEmpty {
            value = next
        }
    }
}

struct SingleImageView: View {
    let model: AppModel
    @State private var liveDrawerHeight: CGFloat
    @State private var isResizingDrawer = false

    init(model: AppModel) {
        self.model = model
        _liveDrawerHeight = State(
            initialValue: CGFloat(
                model.singleSpectroscopyState.height
            )
        )
    }

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                SingleImageCanvas(model: model)
                    // Keep new data, probes and continuous gestures out of layout transitions.
                    .transaction { transaction in
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .layoutPriority(1)

                SingleSpectroscopyDrawer(
                    model: model,
                    liveHeight: $liveDrawerHeight,
                    isResizing: $isResizingDrawer,
                    maximumHeight: max(42, proxy.size.height / 2)
                )
            }
        }
        .onChange(
            of: model.singleSpectroscopyState.height
        ) { _, height in
            if !isResizingDrawer {
                liveDrawerHeight = CGFloat(height)
            }
        }
        .onChange(of: isResizingDrawer) { _, resizing in
            model.setViewportResizing(resizing)
        }
        .onDisappear {
            if isResizingDrawer {
                model.setViewportResizing(false)
            }
        }
        .transaction { transaction in
            if isResizingDrawer {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }
}

private struct SingleImageCanvas: View {
    let model: AppModel
    @State private var dragStartTransform: ViewerTransform?
    @State private var magnifyStartTransform: ViewerTransform?
    @State private var gestureTransform: ViewerTransform?
    @State private var hoverViewportPoint: CGPoint?
    @State private var zoomCapsuleFrameInStage: CGRect = .zero

    private var isRenderFailed: Bool {
        if case .renderFailed = model.browserContentState {
            return true
        }
        return false
    }

    var body: some View {
        GeometryReader { canvasProxy in
            let showsReadout = model.viewer.showsHoverReadout
            let readoutHeight: CGFloat = showsReadout ? 28 : 0
            let showsColorbar = model.viewer.showsScreenColorbar
                && model.selectedFile != nil
                && !isRenderFailed
            let colorbarTrailingGap = AppTheme.Spacing.md
            let colorbarAreaWidth: CGFloat = showsColorbar
                ? (96 + colorbarTrailingGap)
                : 0
            let stageSize = CGSize(
                width: max(1, canvasProxy.size.width - colorbarAreaWidth),
                height: max(1, canvasProxy.size.height - readoutHeight)
            )
            let activeReady = readyContext(stageSize: stageSize)

            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    stageContent(
                        stageSize: stageSize,
                        activeReady: activeReady
                    )
                    .frame(width: stageSize.width, height: stageSize.height)

                    if showsColorbar {
                        let colorbarFrame = activeReady?.frame
                        let bounds = SingleViewerColorbarModel.resolvedBounds(
                            for: colorbarFrame,
                            fallbackMin: activeReady != nil ? model.scaleMin : nil,
                            fallbackMax: activeReady != nil ? model.scaleMax : nil
                        )
                        let channelUnit = model.viewer.selectedChannelInfo(
                            for: activeReady?.file ?? model.selectedFile
                        )?.unit ?? ""
                        let channelName = colorbarFrame?.configuration.channel
                            ?? model.selectedChannel

                        ScreenColorbarView(
                            palette: model.selectedPalette,
                            invert: model.invertPalette,
                            channelName: channelName,
                            channelUnit: channelUnit,
                            vmin: bounds?.vmin,
                            vmax: bounds?.vmax,
                            barHeight: min(240, max(120, stageSize.height * 0.56))
                        )
                        .padding(.trailing, colorbarTrailingGap)
                        .frame(
                            maxHeight: stageSize.height,
                            alignment: .center
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showsReadout {
                    let channelInfo = model.viewer.selectedChannelInfo(
                        for: activeReady?.file ?? model.selectedFile
                    )
                    let readout = SingleViewerHoverReadout.resolve(
                        atViewportPoint: hoverViewportPoint,
                        transform: activeReady?.displayedTransform ?? model.viewerTransform,
                        file: activeReady?.file,
                        frame: activeReady?.frame,
                        renderCoordinator: model.viewer.renderCoordinator,
                        channelName: activeReady?.frame.configuration.channel
                            ?? model.selectedChannel,
                        channelUnit: channelInfo?.unit ?? ""
                    )
                    HoverReadoutBar(readout: readout)
                }
            }
            .frame(width: canvasProxy.size.width, height: canvasProxy.size.height)
            .background(AppTheme.bgStage)
        }
        .background(AppTheme.bgStage)
        .contentShape(Rectangle())
        .onTapGesture {
            (model.hostWindow ?? NSApp.keyWindow)?.makeFirstResponder(nil)
        }
        .onChange(of: model.selectedID) { _, _ in
            clearGesturePreview()
            hoverViewportPoint = nil
        }
        .onChange(of: model.viewer.showsHoverReadout) { _, enabled in
            if !enabled {
                hoverViewportPoint = nil
            }
        }
    }

    @ViewBuilder
    private func stageContent(
        stageSize: CGSize,
        activeReady: ReadyCanvasContext?
    ) -> some View {
        ZStack {
            AppTheme.bgStage

            switch model.browserContentState {
            case .renderReady:
                if let activeReady {
                    readyCanvas(context: activeReady, stageSize: stageSize)
                } else {
                    loadingOrPlaceholderCanvas(availableSize: stageSize)
                }
            case .renderLoading:
                loadingOrPlaceholderCanvas(availableSize: stageSize)
            case .renderFailed(_, let message):
                BrowserStateView(
                    icon: "exclamationmark.octagon",
                    title: "Image Could Not Be Rendered",
                    message: message
                ) {
                    Button("Retry") {
                        model.retrySelectedRender()
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Show in Finder") {
                        model.revealSelectedFileInFinder()
                    }
                    .buttonStyle(.bordered)
                }
            default:
                ProgressView()
            }
        }
        .coordinateSpace(name: SingleViewerStageCoordinateSpace.stage)
        .overlay(alignment: .bottomLeading) {
            if activeReady != nil {
                SingleViewerZoomCapsule(model: model)
                    .background(
                        GeometryReader { capsuleProxy in
                            Color.clear.preference(
                                key: ZoomCapsuleFramePreferenceKey.self,
                                value: capsuleProxy.frame(
                                    in: .named(SingleViewerStageCoordinateSpace.stage)
                                )
                            )
                        }
                    )
                    .padding(AppTheme.Spacing.md)
            }
        }
        .onPreferenceChange(ZoomCapsuleFramePreferenceKey.self) { frame in
            if zoomCapsuleFrameInStage != frame {
                zoomCapsuleFrameInStage = frame
            }
        }
    }

    @ViewBuilder
    private func loadingOrPlaceholderCanvas(availableSize: CGSize) -> some View {
        if let placeholder = model.viewer.transitionPlaceholderImage,
           let file = model.selectedFile {
            placeholderCanvas(
                image: placeholder,
                file: file,
                availableSize: availableSize
            )
        } else if model.viewer.showsDelayedLoadingIndicator {
            renderingLoadingStateView
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private var renderingLoadingStateView: some View {
        BrowserStateView(
            icon: "photo",
            title: "Rendering Image",
            message:
                "Preparing the selected channel "
                + "and statistics.",
            showsProgress: true
        )
    }

    @ViewBuilder
    private func placeholderCanvas(
        image: NSImage,
        file: SXMMetadata,
        availableSize: CGSize
    ) -> some View {
        let viewportSize = Self.viewportSize(in: availableSize)
        ZStack {
            LayerImageView(
                image: image,
                scaling: .aspectFit,
                filter: .linear
            )
            .frame(
                width: viewportSize.width,
                height: viewportSize.height
            )
            .opacity(
                model.viewer.transitionPlaceholderIsPriorFrame
                    ? AppTheme.Opacity.stalePlaceholder
                    : 1.0
            )

            if model.viewer.showsDelayedLoadingIndicator {
                VStack {
                    Spacer()
                    HStack(spacing: AppTheme.Spacing.xs) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Rendering…")
                            .font(AppTheme.Typography.meta.weight(.medium))
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                    .padding(.horizontal, AppTheme.Spacing.md)
                    .padding(.vertical, AppTheme.Spacing.xs)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(AppTheme.borderSubtle, lineWidth: 1)
                    )
                    .padding(.bottom, AppTheme.Spacing.md)
                }
                .allowsHitTesting(false)
            }
        }
        .frame(
            width: viewportSize.width,
            height: viewportSize.height
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Image viewer loading \(file.filename)")
    }

    @ViewBuilder
    private func readyCanvas(
        context: ReadyCanvasContext,
        stageSize: CGSize
    ) -> some View {
        let viewportSize = context.viewportSize
        let imageSize = context.imageSize
        let geometry = context.geometry
        let displayedTransform = context.displayedTransform
        let scaledImageSize = CGSize(
            width: imageSize.width * displayedTransform.scale,
            height: imageSize.height * displayedTransform.scale
        )
        let imageRect = CGRect(
            x: displayedTransform.translation.x,
            y: displayedTransform.translation.y,
            width: scaledImageSize.width,
            height: scaledImageSize.height
        )
        let visibleImageRect = imageRect.intersection(
            CGRect(origin: .zero, size: viewportSize)
        )
        let viewportOriginInStage = CGPoint(
            x: (stageSize.width - viewportSize.width) / 2,
            y: (stageSize.height - viewportSize.height) / 2
        )
        let zoomCapsuleInViewport: CGRect? = zoomCapsuleFrameInStage.isEmpty
            ? nil
            : zoomCapsuleFrameInStage.offsetBy(
                dx: -viewportOriginInStage.x,
                dy: -viewportOriginInStage.y
            )
        let scaleBar = SingleViewerOverlayLayout.resolvedScaleBar(
            for: context.file,
            transform: displayedTransform,
            visibleImageRect: visibleImageRect,
            avoidedRectInViewport: zoomCapsuleInViewport
        )
        let markerCircles = SpectroscopyMarkerLayer.interactiveMarkerCircles(
            model: model,
            file: context.file,
            in: imageRect
        )
        let excludedRects = zoomCapsuleInViewport.map { [$0] } ?? []

        ZStack(alignment: .topLeading) {
            MissingDataBackdrop(tileSize: 10)
                .frame(
                    width: max(1, scaledImageSize.width),
                    height: max(1, scaledImageSize.height)
                )
                .overlay(
                    Rectangle()
                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                )
                .position(x: imageRect.midX, y: imageRect.midY)

            LayerImageView(
                image: context.frame.image,
                scaling: .transform(
                    scale: CGFloat(displayedTransform.scale),
                    translation: CGPoint(
                        x: displayedTransform.translation.x,
                        y: displayedTransform.translation.y
                    )
                ),
                filter: .nearest
            )
            .frame(
                width: viewportSize.width,
                height: viewportSize.height
            )

            SingleViewerInteractionOverlay(
                isEnabled: gestureTransform == nil,
                excludedRects: excludedRects,
                excludedCircles: markerCircles,
                onScrollZoom: { factor, anchor in
                    model.zoomViewer(by: factor, around: anchor)
                },
                onDoubleClick: { anchor in
                    model.toggleViewerFitOrActualSize(around: anchor)
                }
            )
            .frame(
                width: viewportSize.width,
                height: viewportSize.height
            )

            SpectroscopyMarkerLayer(
                model: model,
                file: context.file,
                isInteractive: true,
                rectOverride: imageRect
            )
            .frame(
                width: viewportSize.width,
                height: viewportSize.height
            )
            .zIndex(1)

            if let scaleBar {
                let overlayWidth = CGFloat(scaleBar.screenLengthPoints)
                ScreenScaleBar(scaleBar: scaleBar)
                    .position(
                        x:
                            visibleImageRect.maxX
                            - ScreenScaleBar.edgeInset
                            - overlayWidth / 2,
                        y:
                            visibleImageRect.maxY
                            - ScreenScaleBar.edgeInset
                            - ScreenScaleBar.height / 2
                    )
                    .zIndex(2)
            }
        }
        .frame(
            width: viewportSize.width,
            height: viewportSize.height,
            alignment: .topLeading
        )
        .clipped()
        .contentShape(Rectangle())
        .onContinuousHover(coordinateSpace: .local) { phase in
            guard model.viewer.showsHoverReadout else {
                if hoverViewportPoint != nil {
                    hoverViewportPoint = nil
                }
                return
            }
            switch phase {
            case .active(let location):
                hoverViewportPoint = location
            case .ended:
                hoverViewportPoint = nil
            }
        }
        .simultaneousGesture(
            panGesture(
                startingFrom: displayedTransform
            )
        )
        .simultaneousGesture(
            magnifyGesture(
                startingFrom: displayedTransform
            )
        )
        .onAppear {
            model.reconcileViewerGeometry(
                imageSize: imageSize,
                viewportSize: viewportSize
            )
        }
        .onChange(of: geometry) { _, updated in
            clearGesturePreview()
            model.reconcileViewerGeometry(
                imageSize: updated.imageSize,
                viewportSize: updated.viewportSize
            )
        }
        .onChange(of: context.frame.request.requestID) { _, _ in
            clearGesturePreview()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Image viewer")
        .accessibilityValue(model.viewerZoomLabel)
    }

    private func readyContext(stageSize: CGSize) -> ReadyCanvasContext? {
        guard case .renderReady = model.browserContentState,
              let frame = model.renderedFrame,
              frame.request.fileID == model.selectedID,
              let file = model.selectionController.file(for: frame.request.fileID) else {
            return nil
        }
        let viewportSize = Self.viewportSize(in: stageSize)
        let imageSize = CGSize(
            width: max(1, CGFloat(file.pixels.width)),
            height: max(1, CGFloat(file.pixels.height))
        )
        let geometry = ViewerCanvasGeometry(
            imageSize: imageSize,
            viewportSize: viewportSize
        )
        let displayedTransform = reconciledTransform(
            gestureTransform ?? model.viewerTransform,
            geometry: geometry
        )
        return ReadyCanvasContext(
            frame: frame,
            file: file,
            viewportSize: viewportSize,
            imageSize: imageSize,
            geometry: geometry,
            displayedTransform: displayedTransform
        )
    }

    private static func viewportSize(in stageSize: CGSize) -> CGSize {
        CGSize(
            width: max(1, stageSize.width - 36),
            height: max(1, stageSize.height - 36)
        )
    }

    private func panGesture(
        startingFrom displayedTransform: ViewerTransform
    ) -> some Gesture {
        DragGesture(minimumDistance: 4)
            .onChanged { value in
                if dragStartTransform == nil {
                    dragStartTransform =
                        displayedTransform
                }
                guard var preview =
                    dragStartTransform else {
                    return
                }
                preview.pan(
                    by: ViewerPoint(
                        x: value.translation.width,
                        y: value.translation.height
                    )
                )
                gestureTransform = preview
            }
            .onEnded { _ in
                commitGesturePreview()
            }
    }

    private func magnifyGesture(
        startingFrom displayedTransform: ViewerTransform
    ) -> some Gesture {
        MagnificationGesture(minimumScaleDelta: 0.005)
            .onChanged { value in
                if magnifyStartTransform == nil {
                    magnifyStartTransform =
                        displayedTransform
                }
                guard var preview =
                    magnifyStartTransform else {
                    return
                }
                preview.setCustomScale(
                    preview.scale * Double(value),
                    around: preview.viewportSize.center
                )
                gestureTransform = preview
            }
            .onEnded { _ in
                commitGesturePreview()
            }
    }

    private func reconciledTransform(
        _ transform: ViewerTransform,
        geometry: ViewerCanvasGeometry
    ) -> ViewerTransform {
        var resolved = transform
        resolved.reconcile(
            imageSize: ViewerSize(
                width: geometry.imageSize.width,
                height: geometry.imageSize.height
            ),
            viewportSize: ViewerSize(
                width: geometry.viewportSize.width,
                height: geometry.viewportSize.height
            )
        )
        return resolved
    }

    private func commitGesturePreview() {
        if let gestureTransform {
            model.commitViewerTransform(
                gestureTransform
            )
        }
        clearGesturePreview()
    }

    private func clearGesturePreview() {
        dragStartTransform = nil
        magnifyStartTransform = nil
        gestureTransform = nil
    }
}

private struct SingleViewerZoomCapsule: View {
    let model: AppModel

    private var zoomDisplayText: String {
        if model.viewerTransform.mode == .fit {
            return "Fit"
        }
        let percentage = Int(model.viewerTransform.zoomPercentage.rounded())
        return "\(percentage)%"
    }

    var body: some View {
        HStack(spacing: 2) {
            Button {
                model.zoomViewerOut()
            } label: {
                Image(systemName: "minus")
                    .font(AppTheme.Typography.meta.weight(.semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(ZoomCapsuleButtonStyle())
            .disabled(!model.canZoomViewerOut)
            .help("Zoom Out (⌘−)")
            .accessibilityLabel("Zoom out")

            Button {
                model.toggleViewerFitOrActualSize()
            } label: {
                Text(zoomDisplayText)
                    .font(AppTheme.Typography.meta.weight(.medium).monospacedDigit())
                    .frame(minWidth: 38, minHeight: 24)
                    .padding(.horizontal, AppTheme.Spacing.xs)
            }
            .buttonStyle(ZoomCapsuleButtonStyle())
            .disabled(!model.canAdjustViewerTransform)
            .help(
                model.viewerTransform.mode == .fit
                    ? "Fit (\(Int(model.viewerTransform.zoomPercentage.rounded()))%) — Click for 100%"
                    : "\(zoomDisplayText) — Click for Fit"
            )
            .accessibilityLabel("Zoom level")
            .accessibilityValue(model.viewerZoomLabel)

            Button {
                model.zoomViewerIn()
            } label: {
                Image(systemName: "plus")
                    .font(AppTheme.Typography.meta.weight(.semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(ZoomCapsuleButtonStyle())
            .disabled(!model.canZoomViewerIn)
            .help("Zoom In (⌘=)")
            .accessibilityLabel("Zoom in")

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 2)

            Button {
                model.fitViewer()
            } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(AppTheme.Typography.meta.weight(.medium))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(ZoomCapsuleButtonStyle())
            .disabled(
                !model.canAdjustViewerTransform
                    || model.viewerTransform.mode == .fit
            )
            .help("Zoom to Fit (⌘0)")
            .accessibilityLabel("Zoom to fit")
        }
        .padding(.horizontal, AppTheme.Spacing.xs)
        .padding(.vertical, 3)
        .background(.regularMaterial, in: Capsule())
        .overlay(
            Capsule()
                .stroke(AppTheme.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Zoom controls")
    }
}

private struct ZoomCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(AppTheme.textPrimary)
            .opacity(isEnabled ? 1.0 : AppTheme.Opacity.disabled)
            .background(
                Capsule()
                    .fill(
                        configuration.isPressed
                            ? AppTheme.textPrimary.opacity(AppTheme.Opacity.subtleTint * 1.5)
                            : (isHovered && isEnabled
                                ? AppTheme.textPrimary.opacity(AppTheme.Opacity.hoverTint * 2)
                                : Color.clear)
                    )
            )
            .contentShape(Capsule())
            .onHover { isHovered = $0 }
    }
}

private struct ReadyCanvasContext {
    let frame: CoordinatorRenderedFrame
    let file: SXMMetadata
    let viewportSize: CGSize
    let imageSize: CGSize
    let geometry: ViewerCanvasGeometry
    let displayedTransform: ViewerTransform
}

private struct ViewerCanvasGeometry: Equatable {
    let imageSize: CGSize
    let viewportSize: CGSize
}
