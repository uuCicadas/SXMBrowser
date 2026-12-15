import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

internal enum InspectorTab: String, CaseIterable, Identifiable, Sendable {
    case display
    case info
    case spectra

    var id: String { rawValue }

    var label: String {
        switch self {
        case .display: "Display"
        case .info: "Info"
        case .spectra: "Spectra"
        }
    }
}

struct InspectorView: View {
    nonisolated internal static let rangePresetOptions: [ScalePreset] = [.full, .percentile, .sigma]

    @Bindable var model: AppModel
    @State private var selectedTab: InspectorTab
    @State private var isHistogramLogY: Bool
    @State private var isRawHeaderExpanded = false
    @State private var rawHeaderQuery = ""
    @State private var scaleFieldResetNonce = 0
    @State private var loadedFrequencyShiftBounds: (
        key: FrequencyShiftBoundsKey,
        bounds: FrequencyShiftBounds?
    )?

    init(
        model: AppModel,
        initialTab: InspectorTab = .display,
        initialIsLogY: Bool = false
    ) {
        self.model = model
        self._selectedTab = State(initialValue: initialTab)
        self._isHistogramLogY = State(initialValue: initialIsLogY)
    }

    var isSingle: Bool { model.mode == .single && model.selectedFile != nil }
    var canEditScanDisplay: Bool { model.selectedFile != nil && !model.files.isEmpty }

    nonisolated internal static func segmentedRangeSelection(for preset: ScalePreset) -> ScalePreset? {
        preset == .manual ? nil : preset
    }

    nonisolated internal static func showsCustomScaleBadge(for preset: ScalePreset) -> Bool {
        preset == .manual
    }

    nonisolated internal static func processingMenuCases(
        for activeSelection: ProcessingMode
    ) -> [ProcessingMode] {
        ProcessingMode.displayCases.contains(activeSelection)
            ? ProcessingMode.displayCases
            : ProcessingMode.displayCases + [activeSelection]
    }

    private var metadataPresentation: InspectorMetadataPresentation? {
        model.selectedFile.map {
            InspectorMetadataPresentation(
                metadata: $0,
                selectedChannelName: model.selectedChannel
            )
        }
    }

    private var frequencyShiftBoundsKey: FrequencyShiftBoundsKey? {
        guard let file = model.selectedFile,
              let metadataPresentation,
              metadataPresentation.isFrequencyShiftChannel else {
            return nil
        }
        return model.frequencyShiftBoundsKey(
            for: file,
            channel: metadataPresentation.channelName,
            direction: model.selectedDirection
        )
    }

    private var frequencyShiftBoundsLoadTrigger: FrequencyShiftBoundsKey? {
        model.actualInspectorVisible ? frequencyShiftBoundsKey : nil
    }

    private var activeFrequencyShiftBounds: FrequencyShiftBounds? {
        guard let key = frequencyShiftBoundsKey else { return nil }
        if let cached = model.cachedFrequencyShiftBounds(for: key) {
            return cached
        }
        guard loadedFrequencyShiftBounds?.key == key else { return nil }
        return loadedFrequencyShiftBounds?.bounds
    }

    private var trimmedScaleUnit: String {
        (model.selectedChannelInfo?.unit ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Inspector Tab", selection: $selectedTab) {
                ForEach(InspectorTab.allCases) { tab in
                    Text(tab.label).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .padding(.horizontal, AppTheme.Spacing.md)
            .padding(.vertical, 6)
            .accessibilityLabel("Inspector sections")

            Divider()

            Form {
                switch selectedTab {
                case .display:
                    displayTabContent
                case .info:
                    infoTabContent
                case .spectra:
                    spectraTabContent
                }
            }
            .formStyle(.grouped)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .task(id: frequencyShiftBoundsLoadTrigger) {
            guard let key = frequencyShiftBoundsLoadTrigger,
                  let file = model.selectedFile,
                  file.id == key.fileID else {
                loadedFrequencyShiftBounds = nil
                return
            }
            if let cached = model.cachedFrequencyShiftBounds(for: key) {
                loadedFrequencyShiftBounds = (key, cached)
                return
            }
            let bounds = await model.loadFrequencyShiftBounds(
                for: file,
                key: key
            )
            guard !Task.isCancelled, key == frequencyShiftBoundsKey else {
                return
            }
            loadedFrequencyShiftBounds = (key, bounds)
        }
    }

    // MARK: - Display Tab (U-03, U-12)

    @ViewBuilder
    private var displayTabContent: some View {
        Section {
            LabeledContent("Channel") {
                Picker("Channel", selection: Binding(
                    get: { model.selectedChannel },
                    set: {
                        model.selectedChannel = $0
                        model.channelChanged()
                    }
                )) {
                    ForEach(model.selectedFile?.channels ?? []) { channel in
                        Text(channel.name).tag(channel.name)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            LabeledContent("Direction") {
                Picker("Direction", selection: Binding(
                    get: { model.selectedDirection },
                    set: {
                        model.selectedDirection = $0
                        model.controlsChanged(resetScale: true)
                    }
                )) {
                    ForEach(model.selectedChannelInfo?.directions ?? [], id: \.self) { direction in
                        Text(direction.label).tag(direction)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            LabeledContent("Processing") {
                Picker("Processing", selection: Binding(
                    get: { model.selectedProcessing },
                    set: {
                        model.selectedProcessing = $0
                        model.controlsChanged(resetScale: true)
                    }
                )) {
                    ForEach(
                        Self.processingMenuCases(for: model.selectedProcessing),
                        id: \.self
                    ) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }
        }
        .disabled(!canEditScanDisplay)

        Section {
            LabeledContent("Palette") {
                VStack(alignment: .trailing, spacing: AppTheme.Spacing.xs) {
                    Picker("Palette", selection: Binding(
                        get: { model.selectedPalette },
                        set: { model.viewer.applyPalette($0, scope: model.paletteScope) }
                    )) {
                        ForEach(PaletteName.allCases, id: \.self) { palette in
                            Text(palette.label).tag(palette)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)

                    HStack(spacing: AppTheme.Spacing.sm) {
                        PaletteStrip(palette: model.selectedPalette, invert: model.invertPalette)
                            .frame(height: 14)

                        Toggle("Invert", isOn: Binding(
                            get: { model.invertPalette },
                            set: {
                                model.invertPalette = $0
                                model.controlsChanged()
                            }
                        ))
                        .toggleStyle(.checkbox)
                        .fixedSize()
                        .accessibilityLabel("Invert palette")
                    }
                }
            }

            LabeledContent("Scope") {
                Picker("Scope", selection: Binding(
                    get: { model.paletteScope },
                    set: { model.viewer.setPaletteScope($0) }
                )) {
                    Text("Current Image").tag(PaletteApplicationScope.currentImage)
                    Text("All Similar Channels").tag(PaletteApplicationScope.allSimilarChannels)
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            if isSingle {
                LabeledContent {
                    Picker("Range", selection: Binding<ScalePreset?>(
                        get: { Self.segmentedRangeSelection(for: model.scalePreset) },
                        set: { preset in
                            if let preset {
                                scaleFieldResetNonce &+= 1
                                model.applyScalePreset(preset)
                            }
                        }
                    )) {
                        ForEach(Self.rangePresetOptions) { preset in
                            Text(preset == .percentile ? "1–99%" : preset.label)
                                .tag(Optional(preset))
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                } label: {
                    HStack(spacing: AppTheme.Spacing.xs) {
                        Text("Range")
                        if Self.showsCustomScaleBadge(for: model.scalePreset) {
                            Text("Custom")
                                .font(AppTheme.Typography.meta.weight(.semibold))
                                .foregroundStyle(AppTheme.statusInfo)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule()
                                        .fill(AppTheme.statusInfoBackground)
                                )
                                .fixedSize()
                                .accessibilityLabel("Custom color scale")
                        }
                    }
                }
                .disabled(model.selectedStats == nil)

                Toggle("Lock Scale (⌘L)", isOn: Binding(
                    get: { model.viewer.isScaleLockedAcrossFiles },
                    set: { model.viewer.setScaleLockedAcrossFiles($0) }
                ))
                .help("Keep current color scale bounds across files with matching units (⌘L)")
            }
        }
        .disabled(!canEditScanDisplay)

        Section {
            if isSingle {
                VStack(alignment: .leading, spacing: 6) {
                    histogramHeaderRow

                    HistogramView(
                        model: model,
                        isLogY: isHistogramLogY,
                        channelUnit: trimmedScaleUnit
                    )
                    .frame(height: 112)

                    HStack(alignment: .firstTextBaseline, spacing: AppTheme.Spacing.sm) {
                        ScaleField(
                            title: "Min",
                            unit: trimmedScaleUnit,
                            resetContext: scaleFieldResetContext,
                            value: Binding(
                                get: { model.scaleMin },
                                set: { newMin in
                                    guard let newMin else { return }
                                    if let hi = model.scaleMax {
                                        model.updateScale(min: newMin, max: hi)
                                    } else {
                                        model.scaleMin = newMin
                                    }
                                }
                            )
                        )
                        .frame(maxWidth: .infinity)

                        ScaleField(
                            title: "Max",
                            unit: trimmedScaleUnit,
                            resetContext: scaleFieldResetContext,
                            value: Binding(
                                get: { model.scaleMax },
                                set: { newMax in
                                    guard let newMax else { return }
                                    if let lo = model.scaleMin {
                                        model.updateScale(min: lo, max: newMax)
                                    } else {
                                        model.scaleMax = newMax
                                    }
                                }
                            )
                        )
                        .frame(maxWidth: .infinity)
                    }

                    if let stats = model.selectedStats {
                        StatsGrid(stats: stats, unit: trimmedScaleUnit)
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 0) {
                            autoScaleButton

                            if let stats = model.selectedStats {
                                Spacer(minLength: AppTheme.Spacing.xs)
                                StatLabel("n", "\(stats.count)")
                                    .fixedSize()
                            }

                            Spacer(minLength: AppTheme.Spacing.xs)

                            exportPNGButton
                        }

                        HStack(spacing: 0) {
                            autoScaleButton
                            Spacer(minLength: AppTheme.Spacing.xs)
                            exportPNGButton
                        }

                        HStack(spacing: 0) {
                            autoScaleButton
                            Spacer(minLength: AppTheme.Spacing.xs)
                            compactExportPNGButton
                        }
                    }
                }
                .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
                    Text(
                        model.selectedFile == nil
                            ? "Select an SXM file and open Single view to adjust color scale and inspect the channel histogram."
                            : "Switch to Single view to adjust color scale and inspect the channel histogram."
                    )
                    .font(AppTheme.Typography.secondary)
                    .foregroundStyle(AppTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                    if model.selectedFile != nil {
                        Button("Open Single View") {
                            model.setMode(.single)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.vertical, AppTheme.Spacing.xs)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: AppTheme.Spacing.md) {
                    screenColorbarToggle
                        .toggleStyle(.checkbox)
                    Spacer(minLength: AppTheme.Spacing.xs)
                    hoverReadoutToggle
                        .toggleStyle(.checkbox)
                }

                VStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
                    screenColorbarToggle
                        .toggleStyle(.checkbox)
                    hoverReadoutToggle
                        .toggleStyle(.checkbox)
                }
            }
        }
    }

    private var screenColorbarToggle: some View {
        Toggle(
            "Screen Colorbar",
            isOn: Binding(
                get: { model.viewer.showsScreenColorbar },
                set: { model.viewer.showsScreenColorbar = $0 }
            )
        )
        .fixedSize()
        .help("Show a screen-only vertical colorbar beside the image in Single view")
    }

    private var hoverReadoutToggle: some View {
        Toggle(
            "Hover Readout",
            isOn: Binding(
                get: { model.viewer.showsHoverReadout },
                set: { model.viewer.showsHoverReadout = $0 }
            )
        )
        .fixedSize()
        .help("Show live physical (x, y, z) coordinates below the image in Single view")
    }

    private var histogramHeaderTitleText: String {
        trimmedScaleUnit.isEmpty ? "Histogram" : "Histogram (\(trimmedScaleUnit))"
    }

    private var histogramHeaderRow: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                Text(histogramHeaderTitleText)
                    .font(AppTheme.Typography.secondary.weight(.semibold))
                    .foregroundStyle(AppTheme.textPrimary)
                    .lineLimit(1)
                    .fixedSize()

                Spacer(minLength: AppTheme.Spacing.xs)

                HStack(spacing: 6) {
                    histogramBinsPicker
                    histogramLogYToggle
                }
            }

            VStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
                HStack(spacing: 0) {
                    Text(histogramHeaderTitleText)
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .foregroundStyle(AppTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: AppTheme.Spacing.xs)

                    histogramLogYToggle
                }

                HStack(spacing: 0) {
                    Text("Bins")
                        .font(AppTheme.Typography.meta)
                        .foregroundStyle(AppTheme.textSecondary)
                        .lineLimit(1)
                        .fixedSize()

                    Spacer(minLength: AppTheme.Spacing.xs)

                    histogramBinsPicker
                }
            }
        }
    }

    private var histogramBinsPicker: some View {
        Picker("Bins", selection: $model.histogramBins) {
            Text("64 bins").tag(64)
            Text("128 bins").tag(128)
            Text("256 bins").tag(256)
            Text("512 bins").tag(512)
            Text("1024 bins").tag(1024)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .accessibilityLabel("Histogram bins")
    }

    private var histogramLogYToggle: some View {
        Toggle("Log Y", isOn: $isHistogramLogY)
            .toggleStyle(.checkbox)
            .fixedSize()
            .accessibilityLabel("Logarithmic Y axis")
    }

    private var scaleFieldResetContext: ScaleFieldResetContext {
        ScaleFieldResetContext(
            fileID: model.selectedFile?.id,
            channel: model.selectedChannel,
            direction: model.selectedDirection,
            processing: model.selectedProcessing,
            externalResetNonce: scaleFieldResetNonce
        )
    }

    private var autoScaleButton: some View {
        Button("Auto Scale") {
            scaleFieldResetNonce &+= 1
            model.applyScalePreset(.percentile)
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .disabled(model.selectedStats == nil)
    }

    private var exportPNGButton: some View {
        Button {
            model.exportPNG()
        } label: {
            Label("Export PNG…", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .disabled(model.selectedImage == nil)
        .help("Export pure sRGB PNG without overlays (⌘⇧E)")
    }

    private var compactExportPNGButton: some View {
        Button {
            model.exportPNG()
        } label: {
            Label("Export…", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(.bordered)
        .fixedSize()
        .disabled(model.selectedImage == nil)
        .help("Export pure sRGB PNG without overlays (⌘⇧E)")
        .accessibilityLabel("Export PNG…")
    }

    // MARK: - Info Tab (v2.6.1 Δf Preservation + WCAG Status Capsules)

    @ViewBuilder
    private var infoTabContent: some View {
        if let file = model.selectedFile,
           let metadataPresentation {
            Section {
                VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
                    VStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
                        Text(file.filename)
                            .font(AppTheme.Typography.body.weight(.semibold))
                            .foregroundStyle(AppTheme.textPrimary)
                            .lineLimit(2)
                            .textSelection(.enabled)

                        HStack(spacing: AppTheme.Spacing.xs) {
                            Text(formattedInspectorChannel(metadataPresentation))
                                .font(AppTheme.Typography.meta.weight(.medium))
                                .padding(.horizontal, AppTheme.Spacing.sm)
                                .padding(.vertical, 2.5)
                                .background(
                                    Capsule()
                                        .fill(AppTheme.subtleFill)
                                )
                                .foregroundStyle(AppTheme.textSecondary)

                            if let isFeedbackActive = metadataPresentation.isFeedbackActive {
                                HStack(spacing: AppTheme.Spacing.xs) {
                                    Circle()
                                        .fill(isFeedbackActive ? AppTheme.statusOk : AppTheme.statusWarn)
                                        .frame(width: 6, height: 6)
                                        .accessibilityHidden(true)
                                    Text(isFeedbackActive ? "Feedback ON" : "Const. Height")
                                }
                                .font(AppTheme.Typography.meta.weight(.semibold))
                                .foregroundStyle(isFeedbackActive ? AppTheme.statusOk : AppTheme.statusWarn)
                                .padding(.horizontal, AppTheme.Spacing.sm)
                                .padding(.vertical, 2.5)
                                .background(
                                    Capsule()
                                        .fill(
                                            isFeedbackActive
                                                ? AppTheme.statusOkBackground
                                                : AppTheme.statusWarnBackground
                                        )
                                )
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }

                    LazyVGrid(
                        columns: [
                            GridItem(.flexible(), spacing: AppTheme.Spacing.sm),
                            GridItem(.flexible(), spacing: AppTheme.Spacing.sm),
                        ],
                        spacing: AppTheme.Spacing.sm
                    ) {
                        AcquisitionMetricTile(
                            label: "Sample Bias",
                            value: metadataPresentation.sampleBiasVolts.map {
                                AppTheme.formattedSI($0, unit: "V")
                            } ?? "—"
                        )
                        AcquisitionMetricTile(
                            label: "Setpoint",
                            value: formattedSetpoint(metadataPresentation)
                        )
                        AcquisitionMetricTile(
                            label: "Scan Size",
                            value: AppTheme.formattedScanFootprint(
                                metadataPresentation.scanRangeMeters
                            ) ?? "—"
                        )
                        AcquisitionMetricTile(
                            label: "Temperature",
                            value: metadataPresentation.temperatureKelvin.map(
                                AppTheme.formattedTemperature
                            ) ?? "—"
                        )
                        AcquisitionMetricTile(
                            label: "Scan Speed",
                            value: metadataPresentation.scanSpeedMetersPerSecond.map {
                                AppTheme.formattedSI($0, unit: "m/s")
                            } ?? "—"
                        )
                        AcquisitionMetricTile(
                            label: "Acq. Time",
                            value: metadataPresentation.acquisitionSeconds.map(
                                AppTheme.formattedDuration
                            ) ?? "—"
                        )
                        if metadataPresentation.isFrequencyShiftChannel {
                            AcquisitionMetricTile(
                                label: "Δf Min",
                                value: activeFrequencyShiftBounds.map {
                                    AppTheme.formattedFrequencyShift(
                                        $0.min,
                                        unit: metadataPresentation.channelUnit
                                    )
                                } ?? "—"
                            )
                            AcquisitionMetricTile(
                                label: "Δf Max",
                                value: activeFrequencyShiftBounds.map {
                                    AppTheme.formattedFrequencyShift(
                                        $0.max,
                                        unit: metadataPresentation.channelUnit
                                    )
                                } ?? "—"
                            )
                        }
                    }

                    if let comment = metadataPresentation.comment {
                        VStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
                            Text("Comment")
                                .font(AppTheme.Typography.meta.weight(.semibold))
                                .foregroundStyle(AppTheme.textSecondary)
                            Text(comment)
                                .font(AppTheme.Typography.secondary)
                                .foregroundStyle(AppTheme.textPrimary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(AppTheme.Spacing.sm)
                        .background(
                            AppTheme.Radius.shape(AppTheme.Radius.control)
                                .fill(AppTheme.bgRaised)
                                .overlay(
                                    AppTheme.Radius.shape(AppTheme.Radius.control)
                                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                                )
                        )
                    }
                }
                .padding(.vertical, AppTheme.Spacing.xs)
            }

            Section("Scan Geometry & Dates") {
                LabeledContent("Dimensions") {
                    Text("\(metadataPresentation.pixelWidth) × \(metadataPresentation.pixelHeight) px")
                        .font(AppTheme.Typography.secondary.monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)
                        .textSelection(.enabled)
                }

                LabeledContent("Offset") {
                    Text(
                        formattedInspectorPair(
                            metadataPresentation.scanOffsetMeters,
                            separator: " · ",
                            includesAxisNames: true
                        )
                    )
                    .font(AppTheme.Typography.secondary)
                    .foregroundStyle(AppTheme.textPrimary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                }

                LabeledContent("Angle") {
                    Text(formattedInspectorAngle(metadataPresentation.scanAngleDegrees))
                        .font(AppTheme.Typography.secondary.monospacedDigit())
                        .foregroundStyle(AppTheme.textPrimary)
                        .textSelection(.enabled)
                }

                if let controller = metadataPresentation.feedbackControllerName {
                    LabeledContent("Controller") {
                        Text(controller)
                            .font(AppTheme.Typography.secondary)
                            .foregroundStyle(AppTheme.textPrimary)
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                }

                LabeledContent("Recorded") {
                    Text(
                        metadataPresentation.recordedTime.map {
                            formattedMetadataDate($0)
                        } ?? "Not recorded"
                    )
                    .font(AppTheme.Typography.secondary)
                    .foregroundStyle(AppTheme.textPrimary)
                    .multilineTextAlignment(.trailing)
                    .textSelection(.enabled)
                }

                LabeledContent("Modified") {
                    Text(formattedMetadataDate(metadataPresentation.modifiedTime))
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textPrimary)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }

            Section {
                rawHeaderSection(metadataPresentation)
            }
        } else {
            Section {
                Text("No file selected.")
                    .font(AppTheme.Typography.secondary)
                    .foregroundStyle(AppTheme.textSecondary)
            }
        }
    }

    // MARK: - Spectra Tab

    @ViewBuilder
    private var spectraTabContent: some View {
        Section {
            if model.mode == .grid {
                Toggle(
                    "Show spectrum cards in Grid",
                    isOn: Binding(
                        get: { model.showsGridSpectroscopyCards },
                        set: { model.setGridSpectroscopyCardsVisible($0) }
                    )
                )
                .disabled(model.spectra.isEmpty)
            } else if model.mode == .single {
                Toggle(
                    "Show spectroscopy drawer",
                    isOn: Binding(
                        get: { model.singleSpectroscopyState.isExpanded },
                        set: { model.setSingleSpectroscopyDrawerExpanded($0) }
                    )
                )
            }

            if !model.presentedSpectrumAxisRestoreIssues.isEmpty {
                Label(
                    "\(model.presentedSpectrumAxisRestoreIssues.count) saved axis preference"
                        + (model.presentedSpectrumAxisRestoreIssues.count == 1 ? "" : "s")
                        + " could not be restored; safe defaults are in use.",
                    systemImage: "exclamationmark.triangle"
                )
                .font(AppTheme.Typography.meta)
                .foregroundStyle(AppTheme.statusWarn)
                .padding(AppTheme.Spacing.sm)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .fill(AppTheme.statusWarnBackground)
                )
                .help(
                    model.presentedSpectrumAxisRestoreIssues
                        .compactMap(\.errorDescription)
                        .joined(separator: "\n")
                )
            }
        }

        if let file = model.selectedFile {
            let groups = model.spectrumGroups(for: file)
            if groups.isEmpty {
                Section {
                    Text("No associated spectra for this file.")
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textSecondary)
                }
            } else {
                ForEach(groups) { group in
                    Section(group.title) {
                        LabeledContent("X Channel") {
                            Picker("X Channel", selection: Binding(
                                get: { model.spectrumXAxis(for: group) },
                                set: { model.setSpectrumXAxis($0, for: group) }
                            )) {
                                ForEach(group.availableColumns, id: \.self) { column in
                                    Text(column).tag(column)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .disabled(!model.canModifySpectrumAxes)
                        }

                        LabeledContent("Y Channel") {
                            Picker("Y Channel", selection: Binding(
                                get: { model.spectrumYAxis(for: group) },
                                set: { model.setSpectrumYAxis($0, for: group) }
                            )) {
                                ForEach(group.availableColumns, id: \.self) { column in
                                    Text(column).tag(column)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                            .disabled(!model.canModifySpectrumAxes)
                        }
                    }
                }

                Section {
                    LabeledContent("Groups") {
                        Text("\(groups.count)")
                            .font(AppTheme.Typography.secondary.monospacedDigit())
                            .foregroundStyle(AppTheme.textPrimary)
                    }
                    LabeledContent("Visible Spectra") {
                        Text("\(model.spectraForMarkers(on: file).count)")
                            .font(AppTheme.Typography.secondary.monospacedDigit())
                            .foregroundStyle(AppTheme.textPrimary)
                    }
                }
            }
        } else {
            Section {
                Text("No file selected.")
                    .font(AppTheme.Typography.secondary)
                    .foregroundStyle(AppTheme.textSecondary)
            }
        }
    }

    // MARK: - Raw Header & Formatting Helpers

    @ViewBuilder
    private func rawHeaderSection(
        _ presentation: InspectorMetadataPresentation
    ) -> some View {
        let filteredEntries = presentation.filteredHeaderEntries(
            matching: rawHeaderQuery
        )

        DisclosureGroup(
            "Raw Header (\(presentation.rawHeaderEntries.count))",
            isExpanded: $isRawHeaderExpanded
        ) {
            VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
                HStack(spacing: AppTheme.Spacing.xs) {
                    Image(systemName: "magnifyingglass")
                        .font(AppTheme.Typography.meta)
                        .foregroundStyle(AppTheme.textSecondary)
                        .accessibilityHidden(true)

                    TextField("Filter header keys or values…", text: $rawHeaderQuery)
                        .textFieldStyle(.plain)
                        .font(AppTheme.Typography.secondary)

                    if !rawHeaderQuery.isEmpty {
                        Button {
                            rawHeaderQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(AppTheme.Typography.meta)
                                .foregroundStyle(AppTheme.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear raw header filter")
                    }
                }
                .padding(.horizontal, AppTheme.Spacing.sm)
                .padding(.vertical, 5)
                .background(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .fill(AppTheme.subtleFill)
                )

                if filteredEntries.isEmpty {
                    Text("No matching header entries.")
                        .font(AppTheme.Typography.secondary)
                        .foregroundStyle(AppTheme.textSecondary)
                        .padding(.vertical, AppTheme.Spacing.xs)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
                            ForEach(filteredEntries) { entry in
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(entry.key)
                                        .font(AppTheme.Typography.meta.weight(.semibold))
                                        .foregroundStyle(AppTheme.textSecondary)
                                    Text(entry.value)
                                        .font(.system(size: AppTheme.Typography.metaSize, design: .monospaced))
                                        .foregroundStyle(AppTheme.textPrimary)
                                        .textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(AppTheme.Spacing.sm)
                    }
                    .frame(maxHeight: 220)
                    .background(
                        AppTheme.Radius.shape(AppTheme.Radius.control)
                            .fill(AppTheme.bgRaised)
                            .overlay(
                                AppTheme.Radius.shape(AppTheme.Radius.control)
                                    .stroke(AppTheme.borderSubtle, lineWidth: 1)
                            )
                    )
                }
            }
            .padding(.top, AppTheme.Spacing.xs)
        }
        .font(AppTheme.Typography.section)
    }

    private func formattedSetpoint(
        _ presentation: InspectorMetadataPresentation
    ) -> String {
        if let value = presentation.setpointValue,
           let unit = presentation.setpointUnit,
           !unit.isEmpty {
            if ["A", "V", "Hz", "m"].contains(unit) {
                return AppTheme.formattedSI(value, unit: unit)
            }
            return "\(AppTheme.formattedSI(value, unit: "")) \(unit)"
        }
        if let value = presentation.setpointValue {
            return AppTheme.formattedSI(value, unit: "")
        }
        return presentation.setpointRawText ?? "—"
    }

    private func formattedMetadataDate(
        _ date: Date
    ) -> String {
        date.formatted(
            date: .abbreviated,
            time: .standard
        )
    }

    private func formattedInspectorPair(
        _ pair: InspectorCoordinatePair?,
        separator: String,
        includesAxisNames: Bool = false
    ) -> String {
        guard let pair else { return "Unavailable" }
        let x = formattedInspectorLength(pair.x)
        let y = formattedInspectorLength(pair.y)
        if includesAxisNames {
            return "X \(x)\(separator)Y \(y)"
        }
        return "\(x)\(separator)\(y)"
    }

    private func formattedInspectorLength(
        _ meters: Double
    ) -> String {
        AppTheme.formattedSI(meters, unit: "m")
    }

    private func formattedInspectorAngle(
        _ angle: Double?
    ) -> String {
        guard let angle else { return "Unavailable" }
        return angle.formatted(
            .number.precision(
                .fractionLength(0...3)
            )
        ) + "°"
    }

    private func formattedInspectorChannel(
        _ presentation: InspectorMetadataPresentation
    ) -> String {
        guard !presentation.channelName.isEmpty else {
            return "Unavailable"
        }
        guard !presentation.channelUnit.isEmpty else {
            return presentation.channelName
        }
        return presentation.channelName
            + " · "
            + presentation.channelUnit
    }
}

private struct AcquisitionMetricTile: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(AppTheme.Typography.meta)
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
            Text(value)
                .font(AppTheme.Typography.secondary.weight(.medium).monospacedDigit())
                .foregroundStyle(AppTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .textSelection(.enabled)
        }
        .padding(.horizontal, AppTheme.Spacing.sm)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .fill(AppTheme.bgRaised)
                .overlay(
                    AppTheme.Radius.shape(AppTheme.Radius.control)
                        .stroke(AppTheme.borderSubtle, lineWidth: 1)
                )
        )
        .accessibilityElement(children: .combine)
    }
}

struct StatLabel: View {
    let title: String
    let value: String

    init(_ title: String, _ value: String) {
        self.title = title
        self.value = value
    }

    var body: some View {
        HStack(spacing: AppTheme.Spacing.xs) {
            Text(title)
                .foregroundStyle(AppTheme.textSecondary)
            Text(value)
                .foregroundStyle(AppTheme.textPrimary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(AppTheme.Typography.meta)
        .accessibilityElement(children: .combine)
    }
}

struct StatsGrid: View {
    let stats: HistogramStats
    var unit: String = ""

    private var trimmedUnit: String {
        unit.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: AppTheme.Spacing.xs) {
            HStack(spacing: AppTheme.Spacing.sm) {
                StatLabel("min", AppTheme.formattedSI(stats.min, unit: trimmedUnit))
                Spacer()
                StatLabel("max", AppTheme.formattedSI(stats.max, unit: trimmedUnit))
            }
            HStack(spacing: AppTheme.Spacing.sm) {
                StatLabel("mean", AppTheme.formattedSI(stats.mean, unit: trimmedUnit))
                Spacer()
                StatLabel("std", AppTheme.formattedSI(stats.std, unit: trimmedUnit))
            }
        }
    }
}

internal struct ScaleFieldResetContext: Equatable, Sendable {
    var fileID: SXMMetadata.ID? = nil
    var channel: String = ""
    var direction: ScanDirection = .fwd
    var processing: ProcessingMode = .planeLinear
    var externalResetNonce: Int = 0
}

internal struct ScaleFieldDraftState: Equatable, Sendable {
    var draftText: String
    var syncedDisplayText: String

    init(initialValue: Double?) {
        let formatted = initialValue.map(ScaleField.formattedValue) ?? ""
        self.draftText = formatted
        self.syncedDisplayText = formatted
    }

    var isDirty: Bool {
        draftText != syncedDisplayText
    }

    mutating func syncFromExternalValue(_ newValue: Double?, isFocused: Bool) {
        guard !isFocused || !isDirty else { return }
        resetForContextChange(to: newValue)
    }

    mutating func resetForContextChange(to newValue: Double?) {
        syncDisplayedValue(newValue.map(ScaleField.formattedValue) ?? "")
    }

    mutating func syncDisplayedValue(_ formatted: String) {
        draftText = formatted
        syncedDisplayText = formatted
    }

    /// Commits only when the user actually edited `draftText` away from `syncedDisplayText`.
    /// Unedited focus/blur leaves the model value and preset untouched.
    mutating func commitIfEdited(currentValue: Double?) -> Double? {
        guard isDirty else {
            return nil
        }
        if let parsed = ScaleField.parseDraft(draftText) {
            syncDisplayedValue(ScaleField.formattedValue(parsed))
            return parsed
        }
        resetForContextChange(to: currentValue)
        return nil
    }
}

struct ScaleField: View {
    let title: String
    let unit: String
    let resetContext: ScaleFieldResetContext
    @Binding var value: Double?
    @State private var draftState: ScaleFieldDraftState
    @FocusState private var isFocused: Bool

    init(
        title: String,
        unit: String = "",
        resetContext: ScaleFieldResetContext = ScaleFieldResetContext(),
        value: Binding<Double?>
    ) {
        self.title = title
        self.unit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        self.resetContext = resetContext
        self._value = value
        self._draftState = State(
            initialValue: ScaleFieldDraftState(initialValue: value.wrappedValue)
        )
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: AppTheme.Spacing.xs) {
            Text(title)
                .font(AppTheme.Typography.meta)
                .foregroundStyle(AppTheme.textSecondary)
                .lineLimit(1)
                .fixedSize()

            TextField("", text: $draftState.draftText)
                .labelsHidden()
                .focused($isFocused)
                .textFieldStyle(.roundedBorder)
                .font(AppTheme.Typography.plotAxis)
                .lineLimit(1)
                .multilineTextAlignment(.trailing)
                .frame(minWidth: 44, maxWidth: .infinity)
                .accessibilityLabel(unit.isEmpty ? title : "\(title), \(unit)")
                .onSubmit {
                    commitDraft()
                }

            if !unit.isEmpty {
                Text(unit)
                    .font(AppTheme.Typography.meta)
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            draftState.syncFromExternalValue(value, isFocused: false)
        }
        .onChange(of: resetContext) { _, _ in
            draftState.resetForContextChange(to: value)
            if isFocused {
                isFocused = false
            }
        }
        .onChange(of: value) { _, newValue in
            draftState.syncFromExternalValue(newValue, isFocused: isFocused)
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commitDraft()
            }
        }
    }

    nonisolated internal static func formattedValue(_ value: Double) -> String {
        AppTheme.formattedSI(value, unit: "")
    }

    nonisolated internal static func parseDraft(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = parseEngineeringDouble(trimmed),
              parsed.isFinite else {
            return nil
        }
        return parsed
    }

    private func commitDraft() {
        guard let parsed = draftState.commitIfEdited(currentValue: value) else {
            return
        }
        value = parsed
        let reconciled = value.map(Self.formattedValue) ?? ""
        draftState.syncDisplayedValue(reconciled)
    }
}
