import AppKit
import SXMBrowserAppCore
import SXMBrowserCore
import SwiftUI

enum AppTheme {
    // MARK: - Dynamic Appearance Variants

    private enum AppearanceVariant {
        case light
        case dark
        case highContrastLight
        case highContrastDark

        private static let primaryNames: [NSAppearance.Name] = [
            .aqua,
            .darkAqua,
            .accessibilityHighContrastAqua,
            .accessibilityHighContrastDarkAqua,
        ]

        private static let vibrantNames: [NSAppearance.Name] = [
            .vibrantLight,
            .vibrantDark,
            .accessibilityHighContrastVibrantLight,
            .accessibilityHighContrastVibrantDark,
        ]

        init(appearance: NSAppearance) {
            if let matched = appearance.bestMatch(from: Self.primaryNames) {
                switch matched {
                case .darkAqua:
                    self = .dark
                case .accessibilityHighContrastAqua:
                    self = .highContrastLight
                case .accessibilityHighContrastDarkAqua:
                    self = .highContrastDark
                default:
                    self = .light
                }
                return
            }
            switch appearance.bestMatch(from: Self.vibrantNames) {
            case .vibrantDark:
                self = .dark
            case .accessibilityHighContrastVibrantLight:
                self = .highContrastLight
            case .accessibilityHighContrastVibrantDark:
                self = .highContrastDark
            default:
                self = .light
            }
        }
    }

    // MARK: - Dynamic NSColor Tokens (Pure Swift, No Asset Catalog)

    enum NS {
        private static func srgb(_ hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
            NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
                green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                blue: CGFloat(hex & 0xFF) / 255.0,
                alpha: alpha
            )
        }

        private static func dynamic(
            light: UInt32,
            dark: UInt32,
            highContrastLight: UInt32? = nil,
            highContrastDark: UInt32? = nil,
            lightAlpha: CGFloat = 1.0,
            darkAlpha: CGFloat = 1.0,
            highContrastLightAlpha: CGFloat? = nil,
            highContrastDarkAlpha: CGFloat? = nil
        ) -> NSColor {
            NSColor(name: nil) { appearance in
                switch AppearanceVariant(appearance: appearance) {
                case .light:
                    srgb(light, alpha: lightAlpha)
                case .dark:
                    srgb(dark, alpha: darkAlpha)
                case .highContrastLight:
                    srgb(
                        highContrastLight ?? light,
                        alpha: highContrastLightAlpha ?? lightAlpha
                    )
                case .highContrastDark:
                    srgb(
                        highContrastDark ?? dark,
                        alpha: highContrastDarkAlpha ?? darkAlpha
                    )
                }
            }
        }

        private static func dynamicProvider(
            _ resolver: @escaping @Sendable (NSAppearance, AppearanceVariant) -> NSColor
        ) -> NSColor {
            NSColor(name: nil) { appearance in
                resolver(appearance, AppearanceVariant(appearance: appearance))
            }
        }

        // Surfaces
        static let bgStage = dynamic(light: 0xE9E9EA, dark: 0x161617)
        static let bgCard = dynamic(light: 0xFFFFFF, dark: 0x222224)
        static let bgRaised = dynamic(light: 0xF6F6F7, dark: 0x1C1C1E)
        static let bgSelected = dynamicProvider { appearance, variant in
            var accent: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                accent = NSColor.controlAccentColor.usingColorSpace(.sRGB)
            }
            let resolvedAccent = accent ?? srgb(
                variant == .dark || variant == .highContrastDark ? 0x0A84FF : 0x007AFF
            )
            let card: NSColor
            let fraction: CGFloat
            switch variant {
            case .light:
                card = srgb(0xFFFFFF)
                fraction = Opacity.selectedLight
            case .highContrastLight:
                card = srgb(0xFFFFFF)
                fraction = Opacity.selectedLightHighContrast
            case .dark:
                card = srgb(0x222224)
                fraction = Opacity.selectedDark
            case .highContrastDark:
                card = srgb(0x222224)
                fraction = Opacity.selectedDarkHighContrast
            }
            return card.blended(withFraction: fraction, of: resolvedAccent)
                ?? resolvedAccent.withAlphaComponent(fraction)
        }
        static let subtleFill = dynamic(
            light: 0x000000,
            dark: 0xFFFFFF,
            lightAlpha: 0.055,
            darkAlpha: 0.075,
            highContrastLightAlpha: 0.10,
            highContrastDarkAlpha: 0.14
        )

        // Borders
        static let borderSubtle = dynamic(
            light: 0xD9D9DC,
            dark: 0x3A3A3D,
            highContrastLight: 0x8E8E93,
            highContrastDark: 0x6C6C70
        )
        static let borderStrong = dynamic(
            light: 0x8E8E93,
            dark: 0x6C6C70,
            highContrastLight: 0x48484A,
            highContrastDark: 0xAEAEB2
        )

        // Text
        static let textPrimary = dynamic(
            light: 0x1D1D1F,
            dark: 0xECECEE,
            highContrastLight: 0x000000,
            highContrastDark: 0xFFFFFF
        )
        static let textSecondary = dynamic(
            light: 0x55585E,
            dark: 0xA8ABB1,
            highContrastLight: 0x3A3C40,
            highContrastDark: 0xC7C9CE
        )
        static let textTertiary = dynamic(
            light: 0x6E7178,
            dark: 0x8A8D93,
            highContrastLight: 0x4E5157,
            highContrastDark: 0xA8ABB1
        )

        // Semantic Status
        static let statusOk = dynamic(
            light: 0x1E7B34,
            dark: 0x4CD07D,
            highContrastLight: 0x145E26,
            highContrastDark: 0x6CE097
        )
        static let statusOkBackground = dynamic(
            light: 0xF3FAF5,
            dark: 0x4CD07D,
            highContrastLight: 0xEAF6ED,
            highContrastDark: 0x4CD07D,
            lightAlpha: 1.0,
            darkAlpha: Opacity.statusTintDark,
            highContrastLightAlpha: 1.0,
            highContrastDarkAlpha: Opacity.statusTintDarkHighContrast
        )
        static let statusWarn = dynamic(
            light: 0x9A5B00,
            dark: 0xFFB340,
            highContrastLight: 0x7A4600,
            highContrastDark: 0xFFC466
        )
        static let statusWarnBackground = dynamic(
            light: 0xFCF8F0,
            dark: 0xFFB340,
            highContrastLight: 0xF9F2E2,
            highContrastDark: 0xFFB340,
            lightAlpha: 1.0,
            darkAlpha: Opacity.statusTintDark,
            highContrastLightAlpha: 1.0,
            highContrastDarkAlpha: Opacity.statusTintDarkHighContrast
        )
        static let statusError = dynamic(
            light: 0xB3261E,
            dark: 0xFF6B60,
            highContrastLight: 0x8F1B14,
            highContrastDark: 0xFF877E
        )
        static let statusErrorBackground = dynamic(
            light: 0xFDF2F2,
            dark: 0xFF6B60,
            highContrastLight: 0xFBE7E7,
            highContrastDark: 0xFF6B60,
            lightAlpha: 1.0,
            darkAlpha: Opacity.statusErrorTintDark,
            highContrastLightAlpha: 1.0,
            highContrastDarkAlpha: Opacity.statusErrorTintDarkHighContrast
        )
        static let statusInfo = dynamic(
            light: 0x0B63C5,
            dark: 0x5AA9FF,
            highContrastLight: 0x074B99,
            highContrastDark: 0x7DC0FF
        )
        static let statusInfoBackground = dynamic(
            light: 0xF0F6FD,
            dark: 0x5AA9FF,
            highContrastLight: 0xE5F0FC,
            highContrastDark: 0x5AA9FF,
            lightAlpha: 1.0,
            darkAlpha: Opacity.statusTintDark,
            highContrastLightAlpha: 1.0,
            highContrastDarkAlpha: Opacity.statusTintDarkHighContrast
        )

        // Plot / Histogram / Missing Data Checkerboard
        static let plotCanvasBackground = dynamic(
            light: 0xFFFFFF,
            dark: 0x18181A,
            highContrastLight: 0xFFFFFF,
            highContrastDark: 0x141416
        )
        static let plotBorder = borderStrong
        static let plotMajorGrid = dynamic(
            light: 0x000000,
            dark: 0xFFFFFF,
            lightAlpha: 0.08,
            darkAlpha: 0.09,
            highContrastLightAlpha: 0.18,
            highContrastDarkAlpha: 0.20
        )
        static let plotZeroLine = dynamic(
            light: 0x000000,
            dark: 0xFFFFFF,
            lightAlpha: 0.24,
            darkAlpha: 0.28,
            highContrastLightAlpha: 0.45,
            highContrastDarkAlpha: 0.48
        )
        static let plotAxisText = textSecondary
        static let plotBadgeBackground = dynamic(
            light: 0xF6F6F7,
            dark: 0x1C1C1E,
            lightAlpha: 0.94,
            darkAlpha: 0.92,
            highContrastLightAlpha: 1.0,
            highContrastDarkAlpha: 1.0
        )
        static let histogramBarFill = dynamic(
            light: 0xC99A2E,
            dark: 0xE0B857,
            highContrastLight: 0xA6780E,
            highContrastDark: 0xF5CE6B,
            lightAlpha: 0.76,
            darkAlpha: 0.78,
            highContrastLightAlpha: 0.86,
            highContrastDarkAlpha: 0.88
        )
        static let histogramBarStroke = dynamic(
            light: 0x8F680C,
            dark: 0xFCD166,
            highContrastLight: 0x6B4D00,
            highContrastDark: 0xFFE08A
        )
        static let histogramClipOverlay = dynamic(
            light: 0x000000,
            dark: 0x000000,
            lightAlpha: 0.10,
            darkAlpha: 0.40,
            highContrastLightAlpha: 0.20,
            highContrastDarkAlpha: 0.55
        )
        static let histogramHandleStroke = dynamic(
            light: 0x0B63C5,
            dark: 0x5AA9FF,
            highContrastLight: 0x074B99,
            highContrastDark: 0x7DC0FF
        )
        static let missingDataLightTile = dynamic(
            light: 0xF2F2F2,
            dark: 0x242424,
            highContrastLight: 0xFAFAFA,
            highContrastDark: 0x2E2E2E
        )
        static let missingDataDarkTile = dynamic(
            light: 0xE2E2E2,
            dark: 0x1A1A1A,
            highContrastLight: 0xCFCFCF,
            highContrastDark: 0x121212
        )
    }

    // MARK: - SwiftUI Semantic Color Tokens

    static let bgStage = Color(nsColor: NS.bgStage)
    static let bgCard = Color(nsColor: NS.bgCard)
    static let bgRaised = Color(nsColor: NS.bgRaised)
    static let bgSelected = Color(nsColor: NS.bgSelected)

    static let borderSubtle = Color(nsColor: NS.borderSubtle)
    static let borderStrong = Color(nsColor: NS.borderStrong)

    static let textPrimary = Color(nsColor: NS.textPrimary)
    static let textSecondary = Color(nsColor: NS.textSecondary)
    static let textTertiary = Color(nsColor: NS.textTertiary)

    static let statusOk = Color(nsColor: NS.statusOk)
    static let statusOkBackground = Color(nsColor: NS.statusOkBackground)
    static let statusWarn = Color(nsColor: NS.statusWarn)
    static let statusWarnBackground = Color(nsColor: NS.statusWarnBackground)
    static let statusError = Color(nsColor: NS.statusError)
    static let statusErrorBackground = Color(nsColor: NS.statusErrorBackground)
    static let statusInfo = Color(nsColor: NS.statusInfo)
    static let statusInfoBackground = Color(nsColor: NS.statusInfoBackground)

    static let plotCanvasBackground = Color(nsColor: NS.plotCanvasBackground)
    static let plotBorder = Color(nsColor: NS.plotBorder)
    static let plotMajorGrid = Color(nsColor: NS.plotMajorGrid)
    static let plotZeroLine = Color(nsColor: NS.plotZeroLine)
    static let plotAxisText = Color(nsColor: NS.plotAxisText)
    static let plotBadgeBackground = Color(nsColor: NS.plotBadgeBackground)

    static let histogramBarFill = Color(nsColor: NS.histogramBarFill)
    static let histogramBarStroke = Color(nsColor: NS.histogramBarStroke)
    static let histogramClipOverlay = Color(nsColor: NS.histogramClipOverlay)
    static let histogramHandleStroke = Color(nsColor: NS.histogramHandleStroke)

    static let missingDataLightTile = Color(nsColor: NS.missingDataLightTile)
    static let missingDataDarkTile = Color(nsColor: NS.missingDataDarkTile)

    // MARK: - Constrained Design Scale Tokens (§4.3)

    enum Typography {
        static let plotAxisSize: CGFloat = 10
        static let metaSize: CGFloat = 11
        static let secondarySize: CGFloat = 12
        static let bodySize: CGFloat = 13
        static let sectionSize: CGFloat = 13
        static let emptyTitleSize: CGFloat = 15

        static let plotAxis = Font.system(size: plotAxisSize, design: .monospaced)
        static let meta = Font.system(size: metaSize)
        static let secondary = Font.system(size: secondarySize)
        static let body = Font.system(size: bodySize)
        static let section = Font.system(size: sectionSize, weight: .semibold)
        static let emptyTitle = Font.system(size: emptyTitleSize, weight: .semibold)
    }

    enum Spacing {
        static let gridStep: CGFloat = 4
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
    }

    enum Radius {
        static let badge: CGFloat = 4
        static let control: CGFloat = 6
        static let card: CGFloat = 10
        static let modal: CGFloat = 14

        static func shape(_ radius: CGFloat) -> RoundedRectangle {
            RoundedRectangle(cornerRadius: radius, style: .continuous)
        }
    }

    enum Opacity {
        static let hoverTint: Double = 0.05
        static let subtleTint: Double = 0.08
        static let statusErrorTintDark: Double = 0.14
        static let statusErrorTintDarkHighContrast: Double = 0.18
        static let selectedLight: Double = 0.14
        static let selectedLightHighContrast: Double = 0.20
        static let statusTintDark: Double = 0.16
        static let statusTintDarkHighContrast: Double = 0.20
        static let elevatedShadow: Double = 0.18
        static let selectedDark: Double = 0.22
        static let selectedDarkHighContrast: Double = 0.28
        static let borderMuted: Double = 0.35
        static let hoverBorder: Double = 0.45
        static let disabled: Double = 0.45
        static let focusHalo: Double = 0.55
        static let stalePlaceholder: Double = 0.78
        static let emphasis: Double = 0.80
        static let backdropScrim: Double = 0.88
    }

    // MARK: - Legacy Wrappers (Retained Until M4b View Migration)

    static let page = Color(nsColor: .windowBackgroundColor)
    static let sidebar = Color(nsColor: .controlBackgroundColor)
    static let stage = bgStage
    static let separator = borderSubtle
    static let subtleFill = Color(nsColor: NS.subtleFill)

    static func gridStage(for _: ColorScheme) -> Color { bgStage }
    static func cardSurface(for _: ColorScheme) -> Color { bgCard }
    static func selectedTile(for _: ColorScheme) -> Color { bgSelected }
    static func imageWell(for _: ColorScheme) -> Color { bgRaised }
    static func tileBorder(for _: ColorScheme) -> Color { borderSubtle }
    static func elevatedCard(for _: ColorScheme) -> Color { bgCard }
    static func hairlineBorder(for _: ColorScheme) -> Color { borderSubtle }
    static func plotCanvasBackground(for _: ColorScheme) -> Color { plotCanvasBackground }
    static func plotBorder(for _: ColorScheme) -> Color { plotBorder }
    static func plotMajorGrid(for _: ColorScheme) -> Color { plotMajorGrid }
    static func plotZeroLine(for _: ColorScheme) -> Color { plotZeroLine }
    static func plotAxisText(for _: ColorScheme) -> Color { plotAxisText }
    static func plotBadgeBackground(for _: ColorScheme) -> Color { plotBadgeBackground }
    static func histogramBarFill(for _: ColorScheme) -> Color { histogramBarFill }
    static func histogramBarStroke(for _: ColorScheme) -> Color { histogramBarStroke }
    static func histogramClipOverlay(for _: ColorScheme) -> Color { histogramClipOverlay }
    static func histogramHandleStroke(for _: ColorScheme) -> Color { histogramHandleStroke }
    static func missingDataLightTile(for _: ColorScheme) -> Color { missingDataLightTile }
    static func missingDataDarkTile(for _: ColorScheme) -> Color { missingDataDarkTile }

    // MARK: - Appearance Resolution & WCAG 2.1 Helpers

    static func appearanceName(
        for colorScheme: ColorScheme,
        contrast: ColorSchemeContrast
    ) -> NSAppearance.Name {
        switch (colorScheme, contrast) {
        case (.dark, .increased):
            .accessibilityHighContrastDarkAqua
        case (.dark, _):
            .darkAqua
        case (.light, .increased):
            .accessibilityHighContrastAqua
        case (.light, _):
            .aqua
        @unknown default:
            .aqua
        }
    }

    static func resolvedColor(
        _ dynamicColor: NSColor,
        colorScheme: ColorScheme,
        contrast: ColorSchemeContrast = .standard
    ) -> Color {
        let name = appearanceName(for: colorScheme, contrast: contrast)
        if let appearance = NSAppearance(appearanceNamed: name, bundle: nil) {
            var resolved = dynamicColor
            appearance.performAsCurrentDrawingAppearance {
                if let srgb = dynamicColor.usingColorSpace(.sRGB) {
                    resolved = srgb
                }
            }
            return Color(nsColor: resolved)
        }
        return Color(nsColor: dynamicColor)
    }

    static func sRGBComponents(
        of color: NSColor,
        appearance: NSAppearance? = nil
    ) -> (red: Double, green: Double, blue: Double, alpha: Double)? {
        var resolved: NSColor?
        if let appearance {
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.sRGB)
            }
        } else {
            resolved = color.usingColorSpace(.sRGB)
        }
        guard let srgb = resolved else { return nil }
        return (
            Double(srgb.redComponent),
            Double(srgb.greenComponent),
            Double(srgb.blueComponent),
            Double(srgb.alphaComponent)
        )
    }

    static func composite(
        _ foreground: NSColor,
        over background: NSColor,
        appearance: NSAppearance? = nil
    ) -> (red: Double, green: Double, blue: Double)? {
        guard let fg = sRGBComponents(of: foreground, appearance: appearance),
              let bg = sRGBComponents(of: background, appearance: appearance) else {
            return nil
        }
        let alpha = min(max(fg.alpha, 0), 1)
        return (
            fg.red * alpha + bg.red * (1 - alpha),
            fg.green * alpha + bg.green * (1 - alpha),
            fg.blue * alpha + bg.blue * (1 - alpha)
        )
    }

    static func relativeLuminance(
        of color: NSColor,
        appearance: NSAppearance? = nil
    ) -> Double? {
        guard let c = sRGBComponents(of: color, appearance: appearance) else {
            return nil
        }
        return SpectrumRGBColor.relativeLuminance(
            red: c.red,
            green: c.green,
            blue: c.blue
        )
    }

    static func contrastRatio(
        foreground: NSColor,
        over background: NSColor,
        under backdrop: NSColor? = nil,
        appearance: NSAppearance? = nil
    ) -> Double? {
        let resolvedBackground: (red: Double, green: Double, blue: Double)
        if let backdrop {
            guard let blended = composite(background, over: backdrop, appearance: appearance) else {
                return nil
            }
            resolvedBackground = blended
        } else {
            guard let bg = sRGBComponents(of: background, appearance: appearance) else {
                return nil
            }
            resolvedBackground = (bg.red, bg.green, bg.blue)
        }

        let opaqueBackground = NSColor(
            srgbRed: resolvedBackground.red,
            green: resolvedBackground.green,
            blue: resolvedBackground.blue,
            alpha: 1.0
        )
        guard let resolvedForeground = composite(
            foreground,
            over: opaqueBackground,
            appearance: appearance
        ) else {
            return nil
        }

        return SpectrumRGBColor.contrastRatio(
            red1: resolvedForeground.red,
            green1: resolvedForeground.green,
            blue1: resolvedForeground.blue,
            red2: resolvedBackground.red,
            green2: resolvedBackground.green,
            blue2: resolvedBackground.blue
        )
    }

    // MARK: - Formatting Helpers

    private static let siPrefixes: [(scale: Double, symbol: String)] = [
        (1e9, "G"),
        (1e6, "M"),
        (1e3, "k"),
        (1.0, ""),
        (1e-3, "m"),
        (1e-6, "µ"),
        (1e-9, "n"),
        (1e-12, "p"),
        (1e-15, "f"),
    ]

    static func formattedSI(
        _ value: Double,
        unit: String,
        maxFractionDigits: Int = 2
    ) -> String {
        SXMCardSummary.formattedSI(
            value,
            unit: unit,
            maxFractionDigits: maxFractionDigits
        )
    }

    static func formattedScanFootprint(_ range: InspectorCoordinatePair?) -> String? {
        guard let range else { return nil }
        return formattedScanFootprint((x: range.x, y: range.y))
    }

    static func formattedScanFootprint(_ range: (x: Double, y: Double)?) -> String? {
        guard let range,
              range.x.isFinite, range.y.isFinite,
              range.x > 0, range.y > 0 else {
            return nil
        }
        let dominant = max(range.x, range.y)
        if let prefix = siPrefixes.first(where: { dominant >= $0.scale * 0.9995 }) {
            let minRatio = min(range.x, range.y) / prefix.scale
            if minRatio >= 0.05 {
                let xText = formatScalar(range.x / prefix.scale, maxFractionDigits: 2)
                let yText = formatScalar(range.y / prefix.scale, maxFractionDigits: 2)
                return "\(xText) × \(yText) \(prefix.symbol)m"
            }
        }
        return "\(formattedSI(range.x, unit: "m")) × \(formattedSI(range.y, unit: "m"))"
    }

    static func formattedDuration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        if seconds < 60 {
            return "\(formatScalar(seconds, maxFractionDigits: 1)) s"
        }
        let rounded = Int(seconds.rounded())
        let hours = rounded / 3600
        let minutes = (rounded % 3600) / 60
        let remSeconds = rounded % 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes)m \(remSeconds)s"
    }

    static func formattedTemperature(_ kelvin: Double) -> String {
        guard kelvin.isFinite, kelvin > 0 else { return "—" }
        if kelvin < 20 {
            return String(format: "%.2f K", kelvin)
        }
        return String(format: "%.1f K", kelvin)
    }

    static func formattedFrequencyShift(
        _ value: Double,
        unit: String = "Hz"
    ) -> String {
        guard value.isFinite else { return "—" }
        var number = String(
            format: "%.1f",
            locale: Locale(identifier: "en_US_POSIX"),
            value
        )
        if number == "-0.0" {
            number = "0.0"
        }
        let trimmedUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayUnit = trimmedUnit.isEmpty ? "Hz" : trimmedUnit
        return "\(number) \(displayUnit)"
    }

    private static func formatScalar(_ value: Double, maxFractionDigits: Int) -> String {
        let magnitude = abs(value)
        let digits: Int
        if magnitude >= 100 {
            digits = 0
        } else if magnitude >= 10 {
            digits = min(maxFractionDigits, 1)
        } else {
            digits = maxFractionDigits
        }
        var text = String(format: "%.*f", digits, value)
        if text.contains(".") {
            while text.last == "0" { text.removeLast() }
            if text.last == "." { text.removeLast() }
        }
        return text == "-0" ? "0" : text
    }
}

struct MissingDataBackdrop: View {
    var tileSize: CGFloat = 8
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let light = AppTheme.resolvedColor(
            AppTheme.NS.missingDataLightTile,
            colorScheme: colorScheme,
            contrast: colorSchemeContrast
        )
        let dark = AppTheme.resolvedColor(
            AppTheme.NS.missingDataDarkTile,
            colorScheme: colorScheme,
            contrast: colorSchemeContrast
        )

        Canvas { context, size in
            let step = max(4, tileSize)
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(light))

            let columns = Int(ceil(size.width / step))
            let rows = Int(ceil(size.height / step))
            var darkPath = Path()
            for row in 0..<rows {
                for col in 0..<columns where (row + col).isMultiple(of: 2) {
                    darkPath.addRect(
                        CGRect(
                            x: CGFloat(col) * step,
                            y: CGFloat(row) * step,
                            width: step,
                            height: step
                        )
                    )
                }
            }
            context.fill(darkPath, with: .color(dark))
        }
        .accessibilityHidden(true)
    }
}

private struct CursorModifier: ViewModifier {
    let cursor: NSCursor
    @State private var isPushed = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                if inside {
                    if !isPushed {
                        cursor.push()
                        isPushed = true
                    }
                } else if isPushed {
                    NSCursor.pop()
                    isPushed = false
                }
            }
            .onDisappear {
                if isPushed {
                    NSCursor.pop()
                    isPushed = false
                }
            }
    }
}

extension View {
    func cursor(_ cursor: NSCursor) -> some View {
        modifier(CursorModifier(cursor: cursor))
    }
}
