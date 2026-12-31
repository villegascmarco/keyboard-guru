import Carbon.HIToolbox
import XCTest
@testable import KeyboardGuru

final class KeyComboTests: XCTestCase {
    func testCarbonModifiers() {
        XCTAssertEqual(KeyCombo(kVK_Space, [.command]).carbonModifiers, UInt32(cmdKey))
        XCTAssertEqual(KeyCombo(kVK_Space, [.option]).carbonModifiers, UInt32(optionKey))
        XCTAssertEqual(KeyCombo(kVK_Space, [.control]).carbonModifiers, UInt32(controlKey))
        XCTAssertEqual(KeyCombo(kVK_Space, [.shift]).carbonModifiers, UInt32(shiftKey))
        XCTAssertEqual(KeyCombo(kVK_Space, [.control, .option, .shift, .command]).carbonModifiers,
                       UInt32(cmdKey | optionKey | controlKey | shiftKey))
    }

    func testIrrelevantModifiersDropped() {
        let combo = KeyCombo(keyCode: UInt32(kVK_ANSI_A), modifiers: [.command, .capsLock, .function])
        XCTAssertEqual(combo.modifierFlags, [.command])
    }

    func testCodableRoundTrip() throws {
        let combo = KeyCombo(kVK_ANSI_R, [.control, .option])
        let data = try JSONEncoder().encode(combo)
        XCTAssertEqual(try JSONDecoder().decode(KeyCombo.self, from: data), combo)
    }

    func testDisplayStringModifierOrder() {
        let s = KeyCombo(kVK_LeftArrow, [.command, .shift, .option, .control]).displayString
        XCTAssertEqual(s, "⌃⌥⇧⌘←")
        XCTAssertEqual(KeyCombo(kVK_Space, [.command, .shift]).displayString, "⇧⌘Space")
    }

    func testDefaultBindingsHaveNoDuplicates() {
        let combos = Action.allCases.compactMap(\.defaultCombo)
        XCTAssertEqual(combos.count, Set(combos).count, "two actions share a default shortcut")
    }
}

final class AppSettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        suiteName = "KeyboardGuruTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testEffectiveAlphabetDedupesAndLowercases() {
        let settings = AppSettings(defaults: defaults)
        settings.hintAlphabet = "AaSsD d"
        XCTAssertEqual(settings.effectiveAlphabet, Array("asd"))
    }

    func testEffectiveAlphabetFallsBackWhenTooShort() {
        let settings = AppSettings(defaults: defaults)
        settings.hintAlphabet = "x"
        XCTAssertEqual(settings.effectiveAlphabet, Array("asdfghjkl"))
        settings.hintAlphabet = ""
        XCTAssertEqual(settings.effectiveAlphabet, Array("asdfghjkl"))
    }

    func testDefaultAlphabetIs26Letters() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertEqual(settings.effectiveAlphabet.count, 26)
    }

    func testBindingsPersistAndClear() {
        let settings = AppSettings(defaults: defaults)
        let combo = KeyCombo(kVK_ANSI_J, [.command, .option])
        settings.setCombo(combo, for: .showHints)
        XCTAssertEqual(AppSettings(defaults: defaults).combo(for: .showHints), combo)

        settings.setCombo(nil, for: .showHints)
        XCTAssertNil(AppSettings(defaults: defaults).combo(for: .showHints), "cleared shortcut stays cleared")

        settings.resetBindings()
        XCTAssertEqual(AppSettings(defaults: defaults).combo(for: .showHints), Action.showHints.defaultCombo)
    }

    func testDisplaysAreOnUntilSwitchedOff() {
        let settings = AppSettings(defaults: defaults)
        XCTAssertTrue(settings.usesWindowManager(on: "A"))
        XCTAssertTrue(settings.usesWindowManager(on: nil))

        settings.setUsesWindowManager(false, on: "A")
        XCTAssertFalse(AppSettings(defaults: defaults).usesWindowManager(on: "A"), "remembered")
        XCTAssertTrue(AppSettings(defaults: defaults).usesWindowManager(on: "B"))

        settings.setUsesWindowManager(true, on: "A")
        XCTAssertTrue(AppSettings(defaults: defaults).usesWindowManager(on: "A"))
    }

    func testPausedShortcutsAreNotOurs() {
        let center = HotKeyCenter.shared
        let pausable = KeyCombo(kVK_F18, [.control]), always = KeyCombo(kVK_F19, [.control])
        center.register(pausable, pausable: true) {}
        center.register(always) {}
        defer { center.setPaused(false); center.unregisterAll() }
        XCTAssertNotNil(center.handler(for: pausable))
        center.setPaused(true)
        XCTAssertNil(center.handler(for: pausable))
        XCTAssertNotNil(center.handler(for: always))
    }

    func testConflicts() {
        let settings = AppSettings(defaults: defaults)
        let combo = Action.focusLeft.defaultCombo!
        settings.setCombo(combo, for: .showHints)
        XCTAssertEqual(settings.conflicts(for: combo, excluding: .showHints), [.focusLeft])
    }
}
