import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

/// A calibrated image annotation: the horizontal bar's width equals the calibrated length.
struct ScreenScaleBar: View {
    let scaleBar: ScaleBar

    nonisolated static let height: CGFloat = 30
    nonisolated static let edgeInset: CGFloat = 14

    var body: some View {
        let barWidth = max(4, CGFloat(scaleBar.screenLengthPoints))
        VStack(spacing: AppTheme.Spacing.xs) {
            Text(scaleBar.label)
                .font(AppTheme.Typography.body.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.45)
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.85), radius: 1.5, x: 0, y: 0.5)
                .shadow(color: .black.opacity(0.45), radius: 3, x: 0, y: 1)

            ZStack(alignment: .bottom) {
                scaleShape(width: barWidth)
                    .stroke(Color.black.opacity(0.75), lineWidth: 4.5)
                scaleShape(width: barWidth)
                    .stroke(Color.white, lineWidth: 2.2)
            }
            .frame(width: barWidth, height: 6)
        }
        .frame(
            width: barWidth,
            height: Self.height,
            alignment: .bottom
        )
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scale bar")
        .accessibilityValue(scaleBar.label)
    }

    private func scaleShape(width: CGFloat) -> Path {
        var path = Path()
        let yBottom: CGFloat = 5.5
        let yTop: CGFloat = 0.5
        let yBar: CGFloat = 4.5
        path.move(to: CGPoint(x: 0.5, y: yTop))
        path.addLine(to: CGPoint(x: 0.5, y: yBottom))
        path.move(to: CGPoint(x: 0.5, y: yBar))
        path.addLine(to: CGPoint(x: max(0.5, width - 0.5), y: yBar))
        path.move(to: CGPoint(x: max(0.5, width - 0.5), y: yTop))
        path.addLine(to: CGPoint(x: max(0.5, width - 0.5), y: yBottom))
        return path
    }
}

/// Collision-safe layout helpers for Single-viewer canvas overlays (`ScreenScaleBar` vs zoom capsule).
enum SingleViewerOverlayLayout {
    static func scaleBarFrame(
        for scaleBar: ScaleBar,
        visibleImageRect: CGRect
    ) -> CGRect {
        let width = max(4, CGFloat(scaleBar.screenLengthPoints))
        let x = visibleImageRect.maxX - ScreenScaleBar.edgeInset - width
        let y = visibleImageRect.maxY - ScreenScaleBar.edgeInset - ScreenScaleBar.height
        return CGRect(x: x, y: y, width: width, height: ScreenScaleBar.height)
    }

    static func resolvedScaleBar(
        for file: SXMMetadata,
        transform: ViewerTransform,
        visibleImageRect: CGRect,
        avoidedRectInViewport: CGRect? = nil
    ) -> ScaleBar? {
        guard let scanRangeX = file.scanRange?.x,
              !visibleImageRect.isNull,
              visibleImageRect.height
                >= ScreenScaleBar.height + 2 * ScreenScaleBar.edgeInset else {
            return nil
        }

        var availableWidth = visibleImageRect.width - 2 * ScreenScaleBar.edgeInset
        if let avoidedRect = avoidedRectInViewport,
           !avoidedRect.isNull,
           !avoidedRect.isEmpty {
            let expandedAvoided = avoidedRect.insetBy(dx: -AppTheme.Spacing.sm, dy: -6)
            let barMinY = visibleImageRect.maxY - ScreenScaleBar.edgeInset - ScreenScaleBar.height
            let barMaxY = visibleImageRect.maxY - ScreenScaleBar.edgeInset
            let verticalOverlap = barMaxY > expandedAvoided.minY && barMinY < expandedAvoided.maxY
            if verticalOverlap {
                let rightEdge = visibleImageRect.maxX - ScreenScaleBar.edgeInset
                let clearanceFromAvoided = rightEdge - expandedAvoided.maxX
                availableWidth = min(availableWidth, clearanceFromAvoided)
            }
        }

        guard availableWidth >= CGFloat(ScaleBar.preferredMinimumScreenLengthPoints),
              let scaleBar = ScaleBar.resolve(
                  scanRangeX: scanRangeX,
                  sourcePixelWidth: file.pixels.width,
                  viewerTransform: transform,
                  availableWidth: availableWidth
              ),
              scaleBar.screenLengthPoints >= ScaleBar.preferredMinimumScreenLengthPoints else {
            return nil
        }

        if let avoidedRect = avoidedRectInViewport,
           !avoidedRect.isNull,
           !avoidedRect.isEmpty {
            let candidateFrame = scaleBarFrame(for: scaleBar, visibleImageRect: visibleImageRect)
            if candidateFrame.intersects(avoidedRect.insetBy(dx: -4, dy: -4)) {
                return nil
            }
        }
        return scaleBar
    }
}

/// Pure LUT bounds and SI formatting model for the screen-only vertical colorbar (U-17).
enum SingleViewerColorbarModel {
    private static let siSupportedUnits: Set<String> = [
        "m", "A", "V", "Hz", "s", "W", "N", "K", "C", "J", "F", "T", "Ω",
    ]

    static func resolvedBounds(
        for frame: CoordinatorRenderedFrame?,
        fallbackMin: Double? = nil,
        fallbackMax: Double? = nil
    ) -> (vmin: Double, vmax: Double)? {
        if let frame {
            switch frame.configuration.scale {
            case .automatic:
                if let lo = frame.automaticScaleMin,
                   let hi = frame.automaticScaleMax,
                   lo.isFinite, hi.isFinite {
                    return (vmin: lo, vmax: hi)
                }
            case .locked(let lockedMin, let lockedMax):
                let lo = lockedMin ?? frame.automaticScaleMin ?? fallbackMin
                let hi = lockedMax ?? frame.automaticScaleMax ?? fallbackMax
                if let lo, let hi, lo.isFinite, hi.isFinite {
                    return (vmin: lo, vmax: hi)
                }
            }
        }
        if let fallbackMin, let fallbackMax,
           fallbackMin.isFinite, fallbackMax.isFinite {
            return (vmin: fallbackMin, vmax: fallbackMax)
        }
        return nil
    }

    static func gradientStops(
        for palette: PaletteName,
        invert: Bool
    ) -> [Gradient.Stop] {
        let stops = PaletteStore.shared.stops(for: palette)
        guard !stops.isEmpty else {
            return [Gradient.Stop(color: .gray, location: 0)]
        }
        if invert {
            return stops.reversed().map { stop in
                Gradient.Stop(
                    color: Color(.sRGB, red: stop.r, green: stop.g, blue: stop.b, opacity: 1),
                    location: 1.0 - stop.position
                )
            }
        }
        return stops.map { stop in
            Gradient.Stop(
                color: Color(.sRGB, red: stop.r, green: stop.g, blue: stop.b, opacity: 1),
                location: stop.position
            )
        }
    }

    static func formatPhysicalValue(
        _ value: Double?,
        unit: String,
        maxFractionDigits: Int = 2
    ) -> String {
        guard let value, value.isFinite else { return "—" }
        let trimmedUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedUnit.isEmpty {
            return ScientificPlotTicks.formatTickValue(value, step: nil)
        }
        if siSupportedUnits.contains(trimmedUnit) {
            return AppTheme.formattedSI(
                value,
                unit: trimmedUnit,
                maxFractionDigits: maxFractionDigits
            )
        }
        return "\(ScientificPlotTicks.formatTickValue(value, step: nil)) \(trimmedUnit)"
    }
}

/// Screen-only vertical LUT colorbar beside the Single viewer canvas (U-17).
struct ScreenColorbarView: View {
    let palette: PaletteName
    let invert: Bool
    let channelName: String
    let channelUnit: String
    let vmin: Double?
    let vmax: Double?
    let barHeight: CGFloat

    private var stops: [Gradient.Stop] {
        SingleViewerColorbarModel.gradientStops(for: palette, invert: invert)
    }

    private var vmaxText: String {
        SingleViewerColorbarModel.formatPhysicalValue(vmax, unit: channelUnit)
    }

    private var midText: String {
        guard let vmin, let vmax, vmin.isFinite, vmax.isFinite else { return "—" }
        return SingleViewerColorbarModel.formatPhysicalValue((vmin + vmax) * 0.5, unit: channelUnit)
    }

    private var vminText: String {
        SingleViewerColorbarModel.formatPhysicalValue(vmin, unit: channelUnit)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
            if !channelName.isEmpty {
                Text(channelName)
                    .font(AppTheme.Typography.meta.weight(.semibold))
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            HStack(alignment: .center, spacing: AppTheme.Spacing.xs) {
                LinearGradient(
                    gradient: Gradient(stops: stops),
                    startPoint: .bottom,
                    endPoint: .top
                )
                .frame(width: 14, height: barHeight)
                .clipShape(AppTheme.Radius.shape(AppTheme.Radius.badge))
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.badge)
                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                )

                VStack(alignment: .leading, spacing: 0) {
                    Text(vmaxText)
                    Spacer(minLength: AppTheme.Spacing.xs)
                    Text(midText)
                    Spacer(minLength: AppTheme.Spacing.xs)
                    Text(vminText)
                }
                .font(AppTheme.Typography.plotAxis.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(height: barHeight, alignment: .leading)
            }
        }
        .padding(AppTheme.Spacing.sm)
        .frame(width: 96, alignment: .leading)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.card)
                .fill(AppTheme.bgCard)
        )
        .overlay(
            AppTheme.Radius.shape(AppTheme.Radius.card)
                .stroke(AppTheme.borderSubtle, lineWidth: 1)
        )
        .help("Screen color scale (not included in PNG exports)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Color scale bar")
        .accessibilityValue(
            channelName.isEmpty
                ? "\(vminText) to \(vmaxText)"
                : "\(channelName), \(vminText) to \(vmaxText)"
        )
    }
}

/// Pure coordinate and processed-sample readout model for the optional hover bar (U-17).
struct SingleViewerHoverReadout: Equatable, Sendable {
    let pixelX: Int?
    let pixelY: Int?
    let physicalX: Double?
    let physicalY: Double?
    let sampleValue: Double?
    let channelName: String
    let channelUnit: String

    var xText: String {
        guard let physicalX, physicalX.isFinite else { return "—" }
        return AppTheme.formattedSI(physicalX, unit: "m")
    }

    var yText: String {
        guard let physicalY, physicalY.isFinite else { return "—" }
        return AppTheme.formattedSI(physicalY, unit: "m")
    }

    var zText: String {
        SingleViewerColorbarModel.formatPhysicalValue(sampleValue, unit: channelUnit)
    }

    var pixelText: String {
        guard let pixelX, let pixelY else { return "—" }
        return "(\(pixelX), \(pixelY))"
    }

    static func empty(channelName: String, channelUnit: String) -> Self {
        SingleViewerHoverReadout(
            pixelX: nil,
            pixelY: nil,
            physicalX: nil,
            physicalY: nil,
            sampleValue: nil,
            channelName: channelName,
            channelUnit: channelUnit
        )
    }

    @MainActor
    static func resolve(
        atViewportPoint viewportPoint: CGPoint?,
        transform: ViewerTransform,
        file: SXMMetadata?,
        frame: CoordinatorRenderedFrame?,
        renderCoordinator: RenderCoordinator,
        channelName: String,
        channelUnit: String
    ) -> Self {
        guard let viewportPoint,
              let file,
              let frame,
              frame.request.fileID == file.id,
              file.pixels.width > 0,
              file.pixels.height > 0,
              let imagePoint = transform.imagePoint(
                  at: ViewerPoint(
                      x: Double(viewportPoint.x),
                      y: Double(viewportPoint.y)
                  )
              ),
              imagePoint.x.isFinite,
              imagePoint.y.isFinite,
              imagePoint.x >= 0,
              imagePoint.y >= 0 else {
            return .empty(channelName: channelName, channelUnit: channelUnit)
        }

        let px = Int(floor(imagePoint.x))
        let py = Int(floor(imagePoint.y))
        guard (0..<file.pixels.width).contains(px),
              (0..<file.pixels.height).contains(py) else {
            return .empty(channelName: channelName, channelUnit: channelUnit)
        }

        let u = imagePoint.x / Double(file.pixels.width)
        let v = imagePoint.y / Double(file.pixels.height)

        var physicalX: Double?
        var physicalY: Double?
        if let range = file.scanRange,
           let offset = file.scanOffset,
           let scanTransform = ScanCoordinateTransform(
               rangeX: range.x,
               rangeY: range.y,
               offsetX: offset.x,
               offsetY: offset.y,
               angleDegrees: file.scanAngle ?? 0,
               scanDirection: file.scanDir
           ),
           let normalized = NormalizedScanCoordinate(u: u, v: v),
           let physical = scanTransform.physicalCoordinate(for: normalized) {
            physicalX = physical.x
            physicalY = physical.y
        }

        let sample = renderCoordinator.processedSample(
            atPixelX: px,
            y: py,
            for: frame.request.processedKey
        )
        let finiteSample: Double? = sample.flatMap { $0.isFinite ? Double($0) : nil }

        return SingleViewerHoverReadout(
            pixelX: px,
            pixelY: py,
            physicalX: physicalX,
            physicalY: physicalY,
            sampleValue: finiteSample,
            channelName: channelName,
            channelUnit: channelUnit
        )
    }
}

/// Compact bottom `(x, y, z)` hover readout strip (U-17, default OFF).
struct HoverReadoutBar: View {
    let readout: SingleViewerHoverReadout

    private var valueLabel: String {
        readout.channelName.isEmpty ? "Z" : readout.channelName
    }

    var body: some View {
        HStack(spacing: AppTheme.Spacing.md) {
            readoutItem(label: "x", value: readout.xText)
            readoutItem(label: "y", value: readout.yText)
            readoutItem(label: valueLabel, value: readout.zText)

            Spacer(minLength: AppTheme.Spacing.sm)

            readoutItem(label: "px", value: readout.pixelText)
        }
        .padding(.horizontal, AppTheme.Spacing.md)
        .frame(height: 28)
        .background(AppTheme.bgRaised)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(AppTheme.borderSubtle)
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Cursor readout")
        .accessibilityValue(
            "x \(readout.xText), y \(readout.yText), \(valueLabel) \(readout.zText), pixel \(readout.pixelText)"
        )
    }

    private func readoutItem(label: String, value: String) -> some View {
        HStack(spacing: AppTheme.Spacing.xs) {
            Text("\(label):")
                .font(AppTheme.Typography.meta)
                .foregroundStyle(AppTheme.textTertiary)
            Text(value)
                .font(AppTheme.Typography.plotAxis.monospacedDigit())
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(1)
        }
    }
}
