import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

struct HistogramView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let model: AppModel
    var isLogY = false
    var channelUnit: String? = nil

    @State private var dragMode: DragMode?

    enum DragMode: Equatable {
        case min
        case max
        case range(offsetMin: Double, offsetMax: Double)
    }

    internal enum ScaleHandleKind: Sendable {
        case minimum
        case maximum
    }

    private let inset = EdgeInsets(top: 10, leading: 40, bottom: 28, trailing: 10)
    private let railGap: CGFloat = 3
    private let railHeight: CGFloat = 6

    private var resolvedUnit: String {
        (channelUnit ?? model.selectedChannelInfo?.unit ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        let stats = model.selectedStats
        let _ = (
            model.selectedPalette,
            model.invertPalette,
            model.scaleMin,
            model.scaleMax,
            isLogY
        )

        GeometryReader { proxy in
            Canvas { context, size in
                drawHistogram(context: &context, size: size)
            }
            .background(
                AppTheme.Radius.shape(AppTheme.Radius.control)
                    .fill(AppTheme.plotCanvasBackground)
            )
            .overlay(
                AppTheme.Radius.shape(AppTheme.Radius.control)
                    .stroke(AppTheme.borderSubtle, lineWidth: 1)
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        handleDrag(value, size: proxy.size)
                    }
                    .onEnded { _ in
                        dragMode = nil
                    }
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Color scale histogram")
            .accessibilityChildren {
                if let stats {
                    handleAccessibilityProxy(kind: .minimum, stats: stats, size: proxy.size)
                    handleAccessibilityProxy(kind: .maximum, stats: stats, size: proxy.size)
                } else {
                    Color.clear
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Histogram")
                        .accessibilityValue("No histogram data")
                }
            }
        }
    }

    // MARK: - Accessibility Proxies (U-10)

    @ViewBuilder
    private func handleAccessibilityProxy(
        kind: ScaleHandleKind,
        stats: HistogramStats,
        size: CGSize
    ) -> some View {
        let plot = plotRect(size)
        let bounds = resolvedHandleBounds(for: stats)
        let value = kind == .minimum ? bounds.lower : bounds.upper
        let clampedValue = min(stats.max, max(stats.min, value))
        let rawX = xForValue(clampedValue, plot: plot, min: stats.min, max: stats.max)
        let handleX = min(plot.maxX, max(plot.minX, rawX))
        let label = kind == .minimum ? "Minimum Color Scale" : "Maximum Color Scale"
        let formattedValue = AppTheme.formattedSI(value, unit: resolvedUnit)

        Color.clear
            .frame(width: 18, height: max(1, plot.height + railGap + railHeight + 6))
            .position(x: handleX, y: plot.midY + (railGap + railHeight) * 0.5)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(formattedValue)
            .accessibilityAdjustableAction { direction in
                adjustScaleHandle(kind, direction: direction, stats: stats)
            }
    }

    private func adjustScaleHandle(
        _ kind: ScaleHandleKind,
        direction: AccessibilityAdjustmentDirection,
        stats: HistogramStats
    ) {
        let bounds = resolvedHandleBounds(for: stats)
        guard let updated = Self.adjustedScaleBounds(
            handle: kind,
            direction: direction,
            currentMin: bounds.lower,
            currentMax: bounds.upper,
            dataMin: stats.min,
            dataMax: stats.max
        ) else {
            return
        }
        model.updateScale(min: updated.min, max: updated.max)
    }

    nonisolated internal static func adjustedScaleBounds(
        handle: ScaleHandleKind,
        direction: AccessibilityAdjustmentDirection,
        currentMin: Double,
        currentMax: Double,
        dataMin: Double,
        dataMax: Double
    ) -> (min: Double, max: Double)? {
        guard currentMin.isFinite,
              currentMax.isFinite,
              dataMin.isFinite,
              dataMax.isFinite,
              dataMax > dataMin else {
            return nil
        }

        let orderedMin = Swift.min(currentMin, currentMax)
        let orderedMax = Swift.max(currentMin, currentMax)
        let dataSpan = dataMax - dataMin
        let step = dataSpan * 0.01
        let minGap = Swift.max(
            1e-30,
            dataSpan * 1e-6,
            Swift.max(abs(orderedMin), abs(orderedMax)) * 1e-12
        )
        let delta: Double
        switch direction {
        case .increment:
            delta = step
        case .decrement:
            delta = -step
        @unknown default:
            return nil
        }

        switch handle {
        case .minimum:
            let upperCeiling = orderedMax - minGap
            let lowerFloor = Swift.min(dataMin, upperCeiling)
            let nextMin = Swift.min(upperCeiling, Swift.max(lowerFloor, orderedMin + delta))
            guard orderedMax > nextMin else { return nil }
            return (min: nextMin, max: orderedMax)

        case .maximum:
            let lowerFloor = orderedMin + minGap
            let upperCeiling = Swift.max(dataMax, lowerFloor)
            let nextMax = Swift.max(lowerFloor, Swift.min(upperCeiling, orderedMax + delta))
            guard nextMax > orderedMin else { return nil }
            return (min: orderedMin, max: nextMax)
        }
    }

    // MARK: - Drawing

    private func drawHistogram(context: inout GraphicsContext, size: CGSize) {
        let axisTextColor = plotColor(AppTheme.NS.plotAxisText)
        guard let stats = model.selectedStats else {
            let emptyText = Text("No histogram")
                .font(AppTheme.Typography.secondary)
                .foregroundColor(axisTextColor)
            context.draw(emptyText, at: CGPoint(x: size.width * 0.5, y: size.height * 0.5))
            return
        }

        let plot = plotRect(size)
        let fullMin = stats.min
        let fullMax = stats.max
        let bounds = resolvedHandleBounds(for: stats)
        let lower = bounds.lower
        let upper = bounds.upper
        let clampedLo = max(fullMin, min(fullMax, lower))
        let clampedHi = max(fullMin, min(fullMax, upper))

        let maxCount = max(1, stats.hist.max() ?? 1)
        let yTicks = Self.yAxisTicks(maxCount: maxCount, isLogY: isLogY)
        let xTicks = Self.xAxisTicks(min: fullMin, max: fullMax)

        drawGrid(
            context: &context,
            plot: plot,
            yTicks: yTicks,
            xTicks: xTicks,
            fullMin: fullMin,
            fullMax: fullMax
        )

        context.drawLayer { clipped in
            clipped.clip(to: Path(plot))
            drawHistogramBars(
                context: &clipped,
                plot: plot,
                stats: stats,
                maxCount: maxCount,
                scaleLower: lower,
                scaleUpper: upper
            )

            let xLo = xForValue(clampedLo, plot: plot, min: fullMin, max: fullMax)
            let xHi = xForValue(clampedHi, plot: plot, min: fullMin, max: fullMax)
            drawClipOverlays(context: &clipped, plot: plot, xLo: xLo, xHi: xHi)
        }

        context.stroke(
            Path(plot),
            with: .color(plotColor(AppTheme.NS.plotBorder)),
            lineWidth: 1
        )

        let xLo = xForValue(clampedLo, plot: plot, min: fullMin, max: fullMax)
        let xHi = xForValue(clampedHi, plot: plot, min: fullMin, max: fullMax)

        let railRect = paletteRailRect(plot: plot)
        drawPaletteRail(
            context: &context,
            railRect: railRect,
            dataMin: fullMin,
            dataMax: fullMax,
            scaleMin: lower,
            scaleMax: upper
        )

        drawAxisLabels(
            context: &context,
            plot: plot,
            railRect: railRect,
            yTicks: yTicks,
            xTicks: xTicks,
            fullMin: fullMin,
            fullMax: fullMax
        )

        let isMinActive = dragMode == .min || isRangeDrag
        let isMaxActive = dragMode == .max || isRangeDrag
        drawScaleHandle(
            context: &context,
            plot: plot,
            railRect: railRect,
            xPos: xLo,
            isActive: isMinActive
        )
        drawScaleHandle(
            context: &context,
            plot: plot,
            railRect: railRect,
            xPos: xHi,
            isActive: isMaxActive
        )

        if let dragMode {
            drawActiveDragBadges(
                context: &context,
                plot: plot,
                dragMode: dragMode,
                lower: lower,
                upper: upper,
                xLo: xLo,
                xHi: xHi
            )
        }
    }

    private var isRangeDrag: Bool {
        if case .range = dragMode { return true }
        return false
    }

    private func drawGrid(
        context: inout GraphicsContext,
        plot: CGRect,
        yTicks: [(fraction: Double, label: String)],
        xTicks: [ScientificAxisTick],
        fullMin: Double,
        fullMax: Double
    ) {
        let gridColor = plotColor(AppTheme.NS.plotMajorGrid)

        for tick in yTicks where tick.fraction > 0 && tick.fraction < 1 {
            let y = plot.maxY - CGFloat(tick.fraction) * plot.height
            var line = Path()
            line.move(to: CGPoint(x: plot.minX, y: y))
            line.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(line, with: .color(gridColor), lineWidth: 1)
        }

        if fullMax > fullMin {
            for tick in xTicks where tick.fraction > 0.02 && tick.fraction < 0.98 {
                let x = plot.minX + CGFloat(tick.fraction) * plot.width
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(line, with: .color(gridColor), lineWidth: 1)
            }
        }
    }

    private func drawHistogramBars(
        context: inout GraphicsContext,
        plot: CGRect,
        stats: HistogramStats,
        maxCount: Int,
        scaleLower: Double,
        scaleUpper: Double
    ) {
        let binCount = stats.hist.count
        guard binCount > 0 else { return }

        let fullMin = stats.min
        let fullMax = stats.max
        let fullSpan = fullMax - fullMin
        let silhouetteColor = plotColor(AppTheme.NS.borderStrong)

        guard fullSpan > 0, fullSpan.isFinite else {
            let color = PaletteStrip.lutColor(
                at: 0.5,
                palette: model.selectedPalette,
                invert: model.invertPalette
            )
            let barWidth = min(12, plot.width * 0.12)
            let barHeight = max(2, plot.height - 4)
            let rect = CGRect(
                x: plot.midX - barWidth * 0.5,
                y: plot.maxY - barHeight,
                width: barWidth,
                height: barHeight
            )
            context.fill(Path(rect), with: .color(color))
            context.stroke(Path(rect), with: .color(silhouetteColor), lineWidth: 1)
            return
        }

        let hasExactEdges = stats.edges.count == binCount + 1
        var silhouette = Path()
        silhouette.move(to: CGPoint(x: plot.minX, y: plot.maxY))

        for idx in 0..<binCount {
            let binMin: Double
            let binMax: Double
            if hasExactEdges {
                binMin = stats.edges[idx]
                binMax = stats.edges[idx + 1]
            } else {
                binMin = fullMin + (Double(idx) / Double(binCount)) * fullSpan
                binMax = fullMin + (Double(idx + 1) / Double(binCount)) * fullSpan
            }

            let x0 = xForValue(binMin, plot: plot, min: fullMin, max: fullMax)
            let x1 = xForValue(binMax, plot: plot, min: fullMin, max: fullMax)
            let rawWidth = max(0.5, x1 - x0)
            let drawWidth = rawWidth > 2.5 ? rawWidth - 0.5 : rawWidth

            let count = stats.hist[idx]
            let fraction = Self.barHeightFraction(
                count: count,
                maxCount: maxCount,
                isLogY: isLogY
            )
            let barHeight = count > 0 ? max(1.5, CGFloat(fraction) * (plot.height - 4)) : 0
            let topY = plot.maxY - barHeight

            if count > 0 {
                let binMid = (binMin + binMax) * 0.5
                let barColor = PaletteStrip.lutColor(
                    forValue: binMid,
                    scaleLower: scaleLower,
                    scaleUpper: scaleUpper,
                    palette: model.selectedPalette,
                    invert: model.invertPalette
                )
                let barRect = CGRect(x: x0, y: topY, width: drawWidth, height: barHeight)
                context.fill(Path(barRect), with: .color(barColor))
            }

            silhouette.addLine(to: CGPoint(x: x0, y: topY))
            silhouette.addLine(to: CGPoint(x: x1, y: topY))
        }

        silhouette.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
        context.stroke(silhouette, with: .color(silhouetteColor), lineWidth: 1)
    }

    private func drawClipOverlays(
        context: inout GraphicsContext,
        plot: CGRect,
        xLo: CGFloat,
        xHi: CGFloat
    ) {
        let clipColor = plotColor(AppTheme.NS.histogramClipOverlay)
        if xLo > plot.minX {
            let leftClip = CGRect(
                x: plot.minX,
                y: plot.minY,
                width: xLo - plot.minX,
                height: plot.height
            )
            context.fill(Path(leftClip), with: .color(clipColor))
        }
        if xHi < plot.maxX {
            let rightClip = CGRect(
                x: xHi,
                y: plot.minY,
                width: plot.maxX - xHi,
                height: plot.height
            )
            context.fill(Path(rightClip), with: .color(clipColor))
        }
    }

    private func drawPaletteRail(
        context: inout GraphicsContext,
        railRect: CGRect,
        dataMin: Double,
        dataMax: Double,
        scaleMin: Double,
        scaleMax: Double
    ) {
        let stops = PaletteStrip.railGradientStops(
            palette: model.selectedPalette,
            invert: model.invertPalette,
            dataMin: dataMin,
            dataMax: dataMax,
            scaleMin: scaleMin,
            scaleMax: scaleMax
        )
        let railPath = Path(roundedRect: railRect, cornerRadius: AppTheme.Radius.badge * 0.5)
        context.fill(
            railPath,
            with: .linearGradient(
                Gradient(stops: stops),
                startPoint: CGPoint(x: railRect.minX, y: railRect.midY),
                endPoint: CGPoint(x: railRect.maxX, y: railRect.midY)
            )
        )
        context.stroke(railPath, with: .color(plotColor(AppTheme.NS.plotBorder)), lineWidth: 0.75)
    }

    private func drawAxisLabels(
        context: inout GraphicsContext,
        plot: CGRect,
        railRect: CGRect,
        yTicks: [(fraction: Double, label: String)],
        xTicks: [ScientificAxisTick],
        fullMin: Double,
        fullMax: Double
    ) {
        let axisTextColor = plotColor(AppTheme.NS.plotAxisText)
        let measureBounds = CGSize(width: plot.width, height: 40)

        // Y-axis count labels (top & bottom anchored first, then intermediate ticks if clear)
        if let maxTick = yTicks.last, let minTick = yTicks.first {
            let maxResolved = resolveAxisText(maxTick.label, color: axisTextColor, context: &context)
            let minResolved = resolveAxisText(minTick.label, color: axisTextColor, context: &context)
            let maxSize = maxResolved.measure(in: measureBounds)
            let minSize = minResolved.measure(in: measureBounds)

            let topY = plot.minY + maxSize.height * 0.5
            let bottomY = plot.maxY - minSize.height * 0.5
            context.draw(maxResolved, at: CGPoint(x: plot.minX - 7, y: topY), anchor: .trailing)
            if abs(bottomY - topY) >= maxSize.height + 2 {
                context.draw(minResolved, at: CGPoint(x: plot.minX - 7, y: bottomY), anchor: .trailing)
            }

            var occupiedRanges: [ClosedRange<CGFloat>] = [
                (topY - maxSize.height * 0.5)...(topY + maxSize.height * 0.5),
                (bottomY - minSize.height * 0.5)...(bottomY + minSize.height * 0.5),
            ]

            for tick in yTicks.dropFirst().dropLast() {
                let y = plot.maxY - CGFloat(tick.fraction) * plot.height
                let resolved = resolveAxisText(tick.label, color: axisTextColor, context: &context)
                let tickSize = resolved.measure(in: measureBounds)
                let halfH = tickSize.height * 0.5 + 2
                let candidateRange = (y - halfH)...(y + halfH)
                guard !occupiedRanges.contains(where: { $0.overlaps(candidateRange) }) else {
                    continue
                }
                occupiedRanges.append(candidateRange)
                context.draw(resolved, at: CGPoint(x: plot.minX - 7, y: y), anchor: .trailing)
            }
        }

        // X-axis physical signal labels (SI-formatted with channel unit)
        let labelY = railRect.maxY + 4
        let unit = resolvedUnit
        let leftLabel = AppTheme.formattedSI(fullMin, unit: unit, maxFractionDigits: 1)
        let rightLabel = AppTheme.formattedSI(fullMax, unit: unit, maxFractionDigits: 1)

        let leftResolved = resolveAxisText(leftLabel, color: axisTextColor, context: &context)
        let rightResolved = resolveAxisText(rightLabel, color: axisTextColor, context: &context)
        let leftSize = leftResolved.measure(in: measureBounds)
        let rightSize = rightResolved.measure(in: measureBounds)

        context.draw(leftResolved, at: CGPoint(x: plot.minX, y: labelY), anchor: .topLeading)

        var occupiedX: [ClosedRange<CGFloat>] = [
            plot.minX...(plot.minX + leftSize.width + 6)
        ]

        if fullMax > fullMin, leftSize.width + 8 + rightSize.width <= plot.width {
            let rightStart = plot.maxX - rightSize.width
            context.draw(rightResolved, at: CGPoint(x: plot.maxX, y: labelY), anchor: .topTrailing)
            occupiedX.append((rightStart - 6)...plot.maxX)

            for tick in xTicks where tick.fraction > 0.12 && tick.fraction < 0.88 {
                let x = plot.minX + CGFloat(tick.fraction) * plot.width
                let tickLabel = AppTheme.formattedSI(tick.value, unit: unit, maxFractionDigits: 1)
                let resolved = resolveAxisText(tickLabel, color: axisTextColor, context: &context)
                let tickSize = resolved.measure(in: measureBounds)
                let halfW = tickSize.width * 0.5 + 4
                let candidateRange = (x - halfW)...(x + halfW)
                guard !occupiedX.contains(where: { $0.overlaps(candidateRange) }) else {
                    continue
                }
                occupiedX.append(candidateRange)
                context.draw(resolved, at: CGPoint(x: x, y: labelY), anchor: .top)
            }
        }
    }

    private func drawScaleHandle(
        context: inout GraphicsContext,
        plot: CGRect,
        railRect: CGRect,
        xPos: CGFloat,
        isActive: Bool
    ) {
        let handleColor = plotColor(AppTheme.NS.histogramHandleStroke)
        let canvasBg = plotColor(AppTheme.NS.plotCanvasBackground)

        var line = Path()
        line.move(to: CGPoint(x: xPos, y: plot.minY))
        line.addLine(to: CGPoint(x: xPos, y: railRect.maxY + 1))
        context.stroke(line, with: .color(handleColor), lineWidth: isActive ? 2.2 : 1.8)

        let diameter: CGFloat = isActive ? 11 : 9.5
        let knob = CGRect(
            x: xPos - diameter * 0.5,
            y: plot.minY + 5 - diameter * 0.5,
            width: diameter,
            height: diameter
        )
        context.fill(Path(ellipseIn: knob), with: .color(handleColor))
        context.stroke(Path(ellipseIn: knob), with: .color(canvasBg), lineWidth: 1.4)
    }

    private func drawActiveDragBadges(
        context: inout GraphicsContext,
        plot: CGRect,
        dragMode: DragMode,
        lower: Double,
        upper: Double,
        xLo: CGFloat,
        xHi: CGFloat
    ) {
        let unit = resolvedUnit
        switch dragMode {
        case .min:
            drawMeasuredBadge(
                context: &context,
                plot: plot,
                label: AppTheme.formattedSI(lower, unit: unit),
                anchorX: xLo,
                yOffset: 13
            )
        case .max:
            drawMeasuredBadge(
                context: &context,
                plot: plot,
                label: AppTheme.formattedSI(upper, unit: unit),
                anchorX: xHi,
                yOffset: 13
            )
        case .range:
            let loBadge = drawMeasuredBadge(
                context: &context,
                plot: plot,
                label: AppTheme.formattedSI(lower, unit: unit),
                anchorX: xLo,
                yOffset: 13
            )
            let hiText = AppTheme.formattedSI(upper, unit: unit)
            let resolvedHi = resolveAxisText(
                hiText,
                color: plotColor(AppTheme.NS.plotAxisText),
                context: &context
            )
            let hiSize = resolvedHi.measure(in: CGSize(width: plot.width, height: 30))
            let hiWidth = hiSize.width + AppTheme.Spacing.sm
            let candidateMinX = min(
                plot.maxX - hiWidth - 2,
                max(plot.minX + 2, xHi - hiWidth * 0.5)
            )
            let yOffset: CGFloat = candidateMinX <= loBadge.maxX + AppTheme.Spacing.xs ? 33 : 13
            drawMeasuredBadge(
                context: &context,
                plot: plot,
                label: hiText,
                anchorX: xHi,
                yOffset: yOffset
            )
        }
    }

    @discardableResult
    private func drawMeasuredBadge(
        context: inout GraphicsContext,
        plot: CGRect,
        label: String,
        anchorX: CGFloat,
        yOffset: CGFloat
    ) -> CGRect {
        let textColor = plotColor(AppTheme.NS.plotAxisText)
        let badgeBg = plotColor(AppTheme.NS.plotBadgeBackground)
        let handleColor = plotColor(AppTheme.NS.histogramHandleStroke)
        let resolved = resolveAxisText(label, color: textColor, context: &context)
        let textSize = resolved.measure(in: CGSize(width: plot.width, height: 30))

        let badgeWidth = min(plot.width - 4, textSize.width + AppTheme.Spacing.sm)
        let badgeHeight = textSize.height + AppTheme.Spacing.xs
        let badgeX = min(
            plot.maxX - badgeWidth - 2,
            max(plot.minX + 2, anchorX - badgeWidth * 0.5)
        )
        let badgeY = min(plot.maxY - badgeHeight - 2, plot.minY + yOffset)
        let rect = CGRect(x: badgeX, y: badgeY, width: badgeWidth, height: badgeHeight)

        let path = Path(roundedRect: rect, cornerRadius: AppTheme.Radius.badge)
        context.fill(path, with: .color(badgeBg))
        context.stroke(path, with: .color(handleColor), lineWidth: 0.9)
        context.draw(resolved, at: CGPoint(x: rect.midX, y: rect.midY), anchor: .center)
        return rect
    }

    private func resolveAxisText(
        _ string: String,
        color: Color,
        context: inout GraphicsContext
    ) -> GraphicsContext.ResolvedText {
        context.resolve(
            Text(string)
                .font(AppTheme.Typography.plotAxis)
                .foregroundColor(color)
        )
    }

    private func plotColor(_ nsColor: NSColor) -> Color {
        AppTheme.resolvedColor(
            nsColor,
            colorScheme: colorScheme,
            contrast: colorSchemeContrast
        )
    }

    // MARK: - Stepless Drag Handling (Zero Debounce)

    private func handleDrag(_ value: DragGesture.Value, size: CGSize) {
        guard let stats = model.selectedStats, stats.max > stats.min else { return }
        let plot = plotRect(size)
        let x = min(plot.maxX, max(plot.minX, value.location.x))
        let fraction = Double((x - plot.minX) / plot.width)
        let dataValue = stats.min + fraction * (stats.max - stats.min)

        let bounds = resolvedHandleBounds(for: stats)
        let lo = bounds.lower
        let hi = bounds.upper
        let clampedLo = max(stats.min, min(stats.max, lo))
        let clampedHi = max(stats.min, min(stats.max, hi))

        if dragMode == nil {
            NSApplication.shared.keyWindow?.makeFirstResponder(nil)
            let minX = xForValue(clampedLo, plot: plot, min: stats.min, max: stats.max)
            let maxX = xForValue(clampedHi, plot: plot, min: stats.min, max: stats.max)
            let distMin = abs(x - minX)
            let distMax = abs(x - maxX)
            if Swift.min(distMin, distMax) < 16 {
                if abs(distMin - distMax) < 1.0 {
                    dragMode = x <= minX ? .min : .max
                } else {
                    dragMode = distMin <= distMax ? .min : .max
                }
            } else if x > minX && x < maxX {
                dragMode = .range(offsetMin: dataValue - lo, offsetMax: dataValue - hi)
            } else {
                dragMode = x < minX ? .min : .max
            }
        }

        let minGap = Swift.max(
            1e-30,
            (stats.max - stats.min) * 1e-6,
            Swift.max(abs(lo), abs(hi)) * 1e-12
        )

        switch dragMode {
        case .min:
            model.updateScale(min: Swift.min(dataValue, hi - minGap), max: hi)
        case .max:
            model.updateScale(min: lo, max: Swift.max(dataValue, lo + minGap))
        case .range(let offsetMin, let offsetMax):
            var newLo = dataValue - offsetMin
            var newHi = dataValue - offsetMax
            let width = Swift.max(minGap, newHi - newLo)
            if newLo < stats.min {
                newLo = stats.min
                newHi = newLo + width
            }
            if newHi > stats.max {
                newHi = stats.max
                newLo = newHi - width
            }
            model.updateScale(min: newLo, max: Swift.max(newLo + minGap, newHi))
        case nil:
            break
        }
    }

    // MARK: - Math & Geometry Helpers

    private func resolvedHandleBounds(for stats: HistogramStats) -> (lower: Double, upper: Double) {
        let rawLo = model.scaleMin ?? stats.p1
        let rawHi = model.scaleMax ?? stats.p99
        return (min(rawLo, rawHi), max(rawLo, rawHi))
    }

    private func plotRect(_ size: CGSize) -> CGRect {
        CGRect(
            x: inset.leading,
            y: inset.top,
            width: max(1, size.width - inset.leading - inset.trailing),
            height: max(1, size.height - inset.top - inset.bottom)
        )
    }

    private func paletteRailRect(plot: CGRect) -> CGRect {
        CGRect(
            x: plot.minX,
            y: plot.maxY + railGap,
            width: plot.width,
            height: railHeight
        )
    }

    private func xForValue(
        _ value: Double,
        plot: CGRect,
        min: Double,
        max: Double
    ) -> CGFloat {
        let span = max - min
        guard span > 0, span.isFinite else { return plot.midX }
        return plot.minX + CGFloat((value - min) / span) * plot.width
    }

    nonisolated internal static func barHeightFraction(
        count: Int,
        maxCount: Int,
        isLogY: Bool
    ) -> Double {
        guard count > 0, maxCount > 0 else { return 0 }
        if !isLogY {
            return Swift.min(1.0, Double(count) / Double(maxCount))
        }
        let denom = log10(Double(maxCount) + 1.0)
        guard denom > 0, denom.isFinite else { return 0 }
        return Swift.min(1.0, log10(Double(count) + 1.0) / denom)
    }

    nonisolated internal static func yAxisTicks(
        maxCount: Int,
        isLogY: Bool
    ) -> [(fraction: Double, label: String)] {
        let clampedMax = max(1, maxCount)
        if !isLogY {
            var ticks: [(fraction: Double, label: String)] = [
                (fraction: 0, label: "0")
            ]
            if clampedMax >= 2 {
                let mid = clampedMax / 2
                ticks.append((
                    fraction: Double(mid) / Double(clampedMax),
                    label: formattedCountTick(mid)
                ))
            }
            ticks.append((fraction: 1.0, label: formattedCountTick(clampedMax)))
            return ticks
        }

        var ticks: [(fraction: Double, label: String)] = [
            (fraction: 0, label: "0")
        ]
        var power = 10
        while power < clampedMax {
            ticks.append((
                fraction: barHeightFraction(count: power, maxCount: clampedMax, isLogY: true),
                label: formattedCountTick(power)
            ))
            if power > Int.max / 10 { break }
            power *= 10
        }
        ticks.append((fraction: 1.0, label: formattedCountTick(clampedMax)))
        return ticks
    }

    nonisolated internal static func xAxisTicks(min: Double, max: Double) -> [ScientificAxisTick] {
        guard min.isFinite, max.isFinite, max > min else { return [] }
        return ScientificPlotTicks.ticks(min: min, max: max, targetCount: 4)
    }

    nonisolated internal static func formattedCountTick(_ count: Int) -> String {
        if count < 1_000 {
            return "\(count)"
        }
        if count < 1_000_000 {
            let scaled = Double(count) / 1_000.0
            return formatCompactCount(scaled, suffix: "k")
        }
        let scaled = Double(count) / 1_000_000.0
        return formatCompactCount(scaled, suffix: "M")
    }

    nonisolated private static func formatCompactCount(_ scaled: Double, suffix: String) -> String {
        let digits = scaled >= 10 ? 0 : 1
        var text = String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), digits, scaled)
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        return "\(text)\(suffix)"
    }
}
