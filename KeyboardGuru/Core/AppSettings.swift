import AppKit
import Combine

/// User preferences, persisted in UserDefaults. Changes apply instantly.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults: UserDefaults

    // MARK: Shortcuts

    /// Explicit bindings. A missing entry means "use the default"; `nil` stored
    /// means the user cleared the shortcut.
    @Published private(set) var bindings: [Action: KeyCombo?] = [:]

    func combo(for action: Action) -> KeyCombo? {
        if let entry = bindings[action] { return entry }
        return action.defaultCombo
    }

    func setCombo(_ combo: KeyCombo?, for action: Action) {
        bindings[action] = .some(combo)
        saveBindings()
    }

    func resetBindings() {
        bindings = [:]
        saveBindings()
    }

    /// Other actions that already use `combo`.
    func conflicts(for combo: KeyCombo, excluding action: Action) -> [Action] {
        Action.allCases.filter { $0 != action && self.combo(for: $0) == combo }
    }

    // MARK: Hints

    @Published var hintAlphabet: String { didSet { defaults.set(hintAlphabet, forKey: Keys.hintAlphabet) } }
    @Published var hintMinLength: Int { didSet { defaults.set(hintMinLength, forKey: Keys.hintMinLength) } }
    @Published var hintFontSize: Double { didSet { defaults.set(hintFontSize, forKey: Keys.hintFontSize) } }
    @Published var hintIncludeMenuBar: Bool { didSet { defaults.set(hintIncludeMenuBar, forKey: Keys.hintIncludeMenuBar) } }
    @Published var hintIncludeDock: Bool { didSet { defaults.set(hintIncludeDock, forKey: Keys.hintIncludeDock) } }
    @Published var hintAllWindows: Bool { didSet { defaults.set(hintAllWindows, forKey: Keys.hintAllWindows) } }
    @Published var moveMouseWithDisplayFocus: Bool { didSet { defaults.set(moveMouseWithDisplayFocus, forKey: Keys.moveMouse) } }

    /// Sanitised alphabet: unique, lowercase, printable characters.
    var effectiveAlphabet: [Character] {
        var seen = Set<Character>()
        let chars = hintAlphabet.lowercased().filter { !$0.isWhitespace && seen.insert($0).inserted }
        return chars.count >= 2 ? Array(chars) : Array("asdfghjkl")
    }

    // MARK: Window manager

    @Published var windowManagerEnabled: Bool { didSet { defaults.set(windowManagerEnabled, forKey: Keys.wmEnabled) } }
    @Published var widthPresets: [Double] { didSet { defaults.set(widthPresets, forKey: Keys.widthPresets) } }
    @Published var defaultWidth: Double { didSet { defaults.set(defaultWidth, forKey: Keys.defaultWidth) } }
    @Published var gap: Double { didSet { defaults.set(gap, forKey: Keys.gap) } }
    @Published var outerGap: Double { didSet { defaults.set(outerGap, forKey: Keys.outerGap) } }
    /// Fraction of the screen width per side that neighbouring windows keep visible
    /// when the strip overflows. 0 disables peeking.
    @Published var peekFraction: Double { didSet { defaults.set(peekFraction, forKey: Keys.peekFraction) } }
    @Published var centerMode: CenterMode { didSet { defaults.set(centerMode.rawValue, forKey: Keys.centerMode) } }
    @Published var focusBorder: Bool { didSet { defaults.set(focusBorder, forKey: Keys.focusBorder) } }
    @Published var focusBorderWidth: Double { didSet { defaults.set(focusBorderWidth, forKey: Keys.focusBorderWidth) } }
    @Published var dimInactive: Bool { didSet { defaults.set(dimInactive, forKey: Keys.dimInactive) } }
    @Published var animateWindows: Bool { didSet { defaults.set(animateWindows, forKey: Keys.animateWindows) } }
    @Published var mouseFollowsFocus: Bool { didSet { defaults.set(mouseFollowsFocus, forKey: Keys.mouseFollowsFocus) } }
    @Published var floatingBundleIDs: [String] { didSet { defaults.set(floatingBundleIDs, forKey: Keys.floatingApps) } }

    enum CenterMode: String, CaseIterable, Identifiable {
        case never, onOverflow, always
        var id: String { rawValue }
        var title: String {
            switch self {
            case .never: return "Never"
            case .onOverflow: return "When the strip overflows"
            case .always: return "Always"
            }
        }
    }

    private enum Keys {
        static let bindings = "bindings"
        static let hintAlphabet = "hintAlphabet"
        static let hintMinLength = "hintMinLength"
        static let hintFontSize = "hintFontSize"
        static let hintIncludeMenuBar = "hintIncludeMenuBar"
        static let hintIncludeDock = "hintIncludeDock"
        static let hintAllWindows = "hintAllWindows"
        static let moveMouse = "moveMouseWithDisplayFocus"
        static let wmEnabled = "windowManagerEnabled"
        static let widthPresets = "widthPresets"
        static let defaultWidth = "defaultWidth"
        static let gap = "gap"
        static let outerGap = "outerGap"
        static let centerMode = "centerMode"
        static let peekFraction = "peekFraction"
        static let focusBorder = "focusBorder"
        static let focusBorderWidth = "focusBorderWidth"
        static let dimInactive = "dimInactive"
        static let mouseFollowsFocus = "mouseFollowsFocus"
        static let animateWindows = "animateWindows"
        static let floatingApps = "floatingBundleIDs"
    }

    /// `defaults` is injectable so tests can use a throwaway suite.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let d = defaults
        d.register(defaults: [
            Keys.hintAlphabet: "asdfghjklqwertyuiopzxcvbnm",
            Keys.hintMinLength: 1,
            Keys.hintFontSize: 12.0,
            Keys.hintIncludeMenuBar: true,
            Keys.hintIncludeDock: true,
            Keys.hintAllWindows: true,
            Keys.moveMouse: true,
            Keys.wmEnabled: false,
            Keys.widthPresets: [1.0 / 3.0, 0.5, 2.0 / 3.0, 1.0],
            Keys.defaultWidth: 0.5,
            Keys.gap: 10.0,
            Keys.outerGap: 10.0,
            Keys.centerMode: CenterMode.never.rawValue,
            Keys.peekFraction: 0.05,
            Keys.focusBorder: false,
            Keys.focusBorderWidth: 4.0,
            Keys.dimInactive: false,
            Keys.mouseFollowsFocus: false,
            Keys.animateWindows: true,
            Keys.floatingApps: ["com.apple.calculator", "com.apple.systempreferences"],
        ])
        hintAlphabet = d.string(forKey: Keys.hintAlphabet) ?? "asdfghjkl"
        hintMinLength = d.integer(forKey: Keys.hintMinLength)
        hintFontSize = d.double(forKey: Keys.hintFontSize)
        hintIncludeMenuBar = d.bool(forKey: Keys.hintIncludeMenuBar)
        hintIncludeDock = d.bool(forKey: Keys.hintIncludeDock)
        hintAllWindows = d.bool(forKey: Keys.hintAllWindows)
        moveMouseWithDisplayFocus = d.bool(forKey: Keys.moveMouse)
        windowManagerEnabled = d.bool(forKey: Keys.wmEnabled)
        widthPresets = (d.array(forKey: Keys.widthPresets) as? [Double]) ?? [1.0 / 3.0, 0.5, 2.0 / 3.0, 1.0]
        defaultWidth = d.double(forKey: Keys.defaultWidth)
        gap = d.double(forKey: Keys.gap)
        outerGap = d.double(forKey: Keys.outerGap)
        peekFraction = d.double(forKey: Keys.peekFraction)
        centerMode = CenterMode(rawValue: d.string(forKey: Keys.centerMode) ?? "") ?? .never
        focusBorder = d.bool(forKey: Keys.focusBorder)
        focusBorderWidth = d.double(forKey: Keys.focusBorderWidth)
        dimInactive = d.bool(forKey: Keys.dimInactive)
        mouseFollowsFocus = d.bool(forKey: Keys.mouseFollowsFocus)
        animateWindows = d.bool(forKey: Keys.animateWindows)
        floatingBundleIDs = d.stringArray(forKey: Keys.floatingApps) ?? []
        loadBindings()
    }

    private struct StoredBinding: Codable {
        var action: String
        var combo: KeyCombo?
    }

    private func loadBindings() {
        guard let data = defaults.data(forKey: Keys.bindings),
              let stored = try? JSONDecoder().decode([StoredBinding].self, from: data) else { return }
        var result: [Action: KeyCombo?] = [:]
        for entry in stored {
            if let action = Action(rawValue: entry.action) { result[action] = .some(entry.combo) }
        }
        bindings = result
    }

    private func saveBindings() {
        let stored = bindings.map { StoredBinding(action: $0.key.rawValue, combo: $0.value) }
        if let data = try? JSONEncoder().encode(stored) {
            defaults.set(data, forKey: Keys.bindings)
        }
    }
}
