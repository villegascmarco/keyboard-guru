# AGENTS.md

This file provides guidance to coding agents (Claude Code, Codex, Cursor and others) when working with code in this repository.

Keyboard Guru is a macOS 14+ menu-bar app (SwiftUI `MenuBarExtra`, `LSUIElement`, no sandbox) with two features: **hint mode** (labels over every clickable element; type a label to click it) and a **scrolling, column-based tiling window manager**.

## Build & test

`xcode-select` may point at CommandLineTools, so set `DEVELOPER_DIR` explicitly. Keep DerivedData out of the repo.

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
# build
xcodebuild build -project KeyboardGuru.xcodeproj -scheme KeyboardGuru -destination 'platform=macOS' -derivedDataPath <scratch>/dd
# all tests
xcodebuild test  -project KeyboardGuru.xcodeproj -scheme KeyboardGuru -destination 'platform=macOS' -derivedDataPath <scratch>/dd
# one class / one test
xcodebuild test ... -only-testing:KeyboardGuruTests/HintLabelerTests
xcodebuild test ... -only-testing:KeyboardGuruTests/StripModelTests/testLocate
```

Tests are hosted inside the app; `AppDelegate.isRunningTests` skips `AppController.launch()` so tests never grab hotkeys or prompt for permissions. Tests cover pure logic only, not AX behaviour, so decisions live in types free of AX and AppKit: `StripLayout`, the `Strip` model, `SnapBack`, `HintLabeler`, `HintPlacement`, `KeyCombo`/settings.

## Live-testing the window manager

- Never run two KeyboardGuru instances at once (the user may have their own build running).
- Quit the app gracefully (`osascript -e 'quit app "KeyboardGuru"'`), never `kill`. SIGTERM skips `WindowManager.stop()`, leaving parked windows off-screen, and the next launch drags them onto the main strip.
- User key bindings live in UserDefaults (`defaults export com.villegas.KeyboardGuru -`, key `bindings`) and may differ from the defaults in `Action.defaultCombo`.
- Debug timing log: `~/Library/Logs/KeyboardGuru.log` (`Log`). At 2 MB it rolls over to `KeyboardGuru.old.log`, so older lines may be there.
- To see a visual behaviour (animations, snapping, overlays), record it: `scripts/record-repro.sh [-d display] [-s seconds] [-f fps] -- <trigger command>` records the screen, runs the trigger (e.g. an `osascript` keystroke), and writes timestamped PNG frames plus the log lines from that window to a temp dir. View the frames in order. Run with `-h` for options. Needs Screen Recording permission for the terminal.

## Architecture

**Wiring.** `AppController` (singleton) owns `AppSettings`, `HintController` and `WindowManager`. It polls until Accessibility is granted, then starts the event tap and (if enabled) the window manager. `registerShortcuts()` re-registers every `Action` whenever bindings change or the WM starts/stops; while Settings records a new shortcut, all of them are released (`suspendShortcuts()`). WM actions (`requiresWindowManager`: groups navigate/size/stacks) are only grabbed while the WM runs. `perform(_:)` routes a few app-level actions and sends everything else to `WindowManager.perform`.

**Adding a command** means touching `Action` (case, `group`, `title`, `defaultCombo`; returning `nil` from `defaultCombo` means unbound) and handling it in `WindowManager.perform` or `AppController.perform`. Settings UI lists actions automatically from `Action.allCases`.

**Hotkeys** (`HotKeyCenter`): a CGEvent tap on its own thread is preferred because it works while menus are open. Carbon `RegisterEventHotKey` is the fallback before Accessibility is granted.

**Coordinates.** AX/CG use a top-left origin on the primary display; Cocoa uses bottom-left. Convert with `Geometry` in `Core/AX.swift`. `ManagedWindow` frames are in AX coordinates. `AX.swift` also uses the private `_AXUIElementGetWindow` to map AX elements to `CGWindowID`.

**Window manager** (`WindowManager/`):
- `StripLayout` is pure geometry (column widths, scroll offset, place vs. park, where a parked window goes). Columns keep their preset widths; no space is reserved to show neighbours, but one that fits partly shows, cut off at the display's edge. Keep it free of AX/AppKit so it stays unit-testable. Behaviour changes to layout belong here and in `WindowManagerLogicTests`.
- `WindowManager.swift` is the orchestrator. It discovers windows (`reconcile`, triggered by workspace notifications plus a 2 s timer), runs AX observers per app, lays out strips, parks off-screen columns at the display edge, snaps back windows the user moved or resized (debounced; the rules, including giving up when the app refuses the frame, are in `SnapBack`), and drives decorations.
- Every AX call waits at most 0.5 s (`AX.limitMessagingTimeout()` at launch). An app that misses that is *busy*: `reconcile` keeps its windows where they are and skips the app for 5 s, so a hung app can't empty its columns or stall each pass.
- While the screen is locked, every app reports no windows and every window element looks destroyed (`UserSession.isAway`), starting some 50 ms before macOS reports the lock. The arrangement is frozen meanwhile (`freezeIfAway`, `isLocking`) and put back by `resume()`. Displays can also drop out for seconds when they wake: their columns shelter on the main strip (`Column.home`) and return with the display. To test this live, someone has to unlock the Mac by hand.
- The user can switch the window manager off per display (`AppSettings.offDisplays`, by UUID). Such a display has no `Strip`, so never assume every screen has one. `LooseWindows` tracks the windows there and decides when one joins a strip. While the focused window is on such a display, window shortcuts except "Send window to next display" are paused (`HotKeyCenter.setPaused`) and go to the app.
- macOS shows a window only on the display holding most of it. `WindowPinner` still shows a partly visible column on its own display when most of it lies over the next display ("pinned"), using **private SkyLight API that a macOS update may break**. Send every move of a managed window through `WindowPinner.move`, never `element.setFrame`, and ask `NSScreen.screen(showing:at:)` which display a window is on. When columns get parked leaving a gap, windows flash on the wrong display, or a macOS update breaks placement, read `docs/pinning.md`.
- Motion has two paths. `SlideTransition` gives the carousel effect: it snapshots windows (`WindowSnapshotter`, ScreenCaptureKit, needs Screen Recording), animates the snapshots in an overlay with Core Animation, then drops the real windows at their final frames. Real AX moves are too slow and can't be clipped to one display. `WindowAnimator` is the fallback that animates real window positions only (size is set once up front). Each window's `beltFrame` (its spot on the strip, on screen or not) is what slides diff against.
- `Overlays.swift` holds the click-through panels: focus border, dimming of inactive windows, tab bars, and the strip indicator map.
- The user runs three displays side by side (left and right of the main one), so a window parked "off the edge" can land on an adjacent display.

**Settings** (`AppSettings`): an `ObservableObject` backed by UserDefaults. Changes apply live, and the WM re-lays out on any settings change (debounced).
