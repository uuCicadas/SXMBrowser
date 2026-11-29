import SXMBrowserCore
import SwiftUI

struct PaletteStrip: View {
    let palette: PaletteName
    let invert: Bool

    var body: some View {
        LinearGradient(
            gradient: Gradient(stops: Self.gradientStops(for: palette, invert: invert)),
            startPoint: .leading,
            endPoint: .trailing
        )
        .clipShape(AppTheme.Radius.shape(AppTheme.Radius.badge))
        .overlay(
            AppTheme.Radius.shape(AppTheme.Radius.badge)
                .stroke(AppTheme.borderSubtle, lineWidth: 1)
        )
        .accessibilityHidden(true)
    }

    nonisolated static func gradientStops(for palette: PaletteName, invert: Bool) -> [Gradient.Stop] {
        let stops = PaletteStore.shared.stops(for: palette)
        guard !stops.isEmpty else {
            return [Gradient.Stop(color: Color.gray, location: 0)]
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

    nonisolated static func lutColor(
        at normalizedValue: Double,
        palette: PaletteName,
        invert: Bool
    ) -> Color {
        let clamped = min(1.0, max(0.0, normalizedValue.isFinite ? normalizedValue : 0.0))
        let position = invert ? (1.0 - clamped) : clamped
        let rgb = PaletteStore.shared.lookup(for: palette).color(at: position)
        return Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0)
    }

    nonisolated static func lutColor(
        forValue value: Double,
        scaleLower: Double,
        scaleUpper: Double,
        palette: PaletteName,
        invert: Bool
    ) -> Color {
        let span = scaleUpper - scaleLower
        let normalized: Double
        if span > 0 && span.isFinite && value.isFinite {
            normalized = min(1.0, max(0.0, (value - scaleLower) / span))
        } else {
            normalized = 0.5
        }
        return lutColor(at: normalized, palette: palette, invert: invert)
    }

    nonisolated static func railGradientStops(
        palette: PaletteName,
        invert: Bool,
        dataMin: Double,
        dataMax: Double,
        scaleMin: Double,
        scaleMax: Double
    ) -> [Gradient.Stop] {
        let dataSpan = dataMax - dataMin
        let lower = min(scaleMin, scaleMax)
        let upper = max(scaleMin, scaleMax)
        guard dataSpan > 0, dataSpan.isFinite else {
            return gradientStops(for: palette, invert: invert)
        }

        let baseStops = gradientStops(for: palette, invert: invert)
        let scaleSpan = max(1e-30, upper - lower)
        var locations: [Double] = [0.0, 1.0]

        let loLocation = (lower - dataMin) / dataSpan
        let hiLocation = (upper - dataMin) / dataSpan
        if loLocation > 0 && loLocation < 1 {
            locations.append(loLocation)
        }
        if hiLocation > 0 && hiLocation < 1 {
            locations.append(hiLocation)
        }

        for stop in baseStops {
            let value = lower + stop.location * scaleSpan
            let loc = (value - dataMin) / dataSpan
            if loc > 0 && loc < 1 {
                locations.append(loc)
            }
        }

        locations.sort()
        var deduplicated: [Double] = []
        deduplicated.reserveCapacity(locations.count)
        for loc in locations {
            if let last = deduplicated.last, abs(loc - last) < 1e-6 {
                continue
            }
            deduplicated.append(loc)
        }

        return deduplicated.map { loc in
            let dataValue = dataMin + loc * dataSpan
            let color = lutColor(
                forValue: dataValue,
                scaleLower: lower,
                scaleUpper: upper,
                palette: palette,
                invert: invert
            )
            return Gradient.Stop(color: color, location: loc)
        }
    }
}
