import AppKit
import Testing
@testable import LarynxCore

/// Setup's microphone meter stopped only from the Done button: closed with the red button, it kept the microphone on
/// until Larynx quit. Whatever closes the window has to run the clean-up.
@MainActor @Test func closingAWindowAnyWayRunsItsCleanUpEachTime() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled, .closable],
                          backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    var stops = 0
    let watch = WindowClose(window) { stops += 1 }
    window.close()
    #expect(stops == 1)
    // Opened and closed again later. AppKit posts nothing for a window that isn't showing, so the test posts it.
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
    #expect(stops == 2)
    let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    other.isReleasedWhenClosed = false
    other.close()   // another window's close is none of its business
    #expect(stops == 2)
    _ = watch
}
