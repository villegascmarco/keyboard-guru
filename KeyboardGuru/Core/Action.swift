import AppKit
import Carbon.HIToolbox

/// Every command that can be bound to a global shortcut.
enum Action: String, CaseIterable, Codable, Identifiable {
    // Hints / displays
    case showHints
    case focusNextDisplay
    case focusPreviousDisplay

    // Window manager – navigation
    case focusLeft, focusRight, focusUp, focusDown
    case focusFirst, focusLast
    case moveLeft, moveRight, moveUp, moveDown
    case sendToNextDisplay
    case cycleFloating

    // Window manager – size
    case cycleWidth, fullWidth, center
    case wider, narrower, taller, shorter, equalizeHeights

    // Window manager – stacks
    case stackIntoLeft, stackIntoRight, popOutLeft, popOutRight
    case toggleTabbed, toggleFloat

    case toggleWindowManager

    var id: String { rawValue }

    enum Group: String, CaseIterable {
        case hints = "Hints & Displays"
        case navigate = "Navigate"
        case size = "Size"
        case stacks = "Stacks"
        case general = "General"
    }

    var group: Group {
        switch self {
        case .showHints, .focusNextDisplay, .focusPreviousDisplay: return .hints
        case .focusLeft, .focusRight, .focusUp, .focusDown, .focusFirst, .focusLast,
             .moveLeft, .moveRight, .moveUp, .moveDown, .sendToNextDisplay, .cycleFloating: return .navigate
        case .cycleWidth, .fullWidth, .center, .wider, .narrower, .taller, .shorter,
             .equalizeHeights: return .size
        case .stackIntoLeft, .stackIntoRight, .popOutLeft, .popOutRight, .toggleTabbed,
             .toggleFloat: return .stacks
        case .toggleWindowManager: return .general
        }
    }

    /// Actions that only make sense while the window manager is running.
    var requiresWindowManager: Bool {
        switch group {
        case .navigate, .size, .stacks: return true
        default: return false
        }
    }

    /// Window shortcuts that work on a display the window manager is off for. The others go to
    /// the app there.
    var worksOnOffDisplays: Bool { !requiresWindowManager || self == .sendToNextDisplay }

    var title: String {
        switch self {
        case .showHints: return "Show hints"
        case .focusNextDisplay: return "Focus next display"
        case .focusPreviousDisplay: return "Focus previous display"
        case .focusLeft: return "Focus left"
        case .focusRight: return "Focus right"
        case .focusUp: return "Focus up (in stack)"
        case .focusDown: return "Focus down (in stack)"
        case .focusFirst: return "Focus first window"
        case .focusLast: return "Focus last window"
        case .moveLeft: return "Move left"
        case .moveRight: return "Move right"
        case .moveUp: return "Move up (in stack)"
        case .moveDown: return "Move down (in stack)"
        case .sendToNextDisplay: return "Send window to next display"
        case .cycleFloating: return "Focus next floating window"
        case .cycleWidth: return "Cycle width"
        case .fullWidth: return "Full width"
        case .center: return "Centre column"
        case .wider: return "Wider"
        case .narrower: return "Narrower"
        case .taller: return "Taller"
        case .shorter: return "Shorter"
        case .equalizeHeights: return "Equalize heights"
        case .stackIntoLeft: return "Stack into left column"
        case .stackIntoRight: return "Stack into right column"
        case .popOutLeft: return "Pop out to left"
        case .popOutRight: return "Pop out to right"
        case .toggleTabbed: return "Tabbed column (toggle)"
        case .toggleFloat: return "Float / unfloat"
        case .toggleWindowManager: return "Start / stop window manager"
        }
    }

    /// Default bindings. ⌃⌥ is the window-manager prefix.
    var defaultCombo: KeyCombo? {
        let co: NSEvent.ModifierFlags = [.control, .option]
        let cos: NSEvent.ModifierFlags = [.control, .option, .shift]
        let coc: NSEvent.ModifierFlags = [.control, .option, .command]
        switch self {
        case .showHints: return KeyCombo(kVK_Space, [.command, .shift])
        case .focusNextDisplay: return KeyCombo(kVK_Tab, co)
        case .focusPreviousDisplay: return KeyCombo(kVK_Tab, cos)
        case .focusLeft: return KeyCombo(kVK_LeftArrow, co)
        case .focusRight: return KeyCombo(kVK_RightArrow, co)
        case .focusUp: return KeyCombo(kVK_UpArrow, co)
        case .focusDown: return KeyCombo(kVK_DownArrow, co)
        case .focusFirst: return KeyCombo(kVK_LeftArrow, coc)
        case .focusLast: return KeyCombo(kVK_RightArrow, coc)
        case .moveLeft: return KeyCombo(kVK_LeftArrow, cos)
        case .moveRight: return KeyCombo(kVK_RightArrow, cos)
        case .moveUp: return KeyCombo(kVK_UpArrow, cos)
        case .moveDown: return KeyCombo(kVK_DownArrow, cos)
        case .sendToNextDisplay: return KeyCombo(kVK_ANSI_N, co)
        case .cycleFloating: return KeyCombo(kVK_ANSI_Grave, co)
        case .cycleWidth: return KeyCombo(kVK_ANSI_R, co)
        case .fullWidth: return KeyCombo(kVK_ANSI_F, co)
        case .center: return KeyCombo(kVK_ANSI_C, co)
        // Free resizing is off for now: only the preset widths (cycleWidth) are allowed.
        case .wider, .narrower: return nil
        case .taller: return KeyCombo(kVK_ANSI_Equal, cos)
        case .shorter: return KeyCombo(kVK_ANSI_Minus, cos)
        case .equalizeHeights: return KeyCombo(kVK_ANSI_0, co)
        case .stackIntoLeft: return KeyCombo(kVK_ANSI_RightBracket, co)
        case .stackIntoRight: return KeyCombo(kVK_ANSI_LeftBracket, co)
        case .popOutRight: return KeyCombo(kVK_ANSI_RightBracket, cos)
        case .popOutLeft: return KeyCombo(kVK_ANSI_LeftBracket, cos)
        case .toggleTabbed: return KeyCombo(kVK_ANSI_T, cos)
        case .toggleFloat: return KeyCombo(kVK_ANSI_T, co)
        case .toggleWindowManager: return KeyCombo(kVK_ANSI_Q, co)
        }
    }
}
