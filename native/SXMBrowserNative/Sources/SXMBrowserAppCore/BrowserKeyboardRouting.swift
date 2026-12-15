public enum BrowserKeyboardCommand: Equatable, Sendable {
    case move(
        GridNavigationDirection,
        extendingSelection: Bool,
        isRepeat: Bool
    )
    case openSelection
    case showGrid
    case jumpToStart
    case jumpToEnd
    case pageUp
    case pageDown
    case quickLook
}

public enum BrowserKeyboardRouting {
    public static func command(
        forMacVirtualKeyCode keyCode: UInt16,
        hasCommandModifiers: Bool,
        isShiftPressed: Bool,
        interactiveControlHasFocus: Bool,
        isRepeat: Bool = false
    ) -> BrowserKeyboardCommand? {
        guard !hasCommandModifiers,
              !interactiveControlHasFocus else {
            return nil
        }

        switch keyCode {
        case 123:
            return .move(
                .left,
                extendingSelection: isShiftPressed,
                isRepeat: isRepeat
            )
        case 124:
            return .move(
                .right,
                extendingSelection: isShiftPressed,
                isRepeat: isRepeat
            )
        case 125:
            return .move(
                .down,
                extendingSelection: isShiftPressed,
                isRepeat: isRepeat
            )
        case 126:
            return .move(
                .up,
                extendingSelection: isShiftPressed,
                isRepeat: isRepeat
            )
        case 36 where !isShiftPressed,
             76 where !isShiftPressed:
            return .openSelection
        case 53 where !isShiftPressed:
            return .showGrid
        case 49 where !isShiftPressed:
            return .quickLook
        case 115 where !isShiftPressed:
            return .jumpToStart
        case 119 where !isShiftPressed:
            return .jumpToEnd
        case 116 where !isShiftPressed:
            return .pageUp
        case 121 where !isShiftPressed:
            return .pageDown
        default:
            return nil
        }
    }
}
