import AppKit

/// Runs `action` whenever `window` closes, however it was closed: a button, the red button, ⌘W or code.
@MainActor
public final class WindowClose {
    nonisolated(unsafe) private var token: NSObjectProtocol?

    public init(_ window: NSWindow, action: @escaping @MainActor () -> Void) {
        token = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in
            MainActor.assumeIsolated { action() }
        }
    }

    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}
