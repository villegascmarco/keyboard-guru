import AppKit

/// Which display shows a window, and putting windows on another Space.
///
/// With "Displays have separate Spaces" on, a window is on a Space of one display, and macOS
/// draws it only there, cut off at that display's edge. Whenever the window moves or resizes,
/// macOS chooses again: the display holding most of it. Putting the window on a Space
/// afterwards overrides that until its next move.
///
/// Private window server API, looked up at run time: `isAvailable` is false where it is missing.
/// Undocumented and found by experiment, so a macOS update may break it: see docs/pinning.md.
enum WindowSpaces {
    typealias Space = UInt64

    /// Whether windows can be put on a Space of our choice.
    static var isAvailable: Bool { NSScreen.screensHaveSeparateSpaces && api != nil }

    /// The display showing a window. Nil if that is unknown. Safe to call from any thread.
    static func display(showing id: CGWindowID) -> CGDirectDisplayID? {
        guard let api, let uuid = api.displayOfWindow(api.connection, id)?.takeRetainedValue() as String? else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &displays, &count)
        return displays.prefix(Int(count)).first { self.uuid(of: $0) == uuid }
    }

    /// The Spaces a window is on: none while it is on a private one.
    static func spaces(of id: CGWindowID) -> [Space] {
        guard let api else { return [] }
        let spaces = api.spacesOfWindows(api.connection, 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue()
        return (spaces as? [NSNumber])?.map(\.uint64Value) ?? []
    }

    /// The Space a display is showing.
    static func currentSpace(of display: CGDirectDisplayID) -> Space? {
        guard let api, let uuid = uuid(of: display) else { return nil }
        let space = api.currentSpace(api.connection, uuid as CFString)
        return space == 0 ? nil : space
    }

    /// Takes windows off the Spaces they are on and puts them on `space`. Takes a few ms to show.
    static func put(_ ids: [CGWindowID], on space: Space) {
        api?.putWindows.init(spaceID: space, windows: ids.map { NSNumber(value: $0) }, options: 7)
            .performWithWMBridgeDelegate()
    }

    /// A Space of our own that no display ever shows. macOS removes it when the app ends, and
    /// windows still on it go back to a display.
    static func makePrivateSpace() -> Space? {
        guard let api else { return nil }
        let space = api.createSpace(api.connection, 1, nil)
        return space == 0 ? nil : space
    }

    static func remove(_ space: Space) {
        guard let api else { return }
        api.destroySpace(api.connection, space)
    }

    // MARK: - SkyLight

    private struct API {
        let connection: Int32
        let displayOfWindow: @convention(c) (Int32, CGWindowID) -> Unmanaged<CFString>?
        let spacesOfWindows: @convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?
        let currentSpace: @convention(c) (Int32, CFString) -> Space
        let createSpace: @convention(c) (Int32, Int32, CFDictionary?) -> Space
        let destroySpace: @convention(c) (Int32, Space) -> Void
        let putWindows: PutWindowsOperation.Type
    }

    /// `SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation`, which asks the system's
    /// WindowManager process to do it: the window server ignores the plain calls for
    /// windows of other apps.
    @objc private protocol PutWindowsOperation {
        init(spaceID: UInt64, windows: [NSNumber], options: UInt32)
        func performWithWMBridgeDelegate()
    }

    private static let api: API? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return nil }
        func function<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(library, name).map { unsafeBitCast($0, to: type) }
        }
        guard let connection = function("SLSMainConnectionID", as: (@convention(c) () -> Int32).self),
              let displayOfWindow = function("SLSCopyManagedDisplayForWindow",
                                             as: (@convention(c) (Int32, CGWindowID) -> Unmanaged<CFString>?).self),
              let spacesOfWindows = function("SLSCopySpacesForWindows",
                                             as: (@convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?).self),
              let currentSpace = function("SLSManagedDisplayGetCurrentSpace", as: (@convention(c) (Int32, CFString) -> Space).self),
              let createSpace = function("SLSSpaceCreate", as: (@convention(c) (Int32, Int32, CFDictionary?) -> Space).self),
              let destroySpace = function("SLSSpaceDestroy", as: (@convention(c) (Int32, Space) -> Void).self),
              let operation = NSClassFromString("SLSBridgedSpaceAddWindowsAndRemoveFromSpacesOperation"),
              operation.instancesRespond(to: NSSelectorFromString("initWithSpaceID:windows:options:")),
              operation.instancesRespond(to: NSSelectorFromString("performWithWMBridgeDelegate"))
        else { return nil }
        return API(connection: connection(), displayOfWindow: displayOfWindow, spacesOfWindows: spacesOfWindows,
                   currentSpace: currentSpace, createSpace: createSpace, destroySpace: destroySpace,
                   putWindows: unsafeBitCast(operation, to: PutWindowsOperation.Type.self))
    }()

    /// Names the physical display, unlike its ID across restarts and reconnects.
    static func uuid(of display: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(display)?.takeRetainedValue() else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }
}
