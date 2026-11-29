import Testing
@testable import SXMBrowserAppCore

@Test
func keyboardRoutingMapsArrowKeysAndShiftRangeSelection() {
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 123,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .move(.left, extendingSelection: false, isRepeat: false)
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 125,
            hasCommandModifiers: false,
            isShiftPressed: true,
            interactiveControlHasFocus: false
        ) == .move(.down, extendingSelection: true, isRepeat: false)
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 124,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false,
            isRepeat: true
        ) == .move(.right, extendingSelection: false, isRepeat: true)
    )
}

@Test
func keyboardRoutingMapsOpenGridQuickLookAndJumpPageCommands() {
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 36,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .openSelection
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 76,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .openSelection
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 53,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .showGrid
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 49,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .quickLook
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 115,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .jumpToStart
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 119,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .jumpToEnd
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 116,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .pageUp
    )
    #expect(
        BrowserKeyboardRouting.command(
            forMacVirtualKeyCode: 121,
            hasCommandModifiers: false,
            isShiftPressed: false,
            interactiveControlHasFocus: false
        ) == .pageDown
    )
}

@Test
func keyboardRoutingLeavesInteractiveAndModifiedKeysAlone() {
    let handledKeyCodes: [UInt16] = [
        36, 49, 53, 76, 115, 116, 119, 121, 123, 124, 125, 126,
    ]
    for keyCode in handledKeyCodes {
        #expect(
            BrowserKeyboardRouting.command(
                forMacVirtualKeyCode: keyCode,
                hasCommandModifiers: true,
                isShiftPressed: false,
                interactiveControlHasFocus: false
            ) == nil
        )
        #expect(
            BrowserKeyboardRouting.command(
                forMacVirtualKeyCode: keyCode,
                hasCommandModifiers: false,
                isShiftPressed: false,
                interactiveControlHasFocus: true
            ) == nil
        )
    }

    for nonExtendingKeyCode: UInt16 in [36, 49, 53, 76, 115, 116, 119, 121] {
        #expect(
            BrowserKeyboardRouting.command(
                forMacVirtualKeyCode: nonExtendingKeyCode,
                hasCommandModifiers: false,
                isShiftPressed: true,
                interactiveControlHasFocus: false
            ) == nil
        )
    }
}
