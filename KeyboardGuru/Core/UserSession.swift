import CoreGraphics

/// The login session this app runs in.
enum UserSession {
    /// True while the screen is locked or another user's session is showing. Every app then
    /// tells Accessibility it has no windows, and every window element looks destroyed,
    /// although the windows are all still there.
    static var isAway: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return isAway(session)
    }

    static func isAway(_ session: [String: Any]) -> Bool {
        session["CGSSessionScreenIsLocked"] as? Bool == true || session[kCGSessionOnConsoleKey] as? Bool == false
    }
}
