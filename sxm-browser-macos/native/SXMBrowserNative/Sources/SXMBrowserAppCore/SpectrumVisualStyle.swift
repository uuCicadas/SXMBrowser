import Foundation

public struct SpectrumRGBColor:
    Equatable,
    Hashable,
    Sendable
{
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(
        red: UInt8,
        green: UInt8,
        blue: UInt8
    ) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var normalizedRed: Double {
        Double(red) / 255
    }

    public var normalizedGreen: Double {
        Double(green) / 255
    }

    public var normalizedBlue: Double {
        Double(blue) / 255
    }

    /// WCAG 2.1 relative luminance for this sRGB color.
    public var relativeLuminance: Double {
        Self.relativeLuminance(
            red: normalizedRed,
            green: normalizedGreen,
            blue: normalizedBlue
        )
    }

    /// WCAG 2.1 contrast ratio against another opaque sRGB color.
    public func contrastRatio(
        against other: SpectrumRGBColor
    ) -> Double {
        Self.contrastRatio(
            red1: normalizedRed,
            green1: normalizedGreen,
            blue1: normalizedBlue,
            red2: other.normalizedRed,
            green2: other.normalizedGreen,
            blue2: other.normalizedBlue
        )
    }

    /// Computes WCAG 2.1 relative luminance for normalized sRGB channel values in `0...1`.
    public static func relativeLuminance(
        red: Double,
        green: Double,
        blue: Double
    ) -> Double {
        func linearize(_ channel: Double) -> Double {
            let clamped = min(max(channel, 0), 1)
            return clamped <= 0.03928
                ? clamped / 12.92
                : pow((clamped + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red)
            + 0.7152 * linearize(green)
            + 0.0722 * linearize(blue)
    }

    /// Computes the WCAG 2.1 contrast ratio between two normalized sRGB colors.
    public static func contrastRatio(
        red1: Double,
        green1: Double,
        blue1: Double,
        red2: Double,
        green2: Double,
        blue2: Double
    ) -> Double {
        let lum1 = relativeLuminance(
            red: red1,
            green: green1,
            blue: blue1
        )
        let lum2 = relativeLuminance(
            red: red2,
            green: green2,
            blue: blue2
        )
        let lighter = max(lum1, lum2)
        let darker = min(lum1, lum2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

public enum SpectrumLinePattern:
    Int,
    CaseIterable,
    Equatable,
    Hashable,
    Sendable
{
    case solid
    case dashed
    case dotted
    case dashDot

    public var dashPattern: [Double] {
        switch self {
        case .solid:
            []
        case .dashed:
            [8, 4]
        case .dotted:
            [1, 3]
        case .dashDot:
            [8, 3, 1, 3]
        }
    }
}

public struct SpectrumVisualStyle:
    Equatable,
    Hashable,
    Sendable
{
    /// High-contrast 7-color Okabe-Ito-derived palette tuned for light plot canvases (`#FFFFFF`).
    public static let lightPalette: [SpectrumRGBColor] = [
        SpectrumRGBColor(red: 0x00, green: 0x72, blue: 0xB2),
        SpectrumRGBColor(red: 0xC2, green: 0x4F, blue: 0x00),
        SpectrumRGBColor(red: 0x00, green: 0x7A, blue: 0x5A),
        SpectrumRGBColor(red: 0xB0, green: 0x4A, blue: 0x8C),
        SpectrumRGBColor(red: 0xA8, green: 0x6E, blue: 0x00),
        SpectrumRGBColor(red: 0x2B, green: 0x8C, blue: 0xC4),
        SpectrumRGBColor(red: 0x1D, green: 0x1F, blue: 0x23),
    ]

    /// High-contrast 7-color Okabe-Ito-derived palette tuned for dark plot canvases (`#161617` / `#18181A`).
    public static let darkPalette: [SpectrumRGBColor] = [
        SpectrumRGBColor(red: 0x56, green: 0xB4, blue: 0xE9),
        SpectrumRGBColor(red: 0xE6, green: 0x9F, blue: 0x00),
        SpectrumRGBColor(red: 0x2B, green: 0xC5, blue: 0x9A),
        SpectrumRGBColor(red: 0xE0, green: 0x8C, blue: 0xC0),
        SpectrumRGBColor(red: 0xF0, green: 0xE4, blue: 0x42),
        SpectrumRGBColor(red: 0x4E, green: 0x9B, blue: 0xDB),
        SpectrumRGBColor(red: 0xE6, green: 0xE9, blue: 0xEE),
    ]

    public static let palette: [SpectrumRGBColor] = lightPalette

    public static let patterns: [SpectrumLinePattern] = [
        .solid,
        .dashed,
        .dotted,
        .dashDot,
    ]

    public static let cycleLength =
        palette.count * patterns.count

    public let cycleIndex: Int
    public let paletteIndex: Int
    public let patternIndex: Int
    public let color: SpectrumRGBColor
    public let pattern: SpectrumLinePattern

    public init(index: Int) {
        let cycleIndex = Self.euclideanModulo(
            index,
            modulus: Self.cycleLength
        )
        let paletteIndex = Self.euclideanModulo(
            index,
            modulus: Self.palette.count
        )
        let patternIndex = Self.euclideanModulo(
            index,
            modulus: Self.patterns.count
        )

        self.cycleIndex = cycleIndex
        self.paletteIndex = paletteIndex
        self.patternIndex = patternIndex
        color = Self.lightPalette[paletteIndex]
        pattern = Self.patterns[patternIndex]
    }

    public func color(forDarkCanvas isDarkCanvas: Bool) -> SpectrumRGBColor {
        isDarkCanvas
            ? Self.darkPalette[paletteIndex]
            : Self.lightPalette[paletteIndex]
    }

    public static func resolve(
        index: Int
    ) -> SpectrumVisualStyle {
        SpectrumVisualStyle(index: index)
    }

    static func euclideanModulo(
        _ value: Int,
        modulus: Int
    ) -> Int {
        precondition(modulus > 0)
        let remainder = value % modulus
        return remainder >= 0
            ? remainder
            : remainder + modulus
    }
}
