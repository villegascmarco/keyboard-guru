# Pinning: showing a column that hangs over another display

Read this when partly visible columns stop showing beside the focused one (they get parked and leave a gap), when windows flash on or jump to the wrong display, or after a macOS update breaks window placement.

## The problem

With "Displays have separate Spaces" on (the default), macOS draws a window on **one** display only and cuts it off at that display's edge. On every move or resize it gives the window to the display holding the largest part of it. A column that fits only partly on its own display, with another display on that side, mostly lies over the neighbour, so macOS shows it there (or, if it doesn't fit there either, nowhere useful). Without help the only safe choice is to park it, which leaves a gap beside the focused column.

## The workaround

`WindowPinner` (`WindowManager/WindowPinner.swift`) moves such a window **out of sight** and then pins it to its own display:

1. Put it on a private Space that no display shows (`SLSSpaceCreate`). It disappears within a few ms.
2. Move it to its frame with AX.
3. Wait `settleTime` (0.2 s). About 0.1 s after a move, AppKit (`NSWindow(NSScreenLayout)`: `_saveWindowLayoutFrame:forScreen:`, `_applyWindowLayoutForScreen:`) compares the window's display with where it lies, and moves a window it finds on the "wrong" display back to a frame it remembered. That has to happen while the window is still hidden. 130 ms was the shortest wait that never failed on the Mini.
4. Check that it is really at its frame (AppKit may still have moved it), then put it on its own display's current Space. From then on macOS shows only the part on that display, until the window moves or resizes again.

In slides, steps 1–3 run under the snapshot animation, so nobody sees the hidden time.

**Rules for code that moves windows:**
- Send every move of a managed window through `WindowPinner.move`, never `element.setFrame`: a pinned window that moves or resizes in place is handed to the other display (a visible flash).
- Ask `NSScreen.screen(showing:at:)` which display a window is on, not its frame.
- A window hidden by the pinner still exists (AX lists it, snapshots work). `reconcile` counts `pinner.hiddenIDs` as alive.

## Private API: this can break

None of this is public. It was found by experiment on macOS 27.2 (26B131) and works without SIP changes or entitlements, but Apple may change or close it in any update. All lookups are in `Core/WindowSpaces.swift`, done at run time with `dlopen`/`dlsym` from `/System/Library/PrivateFrameworks/SkyLight.framework`:

| Call | Used for |
|---|---|
| `SLSMainConnectionID` | connection to the window server |
| `SLSCopyManagedDisplayForWindow` | which display shows a window |
| `SLSCopySpacesForWindows` | which Spaces a window is on (empty while hidden) |
| `SLSManagedDisplayGetCurrentSpace` | a display's current Space |
| `SLSSpaceCreate` / `SLSSpaceDestroy` | the private Space used for hiding |
| class `SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation`, `initWithSpaceID:windows:options:` (options 7) then `performWithWMBridgeDelegate` | moving windows between Spaces; macOS's WindowManager process carries it out |

**How it degrades:**
- A symbol or the class is missing → `WindowSpaces.isAvailable` is false, and such columns are parked as before pinning existed.
- macOS ignores a request (a window doesn't leave its Space within 0.25 s) → log line `pin: macOS didn't hide windows …`, everything hidden is shown again, and pinning pauses for 30 s. After the third failure in a row, pinning is off until the next launch.
- A window that doesn't stay on its display, or sits on several Spaces → log line `pin: window … didn't stay on display …`; that window is parked for 30 s.
- `checkPins()` (end of every `reconcile`, about every 2 s) shows any window hidden for over 1 s, so nothing stays hidden for long, whatever goes wrong.

**Checking after a macOS update:** on a machine with two displays side by side, make the focused column wide enough that its neighbour only partly fits, with the neighbour's side facing the other display. The neighbour should show right beside the focused column, cut at the display edge, and nowhere on the other display. Then look in `~/Library/Logs/KeyboardGuru.log` for `pin:` lines. If it is broken, the app still works: those columns are parked, as before.

## Known limits

- **Height:** AppKit's `constrainFrameRect:toScreen:` limits a window to the height of the display holding most of it. A column hanging over a shorter display gets that display's height. `snapCheck` accepts AppKit's height for pinned windows, so it doesn't keep correcting it (each correction would blink).
- **Focus by click:** the neighbour disappears for about 0.25 s while it moves to its new place.
- **Space switch** on the window's display, app hide/unhide, or the app moving or resizing its own window: the pin is lost, the window shows on the other display briefly, and snap-back pins it again (or the app was hidden and the column is unpinned until it returns).
- **Reappearing:** about 1 in 8 fast key sequences shows the window on the other display for about 2 ms while macOS puts it back on its Space. That's shorter than one screen refresh.
- Windows assigned to all desktops can't be pinned (they would end up on one Space): they are parked.
