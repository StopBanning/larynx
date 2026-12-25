import Testing
@testable import LarynxCore

/// Runs a watch over one check a second, and says at which checks it asked for a restart.
private func restarts(_ checks: [(accessibility: Bool, canListen: Bool)]) -> [Int] {
    var watch = PermissionWatch(), asked: [Int] = []
    for (i, c) in checks.enumerated() where watch.needsRestart(accessibility: c.accessibility, canListen: c.canListen) { asked.append(i) }
    return asked
}

@Test func accessibilityTurnedOnWhileWaitingRestartsLarynxOnce() {
    // Off, then on: macOS gets one check to answer by itself, then one restart and no more.
    #expect(restarts([(false, false), (true, false), (true, false), (true, false), (true, false)]) == [2])
}

@Test func aCopyThatStartsWithAccessibilityOnNeverRestarts() {
    // The restarted copy, or a Mac where Input Monitoring is a switch of its own: it waits, it doesn't loop.
    #expect(restarts(Array(repeating: (true, false), count: 10)) == [])
}

@Test func noRestartWhenListeningWorksOrAccessibilityIsOff() {
    #expect(restarts(Array(repeating: (false, false), count: 5) + Array(repeating: (true, true), count: 5)) == [])
    // Switched on and straight off again: the count starts over.
    #expect(restarts([(false, false), (true, false), (false, false), (true, false)]) == [])
}
