import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

struct SingleSpectroscopyDrawer: View {
    let model: AppModel
    @Binding var liveHeight: CGFloat
    @Binding var isResizing: Bool
    let maximumHeight: CGFloat

    private var displayedHeight: CGFloat {
        min(liveHeight, maximumHeight)
    }
    @State private var dragStartHeight: CGFloat?
    @State private var isLegendPopoverPresented = false

    private var groups: [PresentedSpectroscopyGroup] {
        guard let file = model.selectedFile else { return [] }
        return model.presentedSpectrumGroups(for: file)
    }

    private var presentation:
        SingleSpectroscopyDrawerPresentation
    {
        SingleSpectroscopyDrawerPresentation(
            groups: groups,
            activeGroupID:
                model.singleSpectroscopyState.activeGroupID
        )
    }

    private var isExpanded: Bool {
        model.singleSpectroscopyState.isExpanded
    }

    var body: some View {
        VStack(spacing: 0) {
            if isExpanded {
                resizeHandle
            }

            drawerHeader

            if isExpanded {
                Divider()
                drawerContent
            }
        }
        .frame(
            maxWidth: .infinity,
            minHeight: isExpanded ? displayedHeight : 42,
            maxHeight: isExpanded ? displayedHeight : 42
        )
        .background(AppTheme.bgCard)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(AppTheme.borderSubtle)
                .frame(height: 1)
        }
        .clipped()
        .browserMotion(.disclosure, value: isExpanded)
    }

    private var resizeHandle: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(height: AppTheme.Spacing.sm)
            .overlay {
                Capsule()
                    .fill(
                        isResizing
                            ? Color.accentColor.opacity(AppTheme.Opacity.emphasis)
                            : AppTheme.borderStrong.opacity(AppTheme.Opacity.hoverBorder)
                    )
                    .frame(width: 42, height: 3)
            }
            .contentShape(Rectangle())
            .cursor(.resizeUpDown)
            .onTapGesture(count: 2) {
                let defaultHeight = CGFloat(
                    SingleSpectroscopyState.defaultHeight
                )
                liveHeight = defaultHeight
                model.setSingleSpectroscopyDrawerHeight(
                    defaultHeight
                )
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if dragStartHeight == nil {
                            dragStartHeight = displayedHeight
                            isResizing = true
                        }
                        let start =
                            dragStartHeight ?? displayedHeight
                        let next = SingleSpectroscopyState
                            .resizedHeight(
                                startingAt: Double(start),
                                verticalTranslation: Double(
                                    value.translation.height
                                )
                            )
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            liveHeight = min(CGFloat(next), maximumHeight)
                        }
                    }
                    .onEnded { _ in
                        dragStartHeight = nil
                        isResizing = false
                        model.setSingleSpectroscopyDrawerHeight(
                            liveHeight
                        )
                    }
            )
            .accessibilityElement()
            .accessibilityLabel(
                "Spectroscopy drawer height"
            )
            .accessibilityValue(
                "\(Int(liveHeight.rounded())) points"
            )
            .accessibilityAdjustableAction { direction in
                let delta: Double
                switch direction {
                case .increment:
                    delta = 20
                case .decrement:
                    delta = -20
                @unknown default:
                    return
                }
                let next = SingleSpectroscopyState.clampedHeight(
                    Double(liveHeight) + delta
                )
                liveHeight = CGFloat(next)
                model.setSingleSpectroscopyDrawerHeight(
                    liveHeight
                )
            }
    }

    private var drawerHeader: some View {
        GeometryReader { proxy in
            drawerHeaderRow(compact: proxy.size.width < 430)
        }
        .frame(height: isExpanded ? 34 : 42)
    }

    private func drawerHeaderRow(
        compact: Bool
    ) -> some View {
        HStack(spacing: AppTheme.Spacing.sm) {
            Button {
                model.setSingleSpectroscopyDrawerExpanded(
                    !isExpanded
                )
            } label: {
                Image(systemName: "chevron.right")
                    .font(AppTheme.Typography.secondary.weight(.semibold))
                    .foregroundStyle(AppTheme.textSecondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help(
                isExpanded
                    ? "Collapse spectroscopy"
                    : "Expand spectroscopy"
            )
            .accessibilityLabel(
                isExpanded
                    ? "Collapse spectroscopy drawer"
                    : "Expand spectroscopy drawer"
            )

            if !compact {
                Text("Spectroscopy")
                    .font(AppTheme.Typography.section)
                    .foregroundStyle(AppTheme.textPrimary)
            }

            if let activeGroup = presentation.activeGroup {
                drawerKindPill(activeGroup.group.kind.label)
            }

            if groups.count > 1 {
                Picker(
                    "Spectrum group",
                    selection: Binding(
                        get: {
                            presentation.activeGroup?.id ?? ""
                        },
                        set: {
                            model
                                .activateSingleSpectroscopyGroup(
                                    $0
                                )
                        }
                    )
                ) {
                    ForEach(
                        Array(groups.enumerated()),
                        id: \.element.id
                    ) { index, group in
                        Text(
                            "Group \(index + 1): "
                                + "\(group.group.title) · "
                                + group.columnSummary
                        )
                        .tag(group.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: compact ? 145 : 240)
                .accessibilityLabel("Spectrum group")
            } else if let activeGroup = presentation.activeGroup {
                if activeGroup.group.title.caseInsensitiveCompare(
                    activeGroup.group.kind.label
                ) != .orderedSame {
                    Text(activeGroup.group.title)
                        .font(AppTheme.Typography.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(AppTheme.textSecondary)
                        .frame(maxWidth: compact ? 140 : nil)
                }
            } else if compact {
                Text("Spectroscopy")
                    .font(AppTheme.Typography.section)
                    .foregroundStyle(AppTheme.textPrimary)
            }

            Spacer(minLength: AppTheme.Spacing.sm)

            if presentation.activeGroup != nil {
                Text(
                    compact
                        ? "\(presentation.visibleCount)"
                            + "/\(presentation.totalCount)"
                        : presentation.visibleCountText
                )
                .font(AppTheme.Typography.meta.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
                .padding(.horizontal, AppTheme.Spacing.sm)
                .padding(.vertical, 3)
                .background(
                    Capsule().fill(AppTheme.bgRaised)
                )
                .overlay(
                    Capsule().stroke(AppTheme.borderSubtle, lineWidth: 1)
                )
                .accessibilityLabel(
                    presentation.visibleCountText
                )
            }
        }
        .padding(.horizontal, AppTheme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func drawerKindPill(_ label: String) -> some View {
        Text(label)
            .font(AppTheme.Typography.meta.weight(.semibold))
            .foregroundStyle(AppTheme.textSecondary)
            .lineLimit(1)
            .padding(.horizontal, AppTheme.Spacing.sm)
            .padding(.vertical, 2)
            .background(
                AppTheme.Radius.shape(AppTheme.Radius.badge)
                    .fill(AppTheme.bgRaised)
            )
            .overlay(
                AppTheme.Radius.shape(AppTheme.Radius.badge)
                    .stroke(AppTheme.borderSubtle, lineWidth: 1)
            )
            .accessibilityLabel("Spectroscopy kind: \(label)")
    }

    @ViewBuilder
    private var drawerContent: some View {
        switch presentation.availability {
        case .noAssociatedSpectra:
            drawerEmptyState(
                icon: "waveform.path.ecg",
                title: "No Associated Spectra",
                message:
                    "Associate DAT files in the sidebar to "
                    + "show a spectrum here."
            )
        case .activeGroupHasNoVisibleCurves, .ready:
            if let activeGroup = presentation.activeGroup {
                drawerGroupContent(activeGroup)
            }
        }
    }

    private func drawerGroupContent(
        _ activeGroup: PresentedSpectroscopyGroup
    ) -> some View {
        GeometryReader { proxy in
            if proxy.size.width >= 560 {
                let legendWidth = min(
                    CGFloat(228),
                    max(CGFloat(196), proxy.size.width * 0.28)
                )
                HStack(spacing: AppTheme.Spacing.md) {
                    drawerPlot(activeGroup)
                        .frame(
                            maxWidth: .infinity,
                            maxHeight: .infinity
                        )

                    SpectroscopyLegend(
                        model: model,
                        presentation: activeGroup
                    )
                    .equatable()
                    .frame(width: legendWidth)
                }
                .padding(.horizontal, AppTheme.Spacing.md)
                .padding(.bottom, AppTheme.Spacing.md)
            } else {
                ZStack(alignment: .topTrailing) {
                    drawerPlot(activeGroup)
                        .frame(
                            maxWidth: .infinity,
                            maxHeight: .infinity
                        )

                    Button {
                        isLegendPopoverPresented.toggle()
                    } label: {
                        Label(
                            "Curves \(activeGroup.visibleSpectra.count)"
                                + "/\(activeGroup.allSpectra.count)",
                            systemImage: "list.bullet"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .padding(AppTheme.Spacing.sm)
                    .popover(
                        isPresented:
                            $isLegendPopoverPresented,
                        arrowEdge: .bottom
                    ) {
                        SpectroscopyLegend(
                            model: model,
                            presentation: activeGroup
                        )
                        .equatable()
                        .frame(width: 310, height: 320)
                    }
                    .accessibilityLabel(
                        "Show spectrum curve legend"
                    )
                }
                .padding(.horizontal, AppTheme.Spacing.md)
                .padding(.bottom, AppTheme.Spacing.md)
            }
        }
    }

    @ViewBuilder
    private func drawerPlot(
        _ activeGroup: PresentedSpectroscopyGroup
    ) -> some View {
        if activeGroup.visibleSpectra.isEmpty {
            drawerEmptyState(
                icon: "eye.slash",
                title: "No Visible Curves in This Group",
                message:
                    "Use the curve legend to show a spectrum "
                    + "and restore the plot."
            )
            .background(AppTheme.bgRaised)
            .clipShape(AppTheme.Radius.shape(AppTheme.Radius.control))
            .overlay {
                AppTheme.Radius.shape(AppTheme.Radius.control)
                    .stroke(AppTheme.borderSubtle, lineWidth: 1)
            }
        } else {
            let context = model.resolvedPlotContext(for: activeGroup)
            SpectroscopyPlotView(
                group: context.group,
                spectra: context.visibleSpectra,
                xColumn: context.xColumn,
                yColumn: context.yColumn,
                focusedSpectrumID:
                    model.singleSpectroscopyState
                        .focusedSpectrumID,
                liveResizing: isResizing,
                showsHoverCrosshair: true,
                curveErrors: context.curveErrors
            )
            .id(
                "\(activeGroup.renderID)|"
                    + "\(context.xColumn)|\(context.yColumn)"
            )
            .clipShape(AppTheme.Radius.shape(AppTheme.Radius.control))
            .overlay {
                AppTheme.Radius.shape(AppTheme.Radius.control)
                    .stroke(AppTheme.borderSubtle, lineWidth: 1)
            }
            .help(
                context.errorMessages.isEmpty
                    ? "\(context.group.title) for \(context.group.sxmFilename)"
                    : "\(context.group.title) for \(context.group.sxmFilename)\n"
                        + context.errorMessages.joined(separator: "\n")
            )
            .task(id: context.loadTaskID) {
                guard context.loadTaskID != nil else { return }
                await model.ensureCurvesLoaded(for: activeGroup.group)
            }
        }
    }

    private func drawerEmptyState(
        icon: String,
        title: String,
        message: String
    ) -> some View {
        VStack(spacing: AppTheme.Spacing.sm) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(AppTheme.textSecondary)
            Text(title)
                .font(AppTheme.Typography.section)
                .foregroundStyle(AppTheme.textPrimary)
            Text(message)
                .font(AppTheme.Typography.secondary)
                .foregroundStyle(AppTheme.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(AppTheme.Spacing.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
    }
}

struct SpectroscopyLegend: View, Equatable {
    let model: AppModel
    let presentation: PresentedSpectroscopyGroup
    let focusedSpectrumID: SpectroscopyFile.ID?
    let canModifyVisibility: Bool
    let displayIndexBySpectrumID: [SpectroscopyFile.ID: Int]

    init(
        model: AppModel,
        presentation: PresentedSpectroscopyGroup
    ) {
        self.model = model
        self.presentation = presentation
        focusedSpectrumID = model.singleSpectroscopyState.focusedSpectrumID
        canModifyVisibility = model.canModifySpectrumVisibility
        let groups = model.spectroscopy.spectrumGroupsByFileID[presentation.group.sxmID] ?? []
        displayIndexBySpectrumID = SpectroscopyMarkerIndexing.indexMap(
            forGroups: groups,
            fallbackSpectra: presentation.allSpectra
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTheme.Spacing.sm) {
            HStack {
                Text("Curves")
                    .font(AppTheme.Typography.section)
                    .foregroundStyle(AppTheme.textPrimary)
                Spacer()
                Text(
                    "\(presentation.visibleSpectra.count)"
                        + "/\(presentation.allSpectra.count)"
                )
                .font(AppTheme.Typography.meta.monospacedDigit())
                .foregroundStyle(AppTheme.textSecondary)
            }

            ScrollView {
                LazyVStack(spacing: AppTheme.Spacing.xs) {
                    ForEach(presentation.allSpectra) { spectrum in
                        SpectroscopyLegendRow(
                            model: model,
                            spectrum: spectrum,
                            displayIndex: displayIndexBySpectrumID[spectrum.id]
                        )
                    }
                }
            }
        }
        .padding(AppTheme.Spacing.sm)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .fill(AppTheme.bgRaised)
        )
        .overlay {
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .stroke(AppTheme.borderSubtle, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Spectrum curve legend")
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model
            && lhs.presentation.id == rhs.presentation.id
            && lhs.presentation.allSpectra.map(\.id)
                == rhs.presentation.allSpectra.map(\.id)
            && lhs.presentation.visibleSpectra.map(\.id)
                == rhs.presentation.visibleSpectra.map(\.id)
            && lhs.focusedSpectrumID == rhs.focusedSpectrumID
            && lhs.canModifyVisibility == rhs.canModifyVisibility
            && lhs.displayIndexBySpectrumID == rhs.displayIndexBySpectrumID
    }
}

private struct SpectroscopyLegendRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let model: AppModel
    let spectrum: SpectroscopyFile
    let displayIndex: Int?

    private var isVisible: Bool {
        model.isSpectrumVisible(spectrum)
    }

    private var isFocused: Bool {
        model.singleSpectroscopyState.focusedSpectrumID
            == spectrum.id
    }

    private var visualStyle: SpectrumVisualStyle {
        spectrumVisualStyle(for: spectrum)
    }

    var body: some View {
        let badgeColor = spectrumColor(visualStyle, for: colorScheme)
        let badgeForeground = spectrumContrastForeground(visualStyle, for: colorScheme)

        HStack(spacing: AppTheme.Spacing.sm) {
            Toggle(
                "Show \(spectrum.filename)",
                isOn: Binding(
                    get: { isVisible },
                    set: {
                        model.setSpectrum(
                            spectrum,
                            visible: $0
                        )
                    }
                )
            )
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 16)
            .disabled(!model.canModifySpectrumVisibility)

            Button {
                model.focusSingleSpectrum(spectrum)
            } label: {
                HStack(spacing: AppTheme.Spacing.xs) {
                    if let displayIndex {
                        Text("\(displayIndex)")
                            .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                            .foregroundStyle(badgeForeground)
                            .minimumScaleFactor(0.65)
                            .lineLimit(1)
                            .frame(width: 16, height: 16)
                            .background(Circle().fill(badgeColor))
                            .opacity(
                                isVisible
                                    ? 1.0
                                    : AppTheme.Opacity.stalePlaceholder
                            )
                    }

                    SpectrumStyleGlyph(
                        spectrum: spectrum,
                        width: 18,
                        lineWidth: 2.0
                    )
                    .opacity(
                        isVisible
                            ? 1.0
                            : AppTheme.Opacity.stalePlaceholder
                    )

                    Text(spectrum.filename)
                        .font(AppTheme.Typography.meta)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(
                            isVisible
                                ? AppTheme.textPrimary
                                : AppTheme.textSecondary
                        )

                    Spacer(minLength: 0)

                    if isFocused {
                        Image(systemName: "scope")
                            .font(AppTheme.Typography.meta)
                            .foregroundStyle(Color.accentColor)
                    } else if !isVisible {
                        Image(systemName: "eye.slash")
                            .font(AppTheme.Typography.meta)
                            .foregroundStyle(AppTheme.textSecondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isVisible)
            .accessibilityLabel(spectrum.filename)
            .accessibilityValue(
                [
                    displayIndex.map { "Marker \($0)" },
                    spectrumStyleDescription(for: spectrum),
                    isVisible ? "Visible" : "Hidden",
                    isFocused ? "Focused" : "Not focused",
                ]
                .compactMap { $0 }
                .joined(separator: ", ")
            )
            .accessibilityAddTraits(
                isFocused ? .isSelected : []
            )
        }
        .padding(.horizontal, AppTheme.Spacing.sm)
        .padding(.vertical, AppTheme.Spacing.xs)
        .background(
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .fill(isFocused ? AppTheme.bgSelected : Color.clear)
        )
        .overlay {
            AppTheme.Radius.shape(AppTheme.Radius.control)
                .stroke(
                    isFocused
                        ? Color.accentColor.opacity(AppTheme.Opacity.focusHalo)
                        : Color.clear,
                    lineWidth: 1
                )
        }
        .help(
            isVisible
                ? (displayIndex.map { "#\($0) · \(spectrum.filename) — Click to focus" }
                    ?? "\(spectrum.filename) — Click to focus")
                : "\(spectrum.filename) — Show to focus"
        )
    }
}
