import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

/// Maps spectra on an SXM file or group to canonical `1…N` numbers shared 1:1 by markers and legend rows.
enum SpectroscopyMarkerIndexing {
    @MainActor
    static func indexMap(
        for file: SXMMetadata,
        model: AppModel
    ) -> [SpectroscopyFile.ID: Int] {
        let groups = model.spectrumGroups(for: file)
        let fallback = groups.isEmpty ? model.spectraForMarkers(on: file) : []
        return indexMap(forGroups: groups, fallbackSpectra: fallback)
    }

    static func indexMap(
        forGroups groups: [SpectroscopyGroup],
        fallbackSpectra: [SpectroscopyFile] = []
    ) -> [SpectroscopyFile.ID: Int] {
        let orderedSpectra = groups.isEmpty ? fallbackSpectra : groups.flatMap(\.spectra)
        var mapping: [SpectroscopyFile.ID: Int] = [:]
        mapping.reserveCapacity(orderedSpectra.count)
        var nextIndex = 1
        for spectrum in orderedSpectra {
            if mapping[spectrum.id] == nil {
                mapping[spectrum.id] = nextIndex
                nextIndex += 1
            }
        }
        return mapping
    }
}

struct SpectroscopyMarkerLayer: View {
    let model: AppModel
    let file: SXMMetadata
    var isInteractive = false
    /// Explicit image rect in the layer's coordinate space. When nil the
    /// image is aspect-fit inside the available space (grid thumbnails).
    var rectOverride: CGRect?

    @MainActor
    static func interactiveMarkerCircles(
        model: AppModel,
        file: SXMMetadata,
        in rect: CGRect,
        hitRadius: CGFloat = 15.5
    ) -> [(center: CGPoint, radius: CGFloat)] {
        model.spectraForMarkers(on: file).compactMap { spectrum in
            guard let point = model.normalizedMarkerPosition(for: spectrum, on: file) else {
                return nil
            }
            let center = CGPoint(
                x: rect.minX + point.x * rect.width,
                y: rect.minY + point.y * rect.height
            )
            return (center: center, radius: hitRadius)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let rect = rectOverride ?? imageRect(in: proxy.size)
            let indexMap = SpectroscopyMarkerIndexing.indexMap(for: file, model: model)
            ForEach(model.spectraForMarkers(on: file)) { spectrum in
                let visualStyle = spectrumVisualStyle(
                    for: spectrum
                )
                let markerIndex = indexMap[spectrum.id]
                if let point = model.normalizedMarkerPosition(for: spectrum, on: file) {
                    let center = CGPoint(
                        x: rect.minX + point.x * rect.width,
                        y: rect.minY + point.y * rect.height
                    )
                    if isInteractive {
                        let isFocused =
                            model.singleSpectroscopyState.focusedSpectrumID == spectrum.id
                        Button {
                            model.focusSingleSpectrum(spectrum)
                        } label: {
                            MeasurementMarker(
                                style: visualStyle,
                                isFocused: isFocused,
                                displayIndex: markerIndex
                            )
                        }
                        .buttonStyle(.plain)
                        .frame(width: 30, height: 30)
                        .contentShape(Circle())
                        .position(center)
                        .help(
                            markerIndex.map { "#\($0) · \(spectrum.filename)" }
                                ?? spectrum.filename
                        )
                        .accessibilityLabel(
                            "Focus \(spectrum.filename)"
                        )
                        .accessibilityValue(
                            [
                                markerIndex.map { "Marker \($0)" },
                                spectrumStyleDescription(visualStyle),
                                isFocused ? "Focused spectrum" : "Spectrum marker",
                            ]
                            .compactMap { $0 }
                            .joined(separator: ", ")
                        )
                        .accessibilityAddTraits(
                            isFocused ? .isSelected : []
                        )
                    } else {
                        MeasurementMarker(
                            style: visualStyle,
                            displayIndex: markerIndex,
                            compact: true
                        )
                        .position(center)
                    }
                }
            }
        }
        .allowsHitTesting(isInteractive)
    }

    private func imageRect(in size: CGSize) -> CGRect {
        let aspect = CGFloat(max(1, file.pixels.width)) / CGFloat(max(1, file.pixels.height))
        let available = CGRect(origin: .zero, size: size)
        let width: CGFloat
        let height: CGFloat
        if available.width / max(available.height, 1) > aspect {
            height = available.height
            width = height * aspect
        } else {
            width = available.width
            height = width / aspect
        }
        return CGRect(
            x: available.midX - width / 2,
            y: available.midY - height / 2,
            width: width,
            height: height
        )
    }
}

struct MeasurementMarker: View {
    @Environment(\.colorScheme) private var colorScheme
    let style: SpectrumVisualStyle
    var isFocused = false
    var displayIndex: Int? = nil
    var compact = false

    var body: some View {
        let color = spectrumColor(style, for: colorScheme)
        let foreground = spectrumContrastForeground(style, for: colorScheme)
        let diameter: CGFloat = {
            if displayIndex != nil {
                if compact {
                    return 13
                }
                return isFocused ? 19 : 16
            }
            return isFocused ? 12 : 9.5
        }()

        ZStack {
            if isFocused {
                Circle()
                    .stroke(color.opacity(AppTheme.Opacity.focusHalo), lineWidth: 2)
                    .frame(width: diameter + 6, height: diameter + 6)
            }
            Circle()
                .fill(color)
                .overlay(
                    Circle()
                        .stroke(
                            Color.white.opacity(0.95),
                            lineWidth: isFocused ? 1.8 : 1.3
                        )
                )
                .overlay {
                    if let displayIndex {
                        Text("\(displayIndex)")
                            .font(
                                .system(
                                    size: compact ? 8 : (isFocused ? 10 : 9),
                                    weight: .bold
                                )
                                .monospacedDigit()
                            )
                            .foregroundStyle(foreground)
                            .minimumScaleFactor(0.6)
                            .lineLimit(1)
                            .padding(.horizontal, 1.5)
                    }
                }
                .frame(width: diameter, height: diameter)
                .shadow(color: .black.opacity(0.55), radius: 1.5)
        }
        // Keep the click target comfortable without covering more image data.
        .frame(width: 30, height: 30)
        .contentShape(Circle())
    }
}

struct SpectroscopyPlotCard: View, Equatable {
    let model: AppModel
    let presentation: PresentedSpectroscopyGroup

    private var group: SpectroscopyGroup {
        presentation.group
    }

    var body: some View {
        let context = model.resolvedPlotContext(for: presentation)

        VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
            SpectroscopyPlotView(
                group: context.group,
                spectra: context.visibleSpectra,
                xColumn: context.xColumn,
                yColumn: context.yColumn,
                showsHoverCrosshair: false,
                curveErrors: context.curveErrors
            )
            .equatable()
            .id(
                "\(presentation.renderID)|"
                    + "\(context.xColumn)|"
                    + "\(context.yColumn)"
            )
            .aspectRatio(1, contentMode: .fit)
            .clipShape(AppTheme.Radius.shape(AppTheme.Radius.control))
            .overlay(
                AppTheme.Radius.shape(AppTheme.Radius.control)
                    .stroke(AppTheme.borderSubtle, lineWidth: 1)
            )

            Text(context.group.title)
                .font(AppTheme.Typography.secondary.weight(.medium))
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(1)

            HStack {
                Text(context.group.kind.label)
                    .lineLimit(1)
                Spacer()
                Text(presentation.visibleCurveCountText)
                    .monospacedDigit()
            }
            .font(AppTheme.Typography.meta)
            .foregroundStyle(AppTheme.textSecondary)
        }
        .padding(AppTheme.Spacing.sm)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.card)
                .fill(AppTheme.bgCard)
        )
        .overlay(
            AppTheme.Radius.shape(AppTheme.Radius.card)
                .stroke(AppTheme.borderSubtle, lineWidth: 1)
        )
        .help(
            context.errorMessages.isEmpty
                ? "\(context.group.title) for \(context.group.sxmFilename)"
                : "\(context.group.title) for \(context.group.sxmFilename)\n"
                    + context.errorMessages.joined(separator: "\n")
        )
        .task(id: context.loadTaskID) {
            guard context.loadTaskID != nil else { return }
            await model.ensureCurvesLoaded(for: group)
        }
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model
            && lhs.presentation.renderID == rhs.presentation.renderID
            && lhs.presentation.group.title == rhs.presentation.group.title
            && lhs.presentation.group.availableColumns == rhs.presentation.group.availableColumns
            && lhs.presentation.visibleSpectra.elementsEqual(rhs.presentation.visibleSpectra) {
                $0.id == $1.id
                    && $0.modifiedTime == $1.modifiedTime
                    && $0.curve.id == $1.curve.id
                    && $0.curve.isDataLoaded == $1.curve.isDataLoaded
            }
    }
}

private struct PlotSeriesEntry {
    let spectrum: SpectroscopyFile
    let x: [Double]
    let y: [Double]
}

private struct PlotRanges: Equatable {
    let xMin: Double
    let xMax: Double
    let yMin: Double
    let yMax: Double

    var tuple: (xMin: Double, xMax: Double, yMin: Double, yMax: Double) {
        (xMin, xMax, yMin, yMax)
    }
}

struct SpectroscopyPlotView: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast)
    private var colorSchemeContrast

    internal enum PlotLoadStatus: Equatable {
        case ready
        case loading(pendingCount: Int, hasLoadedCurves: Bool)
        case failed(messages: [String], hasLoadedCurves: Bool)
    }

    internal struct HoveredSample: Equatable {
        let spectrumID: SpectroscopyFile.ID
        let spectrumFilename: String
        let style: SpectrumVisualStyle
        let xValue: Double
        let yValue: Double
        let plotPoint: CGPoint
    }

    let group: SpectroscopyGroup
    let spectra: [SpectroscopyFile]
    let xColumn: String
    let yColumn: String
    var focusedSpectrumID: SpectroscopyFile.ID? = nil
    var liveResizing = false
    var showsHoverCrosshair = true
    var curveErrors: [SpectroscopyFile.ID: String] = [:]

    private let inset = EdgeInsets(
        top: AppTheme.Spacing.lg,
        leading: 70,
        bottom: 42,
        trailing: 14
    )

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.group.renderID == rhs.group.renderID
            && lhs.xColumn == rhs.xColumn
            && lhs.yColumn == rhs.yColumn
            && lhs.focusedSpectrumID == rhs.focusedSpectrumID
            && lhs.liveResizing == rhs.liveResizing
            && lhs.showsHoverCrosshair == rhs.showsHoverCrosshair
            && lhs.curveErrors == rhs.curveErrors
            && lhs.spectra.elementsEqual(rhs.spectra) {
                $0.id == $1.id
                    && $0.modifiedTime == $1.modifiedTime
                    && $0.curve.id == $1.curve.id
                    && $0.curve.isDataLoaded == $1.curve.isDataLoaded
            }
    }

    internal static func resolveLoadStatus(
        spectra: [SpectroscopyFile],
        curveErrors: [SpectroscopyFile.ID: String]
    ) -> PlotLoadStatus {
        var loadedCount = 0
        var pendingCount = 0
        var errors: [String] = []
        for spectrum in spectra {
            if spectrum.curve.isDataLoaded {
                loadedCount += 1
            } else if let error = curveErrors[spectrum.id] {
                errors.append(error)
            } else {
                pendingCount += 1
            }
        }
        let hasLoaded = loadedCount > 0
        if pendingCount > 0 {
            return .loading(pendingCount: pendingCount, hasLoadedCurves: hasLoaded)
        }
        if !errors.isEmpty {
            return .failed(messages: errors, hasLoadedCurves: hasLoaded)
        }
        return .ready
    }

    private var loadStatus: PlotLoadStatus {
        Self.resolveLoadStatus(spectra: spectra, curveErrors: curveErrors)
    }

    private func resolvedSeriesEntries() -> [PlotSeriesEntry] {
        guard let indices = group.resolvedColumnIndices(xColumn: xColumn, yColumn: yColumn) else {
            return []
        }
        var entries: [PlotSeriesEntry] = []
        entries.reserveCapacity(spectra.count)
        for spectrum in spectra where spectrum.curve.isDataLoaded {
            if let series = group.columnSeries(
                for: spectrum,
                xIndex: indices.xIndex,
                yIndex: indices.yIndex
            ) {
                entries.append(PlotSeriesEntry(spectrum: spectrum, x: series.x, y: series.y))
            }
        }
        return entries
    }

    var body: some View {
        let seriesEntries = resolvedSeriesEntries()
        let ranges = Self.dataRanges(forSeries: seriesEntries)

        ZStack {
            SpectroscopyPlotCurvesCanvas(
                groupRenderID: group.renderID,
                spectra: spectra,
                seriesEntries: seriesEntries,
                ranges: ranges,
                xColumn: xColumn,
                yColumn: yColumn,
                focusedSpectrumID: focusedSpectrumID,
                liveResizing: liveResizing,
                inset: inset,
                colorScheme: colorScheme,
                colorSchemeContrast: colorSchemeContrast
            )
            .equatable()

            if showsHoverCrosshair && !liveResizing {
                SpectroscopyPlotCrosshairOverlay(
                    seriesEntries: seriesEntries,
                    ranges: ranges,
                    xColumn: xColumn,
                    yColumn: yColumn,
                    focusedSpectrumID: focusedSpectrumID,
                    inset: inset,
                    colorScheme: colorScheme,
                    colorSchemeContrast: colorSchemeContrast
                )
            }

            statusOverlay
        }
        .background(AppTheme.plotCanvasBackground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            "\(group.title) spectroscopy plot"
        )
        .accessibilityValue(plotAccessibilityValue)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        switch loadStatus {
        case .ready:
            EmptyView()
        case .loading(let pendingCount, let hasLoadedCurves):
            if !hasLoadedCurves {
                HStack(spacing: AppTheme.Spacing.xs) {
                    ProgressView()
                        .controlSize(.small)
                    Text(
                        pendingCount == 1
                            ? "Loading curve…"
                            : "Loading \(pendingCount) curves…"
                    )
                    .font(AppTheme.Typography.meta.weight(.medium))
                    .foregroundStyle(AppTheme.textSecondary)
                }
                .padding(.horizontal, AppTheme.Spacing.md)
                .padding(.vertical, AppTheme.Spacing.xs)
                .background(
                    .regularMaterial,
                    in: AppTheme.Radius.shape(AppTheme.Radius.control)
                )
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                )
                .allowsHitTesting(false)
            } else {
                cornerStatusPill {
                    HStack(spacing: AppTheme.Spacing.xs) {
                        ProgressView()
                            .controlSize(.mini)
                        Text("Loading \(pendingCount)…")
                            .font(AppTheme.Typography.meta)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }
        case .failed(let errors, let hasLoadedCurves):
            if !hasLoadedCurves {
                VStack(spacing: AppTheme.Spacing.xs) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .foregroundStyle(AppTheme.statusWarn)
                    Text("Curve data unavailable")
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                    if let firstError = errors.first {
                        Text(
                            errors.count > 1
                                ? "\(firstError) (+\(errors.count - 1) more)"
                                : firstError
                        )
                        .font(AppTheme.Typography.meta)
                        .foregroundStyle(AppTheme.textSecondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.md)
                .padding(.vertical, AppTheme.Spacing.sm)
                .background(
                    .regularMaterial,
                    in: AppTheme.Radius.shape(AppTheme.Radius.control)
                )
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                )
                .padding(.horizontal, AppTheme.Spacing.lg)
                .allowsHitTesting(false)
            } else {
                cornerStatusPill {
                    HStack(spacing: AppTheme.Spacing.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(AppTheme.Typography.meta)
                            .foregroundStyle(AppTheme.statusWarn)
                        Text(
                            errors.count == 1
                                ? "1 curve failed"
                                : "\(errors.count) curves failed"
                        )
                        .font(AppTheme.Typography.meta)
                        .foregroundStyle(AppTheme.textSecondary)
                    }
                }
            }
        }
    }

    private func cornerStatusPill<Content: View>(
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack {
            HStack {
                Spacer()
                content()
                    .padding(.horizontal, AppTheme.Spacing.sm)
                    .padding(.vertical, AppTheme.Spacing.xs)
                    .background(.regularMaterial, in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(AppTheme.borderSubtle, lineWidth: 1)
                    )
            }
            Spacer()
        }
        .padding(.top, inset.top + AppTheme.Spacing.xs)
        .padding(.trailing, inset.trailing + AppTheme.Spacing.xs)
        .allowsHitTesting(false)
    }

    nonisolated internal static func nearestSample(
        at hoverPoint: CGPoint,
        plot: CGRect,
        ranges: (xMin: Double, xMax: Double, yMin: Double, yMax: Double),
        group: SpectroscopyGroup,
        spectra: [SpectroscopyFile],
        focusedSpectrumID: SpectroscopyFile.ID?,
        xColumn: String,
        yColumn: String
    ) -> HoveredSample? {
        guard let indices = group.resolvedColumnIndices(xColumn: xColumn, yColumn: yColumn) else {
            return nil
        }
        var entries: [PlotSeriesEntry] = []
        entries.reserveCapacity(spectra.count)
        for spectrum in spectra {
            if let series = group.columnSeries(
                for: spectrum,
                xIndex: indices.xIndex,
                yIndex: indices.yIndex
            ) {
                entries.append(PlotSeriesEntry(spectrum: spectrum, x: series.x, y: series.y))
            }
        }
        return nearestSample(
            at: hoverPoint,
            plot: plot,
            ranges: ranges,
            seriesEntries: entries,
            focusedSpectrumID: focusedSpectrumID
        )
    }

    nonisolated fileprivate static func nearestSample(
        at hoverPoint: CGPoint,
        plot: CGRect,
        ranges: (xMin: Double, xMax: Double, yMin: Double, yMax: Double),
        seriesEntries: [PlotSeriesEntry],
        focusedSpectrumID: SpectroscopyFile.ID?
    ) -> HoveredSample? {
        guard plot.width > 0, plot.height > 0 else { return nil }
        let xSpan = max(1e-30, ranges.xMax - ranges.xMin)
        let ySpan = max(1e-30, ranges.yMax - ranges.yMin)

        let candidates: [PlotSeriesEntry]
        if let focusedSpectrumID,
           let focused = seriesEntries.first(where: { $0.spectrum.id == focusedSpectrumID }),
           focused.spectrum.curve.isDataLoaded {
            candidates = [focused]
        } else {
            candidates = seriesEntries
        }

        var best: HoveredSample?
        var bestDistanceSquared = Double.infinity

        for entry in candidates {
            let spectrum = entry.spectrum
            let count = min(entry.x.count, entry.y.count)
            let style = spectrumVisualStyle(for: spectrum)

            for index in 0..<count {
                let xValue = entry.x[index]
                let yValue = entry.y[index]
                guard xValue.isFinite, yValue.isFinite else { continue }
                let px = plot.minX
                    + CGFloat((xValue - ranges.xMin) / xSpan) * plot.width
                let py = plot.maxY
                    - CGFloat((yValue - ranges.yMin) / ySpan) * plot.height
                let dx = Double(px - hoverPoint.x)
                let dy = Double(py - hoverPoint.y)
                let distSq = dx * dx + dy * dy
                if distSq < bestDistanceSquared {
                    bestDistanceSquared = distSq
                    best = HoveredSample(
                        spectrumID: spectrum.id,
                        spectrumFilename: spectrum.filename,
                        style: style,
                        xValue: xValue,
                        yValue: yValue,
                        plotPoint: CGPoint(x: px, y: py)
                    )
                }
            }
        }
        return best
    }

    nonisolated internal static func extractedPhysicalUnit(from columnName: String) -> String {
        var working = columnName.trimmingCharacters(in: .whitespacesAndNewlines)
        while working.hasSuffix(")"), let openIndex = working.lastIndex(of: "(") {
            let closeIndex = working.index(before: working.endIndex)
            let inner = String(working[working.index(after: openIndex)..<closeIndex])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inner.isEmpty,
               inner.allSatisfy(\.isNumber) {
                // Strip deduplication suffix like "(2)" and inspect the preceding unit group.
                working = String(working[..<openIndex])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                continue
            }
            return inner
        }
        return ""
    }

    nonisolated internal static func formattedCoordinateValue(
        _ value: Double,
        columnName: String
    ) -> String {
        guard value.isFinite else { return "—" }
        let unit = extractedPhysicalUnit(from: columnName)
        return SingleViewerColorbarModel.formatPhysicalValue(
            value,
            unit: unit,
            maxFractionDigits: 2
        )
    }

    internal static func curvePath(
        series: (x: [Double], y: [Double]),
        plot: CGRect,
        ranges: (xMin: Double, xMax: Double, yMin: Double, yMax: Double),
        liveResizing: Bool = false
    ) -> Path {
        let count = min(series.x.count, series.y.count)
        let xSpan = max(1e-30, ranges.xMax - ranges.xMin)
        let ySpan = max(1e-30, ranges.yMax - ranges.yMin)
        var path = Path()
        var didMove = false
        func addPoint(_ xValue: Double, _ yValue: Double) {
            guard xValue.isFinite, yValue.isFinite else {
                didMove = false
                return
            }
            let x = plot.minX
                + CGFloat((xValue - ranges.xMin) / xSpan) * plot.width
            let y = plot.maxY
                - CGFloat((yValue - ranges.yMin) / ySpan) * plot.height
            let point = CGPoint(x: x, y: y)
            if didMove {
                path.addLine(to: point)
            } else {
                path.move(to: point)
                didMove = true
            }
        }

        let targetPoints = liveResizing
            ? max(2, Int(plot.width / 2))
            : max(128, Int(ceil(plot.width * 1.5)))
        guard count > targetPoints * 2 else {
            for index in 0..<count {
                addPoint(series.x[index], series.y[index])
            }
            return path
        }

        // Min/max decimation preserves peaks while cutting stroke work,
        // both during live resize and on large settled curves.
        let bucketCount = max(1, targetPoints)
        let bucketSize = max(1, count / bucketCount)
        var index = 0
        while index < count {
            let end = min(index + bucketSize, count)
            var lowest = Double.infinity
            var highest = -Double.infinity
            var lowestX = 0.0
            var highestX = 0.0
            var lowestIndex = -1
            var highestIndex = -1
            for sample in index..<end {
                let x = series.x[sample]
                let y = series.y[sample]
                guard x.isFinite, y.isFinite else { continue }
                if y < lowest {
                    lowest = y
                    lowestX = x
                    lowestIndex = sample
                }
                if y > highest {
                    highest = y
                    highestX = x
                    highestIndex = sample
                }
            }
            if lowest.isFinite {
                if lowestIndex < highestIndex {
                    addPoint(lowestX, lowest)
                    addPoint(highestX, highest)
                } else if highestIndex < lowestIndex {
                    addPoint(highestX, highest)
                    addPoint(lowestX, lowest)
                } else {
                    addPoint(lowestX, lowest)
                }
            } else {
                didMove = false
            }
            index = end
        }
        return path
    }

    private var plotAccessibilityValue: String {
        let curveText = spectra.count == 1
            ? "1 visible curve"
            : "\(spectra.count) visible curves"
        let focusedText: String
        if let focusedSpectrum = spectra.first(where: {
            $0.id == focusedSpectrumID
        }) {
            focusedText = ", focused \(focusedSpectrum.filename)"
        } else {
            focusedText = ""
        }
        let curveDetails = spectra.prefix(18).map {
            "\($0.filename), "
                + spectrumStyleDescription(for: $0)
        }.joined(separator: "; ")
        var statusSuffix = ""
        switch loadStatus {
        case .ready:
            break
        case .loading(let pendingCount, _):
            statusSuffix = ", loading \(pendingCount) curve\(pendingCount == 1 ? "" : "s")"
        case .failed(let messages, _):
            statusSuffix = ", load error: \(messages.joined(separator: "; "))"
        }
        return "X axis \(xColumn), Y axis \(yColumn), "
            + curveText
            + ". Curves: \(curveDetails)"
            + focusedText
            + statusSuffix
    }

    internal static func dataRanges(
        for spectra: [SpectroscopyFile],
        in group: SpectroscopyGroup,
        xColumn: String,
        yColumn: String
    ) -> (xMin: Double, xMax: Double, yMin: Double, yMax: Double) {
        guard let indices = group.resolvedColumnIndices(xColumn: xColumn, yColumn: yColumn) else {
            return dataRanges(forSeries: []).tuple
        }
        var entries: [PlotSeriesEntry] = []
        entries.reserveCapacity(spectra.count)
        for spectrum in spectra {
            if let series = group.columnSeries(
                for: spectrum,
                xIndex: indices.xIndex,
                yIndex: indices.yIndex
            ) {
                entries.append(PlotSeriesEntry(spectrum: spectrum, x: series.x, y: series.y))
            }
        }
        return dataRanges(forSeries: entries).tuple
    }

    fileprivate static func dataRanges(forSeries seriesList: [PlotSeriesEntry]) -> PlotRanges {
        var xMin = Double.infinity
        var xMax = -Double.infinity
        var yMin = Double.infinity
        var yMax = -Double.infinity
        var hasX = false
        var hasY = false
        for entry in seriesList {
            let count = min(entry.x.count, entry.y.count)
            for index in 0..<count {
                let x = entry.x[index]
                let y = entry.y[index]
                if x.isFinite {
                    xMin = Swift.min(xMin, x)
                    xMax = Swift.max(xMax, x)
                    hasX = true
                }
                if y.isFinite {
                    yMin = Swift.min(yMin, y)
                    yMax = Swift.max(yMax, y)
                    hasY = true
                }
            }
        }
        let resolvedXMin = hasX ? xMin : 0
        var resolvedXMax = hasX ? xMax : 1
        var resolvedYMin = hasY ? yMin : 0
        var resolvedYMax = hasY ? yMax : 1
        if resolvedXMax <= resolvedXMin {
            resolvedXMax = resolvedXMin + 1
        }
        if resolvedYMax <= resolvedYMin {
            resolvedYMax = resolvedYMin + 1
        }
        let yPad = (resolvedYMax - resolvedYMin) * 0.06
        resolvedYMin -= yPad
        resolvedYMax += yPad
        return PlotRanges(xMin: resolvedXMin, xMax: resolvedXMax, yMin: resolvedYMin, yMax: resolvedYMax)
    }
}

private struct SpectroscopyPlotCurvesCanvas: View, Equatable {
    let groupRenderID: String
    let spectra: [SpectroscopyFile]
    let seriesEntries: [PlotSeriesEntry]
    let ranges: PlotRanges
    let xColumn: String
    let yColumn: String
    let focusedSpectrumID: SpectroscopyFile.ID?
    let liveResizing: Bool
    let inset: EdgeInsets
    let colorScheme: ColorScheme
    let colorSchemeContrast: ColorSchemeContrast

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.groupRenderID == rhs.groupRenderID
            && lhs.xColumn == rhs.xColumn
            && lhs.yColumn == rhs.yColumn
            && lhs.focusedSpectrumID == rhs.focusedSpectrumID
            && lhs.liveResizing == rhs.liveResizing
            && lhs.ranges == rhs.ranges
            && lhs.colorScheme == rhs.colorScheme
            && lhs.colorSchemeContrast == rhs.colorSchemeContrast
            && lhs.spectra.elementsEqual(rhs.spectra) {
                $0.id == $1.id
                    && $0.modifiedTime == $1.modifiedTime
                    && $0.curve.id == $1.curve.id
                    && $0.curve.isDataLoaded == $1.curve.isDataLoaded
            }
    }

    var body: some View {
        Canvas { context, size in
            drawPlot(context: &context, size: size)
        }
    }

    private func resolvedThemeColor(_ dynamicColor: NSColor) -> Color {
        AppTheme.resolvedColor(
            dynamicColor,
            colorScheme: colorScheme,
            contrast: colorSchemeContrast
        )
    }

    private func drawPlot(context: inout GraphicsContext, size: CGSize) {
        let plot = CGRect(
            x: inset.leading,
            y: inset.top,
            width: max(1, size.width - inset.leading - inset.trailing),
            height: max(1, size.height - inset.top - inset.bottom)
        )

        context.fill(
            Path(CGRect(origin: .zero, size: size)),
            with: .color(resolvedThemeColor(AppTheme.NS.plotCanvasBackground))
        )

        let tupleRanges = ranges.tuple
        drawGridAndTicks(context: &context, plot: plot, ranges: tupleRanges)
        drawFrame(context: &context, plot: plot)
        drawCurves(context: &context, plot: plot, ranges: tupleRanges)

        let axisColor = resolvedThemeColor(AppTheme.NS.plotAxisText)
        context.draw(
            Text(xColumn)
                .font(AppTheme.Typography.meta.weight(.medium))
                .foregroundColor(axisColor),
            at: CGPoint(x: plot.midX, y: size.height - 12),
            anchor: .center
        )
        var yLabelContext = context
        yLabelContext.translateBy(x: 11, y: plot.midY)
        yLabelContext.rotate(by: .degrees(-90))
        yLabelContext.draw(
            Text(yColumn)
                .font(AppTheme.Typography.meta.weight(.medium))
                .foregroundColor(axisColor),
            at: .zero,
            anchor: .center
        )
    }

    private func drawFrame(context: inout GraphicsContext, plot: CGRect) {
        context.stroke(
            Path(plot),
            with: .color(resolvedThemeColor(AppTheme.NS.plotBorder)),
            lineWidth: 1
        )
    }

    private func drawGridAndTicks(
        context: inout GraphicsContext,
        plot: CGRect,
        ranges: (xMin: Double, xMax: Double, yMin: Double, yMax: Double)
    ) {
        let tickLength: CGFloat = 4
        let gridColor = resolvedThemeColor(AppTheme.NS.plotMajorGrid)
        let zeroColor = resolvedThemeColor(AppTheme.NS.plotZeroLine)
        let axisTextColor = resolvedThemeColor(AppTheme.NS.plotAxisText)
        let borderColor = resolvedThemeColor(AppTheme.NS.plotBorder)

        let xTicks = ScientificPlotTicks.ticks(
            min: ranges.xMin,
            max: ranges.xMax,
            targetCount: plot.width >= 220 ? 5 : 4
        )
        var lastDrawnXSpan: (center: CGFloat, halfWidth: CGFloat)?
        for tick in xTicks {
            let x = plot.minX + CGFloat(tick.fraction) * plot.width
            let isZero = tick.value == 0
            var gridLine = Path()
            gridLine.move(to: CGPoint(x: x, y: plot.minY))
            gridLine.addLine(to: CGPoint(x: x, y: plot.maxY))
            context.stroke(
                gridLine,
                with: .color(isZero ? zeroColor : gridColor),
                lineWidth: isZero ? 1.0 : 0.8
            )

            var tickPath = Path()
            tickPath.move(to: CGPoint(x: x, y: plot.maxY))
            tickPath.addLine(to: CGPoint(x: x, y: plot.maxY - tickLength))
            context.stroke(tickPath, with: .color(borderColor), lineWidth: 0.9)

            let tickText = Text(tick.label)
                .font(AppTheme.Typography.plotAxis.monospacedDigit())
                .foregroundColor(axisTextColor)
            let resolved = context.resolve(tickText)
            let measured = resolved.measure(in: CGSize(width: plot.width, height: 24))
            let halfWidth = measured.width * 0.5
            if let prev = lastDrawnXSpan,
               abs(x - prev.center) < prev.halfWidth + halfWidth + AppTheme.Spacing.sm {
                continue
            }
            lastDrawnXSpan = (x, halfWidth)
            context.draw(
                resolved,
                at: CGPoint(x: x, y: plot.maxY + 7),
                anchor: .top
            )
        }

        let yTicks = ScientificPlotTicks.ticks(
            min: ranges.yMin,
            max: ranges.yMax,
            targetCount: plot.height >= 170 ? 5 : 4
        )
        var lastDrawnYSpan: (center: CGFloat, halfHeight: CGFloat)?
        for tick in yTicks {
            let y = plot.maxY - CGFloat(tick.fraction) * plot.height
            let isZero = tick.value == 0
            var gridLine = Path()
            gridLine.move(to: CGPoint(x: plot.minX, y: y))
            gridLine.addLine(to: CGPoint(x: plot.maxX, y: y))
            context.stroke(
                gridLine,
                with: .color(isZero ? zeroColor : gridColor),
                lineWidth: isZero ? 1.0 : 0.8
            )

            var tickPath = Path()
            tickPath.move(to: CGPoint(x: plot.minX, y: y))
            tickPath.addLine(to: CGPoint(x: plot.minX + tickLength, y: y))
            context.stroke(tickPath, with: .color(borderColor), lineWidth: 0.9)

            let tickText = Text(tick.label)
                .font(AppTheme.Typography.plotAxis.monospacedDigit())
                .foregroundColor(axisTextColor)
            let resolved = context.resolve(tickText)
            let measured = resolved.measure(in: CGSize(width: inset.leading, height: 24))
            let halfHeight = measured.height * 0.5
            if let prev = lastDrawnYSpan,
               abs(y - prev.center) < prev.halfHeight + halfHeight + AppTheme.Spacing.xs {
                continue
            }
            lastDrawnYSpan = (y, halfHeight)
            context.draw(
                resolved,
                at: CGPoint(x: plot.minX - 6, y: y),
                anchor: .trailing
            )
        }
    }

    private func drawCurves(
        context: inout GraphicsContext,
        plot: CGRect,
        ranges: (xMin: Double, xMax: Double, yMin: Double, yMax: Double)
    ) {
        var focusedEntry: PlotSeriesEntry?
        for entry in seriesEntries {
            if entry.spectrum.id == focusedSpectrumID {
                focusedEntry = entry
                continue
            }
            drawCurve(
                entry,
                context: &context,
                plot: plot,
                ranges: ranges
            )
        }
        if let focusedEntry {
            drawCurve(
                focusedEntry,
                context: &context,
                plot: plot,
                ranges: ranges
            )
        }
    }

    private func drawCurve(
        _ entry: PlotSeriesEntry,
        context: inout GraphicsContext,
        plot: CGRect,
        ranges: (xMin: Double, xMax: Double, yMin: Double, yMax: Double)
    ) {
        let spectrum = entry.spectrum
        let path = SpectroscopyPlotView.curvePath(
            series: (x: entry.x, y: entry.y),
            plot: plot,
            ranges: ranges,
            liveResizing: liveResizing
        )
        let visualStyle = spectrumVisualStyle(for: spectrum)
        let strokeColor = spectrumColor(visualStyle, for: colorScheme)
        let isFocused = spectrum.id == focusedSpectrumID
        if liveResizing {
            context.stroke(
                path,
                with: .color(strokeColor),
                style: spectrumStrokeStyle(
                    visualStyle.pattern,
                    lineWidth: 1.7
                )
            )
            return
        }
        let haloWidth: CGFloat
        let colorWidth: CGFloat
        if isFocused {
            haloWidth = colorSchemeContrast == .increased ? 5.6 : 4.8
            colorWidth = colorSchemeContrast == .increased ? 3.2 : 2.7
        } else {
            haloWidth = colorSchemeContrast == .increased ? 3.2 : 2.6
            colorWidth = colorSchemeContrast == .increased ? 2.1 : 1.75
        }
        if isFocused {
            context.stroke(
                path,
                with: .color(strokeColor.opacity(colorScheme == .dark ? 0.34 : 0.24)),
                style: spectrumStrokeStyle(
                    visualStyle.pattern,
                    lineWidth: haloWidth + 2.5,
                    lineCap: .butt
                )
            )
        }
        context.stroke(
            path,
            with: .color(
                resolvedThemeColor(AppTheme.NS.plotCanvasBackground)
                    .opacity(AppTheme.Opacity.backdropScrim)
            ),
            style: spectrumStrokeStyle(
                visualStyle.pattern,
                lineWidth: haloWidth,
                lineCap: .butt
            )
        )
        context.stroke(
            path,
            with: .color(strokeColor),
            style: spectrumStrokeStyle(
                visualStyle.pattern,
                lineWidth: colorWidth
            )
        )
    }
}

private struct SpectroscopyPlotCrosshairOverlay: View {
    let seriesEntries: [PlotSeriesEntry]
    let ranges: PlotRanges
    let xColumn: String
    let yColumn: String
    let focusedSpectrumID: SpectroscopyFile.ID?
    let inset: EdgeInsets
    let colorScheme: ColorScheme
    let colorSchemeContrast: ColorSchemeContrast

    @State private var hoverLocation: CGPoint?

    private func resolvedThemeColor(_ dynamicColor: NSColor) -> Color {
        AppTheme.resolvedColor(
            dynamicColor,
            colorScheme: colorScheme,
            contrast: colorSchemeContrast
        )
    }

    var body: some View {
        Canvas { context, size in
            guard let hoverLocation else { return }
            let plot = CGRect(
                x: inset.leading,
                y: inset.top,
                width: max(1, size.width - inset.leading - inset.trailing),
                height: max(1, size.height - inset.top - inset.bottom)
            )
            guard plot.contains(hoverLocation),
                  let hovered = SpectroscopyPlotView.nearestSample(
                      at: hoverLocation,
                      plot: plot,
                      ranges: ranges.tuple,
                      seriesEntries: seriesEntries,
                      focusedSpectrumID: focusedSpectrumID
                  ) else {
                return
            }
            drawHoverCrosshair(hovered, context: &context, plot: plot)
        }
        .onContinuousHover(coordinateSpace: .local) { phase in
            switch phase {
            case .active(let location):
                hoverLocation = location
            case .ended:
                hoverLocation = nil
            }
        }
    }

    private func drawHoverCrosshair(
        _ hovered: SpectroscopyPlotView.HoveredSample,
        context: inout GraphicsContext,
        plot: CGRect
    ) {
        let crosshairColor = resolvedThemeColor(AppTheme.NS.textTertiary)
        let curveColor = spectrumColor(hovered.style, for: colorScheme)
        let canvasBgColor = resolvedThemeColor(AppTheme.NS.plotCanvasBackground)
        let badgeFill = resolvedThemeColor(AppTheme.NS.plotBadgeBackground)
        let badgeBorder = resolvedThemeColor(AppTheme.NS.borderSubtle)
        let textColor = resolvedThemeColor(AppTheme.NS.textPrimary)

        var lines = Path()
        lines.move(to: CGPoint(x: hovered.plotPoint.x, y: plot.minY))
        lines.addLine(to: CGPoint(x: hovered.plotPoint.x, y: plot.maxY))
        lines.move(to: CGPoint(x: plot.minX, y: hovered.plotPoint.y))
        lines.addLine(to: CGPoint(x: plot.maxX, y: hovered.plotPoint.y))
        context.stroke(
            lines,
            with: .color(crosshairColor),
            style: StrokeStyle(lineWidth: 1, dash: [3, 3])
        )

        let dotRect = CGRect(
            x: hovered.plotPoint.x - 4,
            y: hovered.plotPoint.y - 4,
            width: 8,
            height: 8
        )
        let dotPath = Path(ellipseIn: dotRect)
        context.fill(dotPath, with: .color(curveColor))
        context.stroke(dotPath, with: .color(canvasBgColor), lineWidth: 1.5)

        let xLabel = SpectroscopyPlotView.formattedCoordinateValue(hovered.xValue, columnName: xColumn)
        let yLabel = SpectroscopyPlotView.formattedCoordinateValue(hovered.yValue, columnName: yColumn)
        let readoutString = "(\(xLabel), \(yLabel))"
        let readoutText = Text(readoutString)
            .font(AppTheme.Typography.plotAxis.monospacedDigit())
            .foregroundColor(textColor)
        let resolvedReadout = context.resolve(readoutText)
        let textSize = resolvedReadout.measure(
            in: CGSize(width: max(40, plot.width - AppTheme.Spacing.sm), height: 32)
        )
        let hPad: CGFloat = 6
        let vPad: CGFloat = 3
        let pillWidth = min(max(36, textSize.width + hPad * 2), max(36, plot.width - AppTheme.Spacing.sm))
        let pillHeight = textSize.height + vPad * 2

        let preferredX = hovered.plotPoint.x + AppTheme.Spacing.sm
        let flippedX = hovered.plotPoint.x - AppTheme.Spacing.sm - pillWidth
        let rawX = preferredX + pillWidth <= plot.maxX - AppTheme.Spacing.xs
            ? preferredX
            : flippedX
        let pillX = min(
            max(plot.minX + AppTheme.Spacing.xs, rawX),
            max(plot.minX + AppTheme.Spacing.xs, plot.maxX - pillWidth - AppTheme.Spacing.xs)
        )

        let preferredY = hovered.plotPoint.y - pillHeight - AppTheme.Spacing.sm
        let flippedY = hovered.plotPoint.y + AppTheme.Spacing.sm
        let rawY = preferredY >= plot.minY + AppTheme.Spacing.xs ? preferredY : flippedY
        let pillY = min(
            max(plot.minY + AppTheme.Spacing.xs, rawY),
            max(plot.minY + AppTheme.Spacing.xs, plot.maxY - pillHeight - AppTheme.Spacing.xs)
        )

        let pillRect = CGRect(
            x: pillX,
            y: pillY,
            width: pillWidth,
            height: pillHeight
        )
        let pillPath = Path(roundedRect: pillRect, cornerRadius: AppTheme.Radius.badge)
        context.fill(pillPath, with: .color(badgeFill))
        context.stroke(pillPath, with: .color(badgeBorder), lineWidth: 0.8)
        context.draw(
            resolvedReadout,
            at: CGPoint(x: pillRect.minX + hPad, y: pillRect.midY),
            anchor: .leading
        )
    }
}

func spectrumVisualStyle(
    for spectrum: SpectroscopyFile
) -> SpectrumVisualStyle {
    SpectrumVisualStyle.resolve(
        index: spectrum.colorIndex
    )
}

func spectrumColor(
    _ style: SpectrumVisualStyle,
    for colorScheme: ColorScheme = .light
) -> Color {
    let rgb = style.color(forDarkCanvas: colorScheme == .dark)
    return Color(
        .sRGB,
        red: rgb.normalizedRed,
        green: rgb.normalizedGreen,
        blue: rgb.normalizedBlue,
        opacity: 1
    )
}

/// Returns high-contrast foreground text color (`#FFFFFF` or `#000000`) for text drawn on a spectrum badge.
func spectrumContrastForeground(
    _ style: SpectrumVisualStyle,
    for colorScheme: ColorScheme = .light
) -> Color {
    let rgb = style.color(forDarkCanvas: colorScheme == .dark)
    let white = SpectrumRGBColor(red: 0xFF, green: 0xFF, blue: 0xFF)
    let black = SpectrumRGBColor(red: 0x00, green: 0x00, blue: 0x00)
    if rgb.contrastRatio(against: white) >= rgb.contrastRatio(against: black) {
        return .white
    }
    return .black
}

func spectrumStrokeStyle(
    _ pattern: SpectrumLinePattern,
    lineWidth: CGFloat,
    compact: Bool = false,
    lineCap: CGLineCap = .round
) -> StrokeStyle {
    let scale = compact ? 0.62 : 1
    return StrokeStyle(
        lineWidth: lineWidth,
        lineCap: lineCap,
        lineJoin: .round,
        dash: pattern.dashPattern.map {
            CGFloat($0) * scale
        }
    )
}

func spectrumStyleDescription(
    for spectrum: SpectroscopyFile
) -> String {
    spectrumStyleDescription(
        spectrumVisualStyle(for: spectrum)
    )
}

func spectrumStyleDescription(
    _ style: SpectrumVisualStyle
) -> String {
    let colorNames = [
        "Blue",
        "Vermilion",
        "Bluish green",
        "Reddish purple",
        "Orange",
        "Sky blue",
        "Neutral ink",
    ]
    let colorName = colorNames[style.paletteIndex]
    let patternName: String
    switch style.pattern {
    case .solid:
        patternName = "solid line"
    case .dashed:
        patternName = "dashed line"
    case .dotted:
        patternName = "dotted line"
    case .dashDot:
        patternName = "dash-dot line"
    }
    return "\(colorName), \(patternName)"
}
