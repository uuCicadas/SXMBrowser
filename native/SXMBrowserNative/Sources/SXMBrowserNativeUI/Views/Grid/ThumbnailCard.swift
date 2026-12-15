import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

struct SpectroscopyMarker: Equatable, Identifiable, Sendable {
    let id: SpectroscopyFile.ID
    let normalizedPosition: CGPoint
    let visualStyle: SpectrumVisualStyle
    let displayIndex: Int
}

internal enum GridCardMetadataFormatter {
    static func channelLabel(for file: SXMMetadata) -> String? {
        guard let raw = file.defaultChannel ?? file.channels.first?.name else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return isFrequencyShiftChannel(trimmed) ? "Δf" : trimmed
    }

    static func pixelLabel(for file: SXMMetadata) -> String? {
        let width = file.pixels.width
        let height = file.pixels.height
        guard width > 0, height > 0 else { return nil }
        if width == height {
            return "\(width)²"
        }
        return "\(width)×\(height)"
    }

    static func detailLine1(for file: SXMMetadata) -> String {
        let parts = [
            channelLabel(for: file),
            AppTheme.formattedScanFootprint(file.scanRange),
            pixelLabel(for: file),
        ].compactMap { $0 }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    static func detailLine2(
        for summary: SXMCardSummary,
        relativeTo referenceDate: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        let timeText = summary.formattedTimestamp(
            relativeTo: referenceDate,
            calendar: calendar
        )
        var parts: [String] = []
        if let bias = summary.formattedBias {
            parts.append(bias)
        }
        if let setpoint = summary.formattedSetpoint {
            parts.append(setpoint)
        }
        if timeText != "—" {
            parts.append(timeText)
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

struct ThumbnailCard<ContextMenuContent: View>: View, Equatable {
    @Environment(\.colorSchemeContrast)
    private var colorSchemeContrast

    let file: SXMMetadata
    let cardSummary: SXMCardSummary
    let isSelected: Bool
    let isCurrent: Bool
    let spectrumCount: Int
    let markers: [SpectroscopyMarker]
    let previewPalette: PaletteName
    let invalidationToken: UInt64
    let onAction: @MainActor (GridCardClickDisposition) -> Void
    let onSelectAccessibility: @MainActor () -> Void
    let onOpenSingleAccessibility: @MainActor () -> Void
    let onLoadThumbnail: @MainActor () async -> NSImage?
    @ViewBuilder let contextMenuContent: () -> ContextMenuContent

    @State private var image: NSImage?
    @State private var isHovered = false

    private var isHighlighted: Bool {
        isSelected || isCurrent
    }

    private var previewChannelName: String {
        file.defaultChannel ?? file.channels.first?.name ?? ""
    }

    private var thumbnailTaskID: String {
        let modifiedBits = String(file.modifiedTime.timeIntervalSince1970.bitPattern, radix: 16)
        return [
            file.id.uuidString,
            modifiedBits,
            String(invalidationToken),
            previewChannelName,
            previewPalette.rawValue,
        ].joined(separator: "|")
    }

    private var borderColor: Color {
        if isHighlighted {
            return Color.accentColor
        }
        return isHovered ? AppTheme.borderStrong : AppTheme.borderSubtle
    }

    private var borderLineWidth: CGFloat {
        if isHighlighted {
            return colorSchemeContrast == .increased ? 3 : 2
        }
        return colorSchemeContrast == .increased ? 1.5 : 1
    }

    var body: some View {
        let cardShape = AppTheme.Radius.shape(AppTheme.Radius.card)
        let topMediaShape = UnevenRoundedRectangle(
            topLeadingRadius: AppTheme.Radius.card,
            bottomLeadingRadius: 0,
            bottomTrailingRadius: 0,
            topTrailingRadius: AppTheme.Radius.card,
            style: .continuous
        )
        let line1 = GridCardMetadataFormatter.detailLine1(for: file)
        let line2 = GridCardMetadataFormatter.detailLine2(for: cardSummary)

        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                AppTheme.bgRaised

                if let image {
                    let imageAspect = Self.aspectRatio(for: image, fallbackFile: file)
                    ZStack {
                        MissingDataBackdrop(tileSize: 6)
                        LayerImageView(
                            image: image,
                            scaling: .aspectFit,
                            filter: .linear
                        )
                    }
                    .aspectRatio(imageAspect, contentMode: .fit)

                    if !markers.isEmpty {
                        GridThumbnailMarkerOverlay(
                            markers: markers,
                            imageAspect: imageAspect
                        )
                    }
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipShape(topMediaShape)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(AppTheme.borderSubtle)
                    .frame(height: 1)
            }

            VStack(alignment: .leading, spacing: AppTheme.Spacing.xs) {
                HStack(spacing: AppTheme.Spacing.xs) {
                    Text(file.filename)
                        .font(AppTheme.Typography.secondary.weight(.semibold))
                        .foregroundStyle(isHighlighted ? Color.accentColor : AppTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: AppTheme.Spacing.xs)

                    if spectrumCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "waveform.path.ecg")
                                .font(AppTheme.Typography.plotAxis.weight(.semibold))
                            Text("\(spectrumCount)")
                                .font(AppTheme.Typography.meta.weight(.semibold).monospacedDigit())
                        }
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            AppTheme.Radius.shape(AppTheme.Radius.badge)
                                .fill(AppTheme.bgRaised)
                        )
                        .overlay(
                            AppTheme.Radius.shape(AppTheme.Radius.badge)
                                .stroke(AppTheme.borderSubtle, lineWidth: 1)
                        )
                        .foregroundStyle(AppTheme.textSecondary)
                        .fixedSize()
                    }
                }

                Text(line1)
                    .font(AppTheme.Typography.meta.monospacedDigit())
                    .foregroundStyle(AppTheme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(line2)
                    .font(AppTheme.Typography.meta.monospacedDigit())
                    .foregroundStyle(AppTheme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(AppTheme.Spacing.sm)
        }
        .background(AppTheme.bgCard)
        .clipShape(cardShape)
        .contentShape(cardShape)
        .onHover { isHovered = $0 }
        .overlay {
            InstantClickOverlay(onAction: onAction)
        }
        .overlay {
            cardShape
                .stroke(borderColor, lineWidth: borderLineWidth)
                .browserMotion(.feedback, value: isHovered)
                .allowsHitTesting(false)
        }
        .contextMenu(menuItems: contextMenuContent)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(file.filename)
        .accessibilityValue(accessibilityDescription(line1: line1, line2: line2))
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(
            isSelected ? .isSelected : []
        )
        .accessibilityHint(
            "Activate to select. Open action shows Single view."
        )
        .accessibilityAction {
            onSelectAccessibility()
        }
        .accessibilityAction(named: "Open in Single view") {
            onOpenSingleAccessibility()
        }
        .task(id: thumbnailTaskID) {
            let thumbnail = await onLoadThumbnail()
            guard !Task.isCancelled else { return }
            image = thumbnail
        }
    }

    private func accessibilityDescription(line1: String, line2: String) -> String {
        var parts: [String] = [
            isCurrent
                ? "Current file"
                : (isSelected ? "Selected file" : "Not selected"),
            "\(file.pixels.width) by \(file.pixels.height) pixels",
        ]
        if let channel = file.defaultChannel {
            parts.append("Channel \(channel)")
        }
        if spectrumCount > 0 {
            parts.append(spectrumCount == 1 ? "1 spectrum" : "\(spectrumCount) spectra")
        }
        if line1 != "—" {
            parts.append(line1)
        }
        if line2 != "—" {
            parts.append(line2)
        }
        return parts.joined(separator: ", ")
    }

    private static func aspectRatio(for image: NSImage, fallbackFile: SXMMetadata) -> CGSize {
        if image.size.width > 0, image.size.height > 0 {
            return image.size
        }
        return CGSize(
            width: max(1, fallbackFile.pixels.width),
            height: max(1, fallbackFile.pixels.height)
        )
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.file.id == rhs.file.id
            && lhs.file.modifiedTime == rhs.file.modifiedTime
            && lhs.file.filename == rhs.file.filename
            && lhs.file.path == rhs.file.path
            && lhs.file.pixels.width == rhs.file.pixels.width
            && lhs.file.pixels.height == rhs.file.pixels.height
            && lhs.file.scanRange?.x == rhs.file.scanRange?.x
            && lhs.file.scanRange?.y == rhs.file.scanRange?.y
            && lhs.file.defaultChannel == rhs.file.defaultChannel
            && lhs.file.channels == rhs.file.channels
            && lhs.cardSummary == rhs.cardSummary
            && lhs.isSelected == rhs.isSelected
            && lhs.isCurrent == rhs.isCurrent
            && lhs.spectrumCount == rhs.spectrumCount
            && lhs.markers == rhs.markers
            && lhs.previewPalette == rhs.previewPalette
            && lhs.invalidationToken == rhs.invalidationToken
    }
}

extension ThumbnailCard where ContextMenuContent == EmptyView {
    init(
        file: SXMMetadata,
        cardSummary: SXMCardSummary,
        isSelected: Bool,
        isCurrent: Bool,
        spectrumCount: Int,
        markers: [SpectroscopyMarker],
        previewPalette: PaletteName,
        invalidationToken: UInt64,
        onAction: @escaping @MainActor (GridCardClickDisposition) -> Void = { _ in },
        onSelectAccessibility: @escaping @MainActor () -> Void = {},
        onOpenSingleAccessibility: @escaping @MainActor () -> Void = {},
        onLoadThumbnail: @escaping @MainActor () async -> NSImage? = { nil }
    ) {
        self.init(
            file: file,
            cardSummary: cardSummary,
            isSelected: isSelected,
            isCurrent: isCurrent,
            spectrumCount: spectrumCount,
            markers: markers,
            previewPalette: previewPalette,
            invalidationToken: invalidationToken,
            onAction: onAction,
            onSelectAccessibility: onSelectAccessibility,
            onOpenSingleAccessibility: onOpenSingleAccessibility,
            onLoadThumbnail: onLoadThumbnail,
            contextMenuContent: { EmptyView() }
        )
    }
}

internal struct GridThumbnailMarkerOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    let markers: [SpectroscopyMarker]
    let imageAspect: CGSize

    internal static func badgeColors(
        for style: SpectrumVisualStyle,
        colorScheme: ColorScheme
    ) -> (fill: Color, foreground: Color) {
        (
            fill: spectrumColor(style, for: colorScheme),
            foreground: spectrumContrastForeground(style, for: colorScheme)
        )
    }

    var body: some View {
        GeometryReader { proxy in
            let rect = Self.imageRect(in: proxy.size, imageAspect: imageAspect)
            ForEach(markers) { marker in
                let center = CGPoint(
                    x: rect.minX + marker.normalizedPosition.x * rect.width,
                    y: rect.minY + marker.normalizedPosition.y * rect.height
                )
                let colors = Self.badgeColors(
                    for: marker.visualStyle,
                    colorScheme: colorScheme
                )
                ZStack {
                    Circle()
                        .fill(colors.fill)
                    Circle()
                        .stroke(Color.white, lineWidth: 1.5)
                    Text("\(marker.displayIndex)")
                        .font(AppTheme.Typography.plotAxis.weight(.bold))
                        .foregroundStyle(colors.foreground)
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                        .padding(1)
                }
                .frame(width: 16, height: 16)
                .position(center)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private static func imageRect(in size: CGSize, imageAspect: CGSize) -> CGRect {
        let aspect: CGFloat = (imageAspect.width > 0 && imageAspect.height > 0)
            ? (imageAspect.width / imageAspect.height)
            : 1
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
