import Testing
@testable import SXMBrowserAppCore

@Test
func spectrumLightAndDarkPalettesUseExactHighContrastValuesAndMeetWCAG() {
    let expectedLight = [
        SpectrumRGBColor(red: 0x00, green: 0x72, blue: 0xB2),
        SpectrumRGBColor(red: 0xC2, green: 0x4F, blue: 0x00),
        SpectrumRGBColor(red: 0x00, green: 0x7A, blue: 0x5A),
        SpectrumRGBColor(red: 0xB0, green: 0x4A, blue: 0x8C),
        SpectrumRGBColor(red: 0xA8, green: 0x6E, blue: 0x00),
        SpectrumRGBColor(red: 0x2B, green: 0x8C, blue: 0xC4),
        SpectrumRGBColor(red: 0x1D, green: 0x1F, blue: 0x23),
    ]
    let expectedDark = [
        SpectrumRGBColor(red: 0x56, green: 0xB4, blue: 0xE9),
        SpectrumRGBColor(red: 0xE6, green: 0x9F, blue: 0x00),
        SpectrumRGBColor(red: 0x2B, green: 0xC5, blue: 0x9A),
        SpectrumRGBColor(red: 0xE0, green: 0x8C, blue: 0xC0),
        SpectrumRGBColor(red: 0xF0, green: 0xE4, blue: 0x42),
        SpectrumRGBColor(red: 0x4E, green: 0x9B, blue: 0xDB),
        SpectrumRGBColor(red: 0xE6, green: 0xE9, blue: 0xEE),
    ]

    #expect(SpectrumVisualStyle.lightPalette == expectedLight)
    #expect(SpectrumVisualStyle.darkPalette == expectedDark)
    #expect(SpectrumVisualStyle.palette == expectedLight)
    #expect(
        !SpectrumVisualStyle.lightPalette.contains(
            SpectrumRGBColor(red: 0xF0, green: 0xE4, blue: 0x42)
        )
    )

    let whiteCanvas = SpectrumRGBColor(red: 0xFF, green: 0xFF, blue: 0xFF)
    for color in SpectrumVisualStyle.lightPalette {
        #expect(color.contrastRatio(against: whiteCanvas) >= 3.0)
    }

    let darkStage = SpectrumRGBColor(red: 0x16, green: 0x16, blue: 0x17)
    let darkPlotCanvas = SpectrumRGBColor(red: 0x18, green: 0x18, blue: 0x1A)
    for color in SpectrumVisualStyle.darkPalette {
        #expect(color.contrastRatio(against: darkStage) >= 3.0)
        #expect(color.contrastRatio(against: darkPlotCanvas) >= 3.0)
    }
}

@Test
func spectrumRGBColorPublishesExactNormalizedComponents() {
    let color = SpectrumVisualStyle.palette[0]

    #expect(color.normalizedRed == 0.0 / 255.0)
    #expect(color.normalizedGreen == 114.0 / 255.0)
    #expect(color.normalizedBlue == 178.0 / 255.0)
}

@Test
func spectrumLinePatternsUseFourStableDistinctDashDefinitions() {
    #expect(
        SpectrumVisualStyle.patterns
            == [.solid, .dashed, .dotted, .dashDot]
    )
    #expect(SpectrumLinePattern.solid.dashPattern == [])
    #expect(
        SpectrumLinePattern.dashed.dashPattern == [8, 4]
    )
    #expect(
        SpectrumLinePattern.dotted.dashPattern == [1, 3]
    )
    #expect(
        SpectrumLinePattern.dashDot.dashPattern
            == [8, 3, 1, 3]
    )
    #expect(
        Set(
            SpectrumLinePattern.allCases.map(\.dashPattern)
        ).count == 4
    )
    #expect(
        (0..<4).map {
            SpectrumVisualStyle(index: $0).pattern
        } == [.solid, .dashed, .dotted, .dashDot]
    )
}

@Test
func firstTwentyEightSpectrumStylesAreUniqueAndExposeSlots() {
    let styles = (0..<28).map(
        SpectrumVisualStyle.resolve(index:)
    )

    #expect(SpectrumVisualStyle.cycleLength == 28)
    #expect(Set(styles).count == 28)
    for (index, style) in styles.enumerated() {
        #expect(style.cycleIndex == index)
        #expect(style.paletteIndex == index % 7)
        #expect(style.patternIndex == index % 4)
        #expect(
            style.color
                == SpectrumVisualStyle.lightPalette[index % 7]
        )
        #expect(
            style.color(forDarkCanvas: false)
                == SpectrumVisualStyle.lightPalette[index % 7]
        )
        #expect(
            style.color(forDarkCanvas: true)
                == SpectrumVisualStyle.darkPalette[index % 7]
        )
        #expect(
            style.pattern
                == SpectrumVisualStyle.patterns[index % 4]
        )
    }
}

@Test
func spectrumStyleResolutionIsStableAndPeriodicForSignedIndices() {
    for index in -112...112 {
        let style = SpectrumVisualStyle.resolve(index: index)

        #expect(
            style
                == SpectrumVisualStyle.resolve(index: index)
        )
        #expect(
            style
                == SpectrumVisualStyle.resolve(
                    index: index + 28
                )
        )
        #expect(
            style
                == SpectrumVisualStyle.resolve(
                    index: index - 28
                )
        )
    }
}

@Test
func euclideanModuloMapsNegativeAndIntegerBoundaryIndicesSafely() {
    #expect(
        SpectrumVisualStyle.euclideanModulo(
            -1,
            modulus: 28
        ) == 27
    )
    #expect(
        SpectrumVisualStyle.euclideanModulo(
            -28,
            modulus: 28
        ) == 0
    )
    #expect(
        SpectrumVisualStyle.euclideanModulo(
            -29,
            modulus: 28
        ) == 27
    )
    #expect(
        SpectrumVisualStyle(index: -1).paletteIndex == 6
    )
    #expect(
        SpectrumVisualStyle(index: -1).patternIndex == 3
    )

    let expectedMinimumIndex =
        Int.bitWidth == 64 ? 20 : 12
    let expectedMaximumIndex =
        Int.bitWidth == 64 ? 7 : 15
    let expectedMinimumPaletteIndex =
        Int.bitWidth == 64 ? 6 : 5
    let expectedMaximumPaletteIndex =
        Int.bitWidth == 64 ? 0 : 1
    let minimumStyle = SpectrumVisualStyle.resolve(
        index: .min
    )
    let maximumStyle = SpectrumVisualStyle.resolve(
        index: .max
    )

    #expect(minimumStyle.cycleIndex == expectedMinimumIndex)
    #expect(maximumStyle.cycleIndex == expectedMaximumIndex)
    #expect(
        minimumStyle.paletteIndex
            == expectedMinimumPaletteIndex
    )
    #expect(minimumStyle.patternIndex == 0)
    #expect(
        maximumStyle.paletteIndex
            == expectedMaximumPaletteIndex
    )
    #expect(maximumStyle.patternIndex == 3)
    #expect(
        minimumStyle
            == SpectrumVisualStyle(
                index: expectedMinimumIndex
            )
    )
    #expect(
        maximumStyle
            == SpectrumVisualStyle(
                index: expectedMaximumIndex
            )
    )
}
