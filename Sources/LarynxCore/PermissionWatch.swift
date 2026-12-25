import Foundation

/// Notices when Accessibility has just been switched on but this process still can't listen for the talk key.
///
/// On macOS 27 the Accessibility switch also covers Input Monitoring, and once Accessibility has been asked for, Larynx
/// may never appear in the Input Monitoring list. macOS answers "may I listen?" from a copy each process keeps from its
/// first ask, so the Larynx that was running when the switch was turned on goes on hearing no. On Dec 24 one waited two
/// hours for a permission it already had; a fresh copy had it at once.
public struct PermissionWatch {
    private var sawAccessibilityOff = false
    private var checksSinceOn = 0
    private var restarted = false

    public init() {}

    /// Called about once a second while Larynx waits. True once, when a fresh copy is needed to see the permission.
    /// Never true for a copy that started with Accessibility already on, so restarts can't loop.
    public mutating func needsRestart(accessibility: Bool, canListen: Bool) -> Bool {
        guard accessibility else { sawAccessibilityOff = true; checksSinceOn = 0; return false }
        guard sawAccessibilityOff, !canListen, !restarted else { return false }
        checksSinceOn += 1
        guard checksSinceOn >= 2 else { return false }   // a moment for macOS to answer by itself
        restarted = true
        return true
    }
}
