import Foundation
import Testing
@testable import LarynxCore

@Test func twoDeadPressesInARowRestartLarynxAtMostEveryTenMinutes() {
    var mic = DeadMic()
    func press(_ held: Double, _ audio: Double, _ last: Date? = nil, _ now: Date = Date()) -> Bool {
        mic.press(heldSeconds: held, audioSeconds: audio, lastRestart: last, now: now)
    }
    #expect(!press(2, 0))
    #expect(press(2, 0))
    // A working press in between starts the count again; a tap doesn't count either way.
    #expect(!press(2, 0))
    #expect(!press(3, 2.5))
    #expect(!press(2, 0))
    #expect(!press(0.4, 0))
    #expect(press(2, 0))
    // A muted mic still sends some audio: not dead.
    mic = DeadMic()
    #expect(!press(2, 0.2))
    #expect(!press(2, 0.2))
    // Restarted 5 minutes ago: no second restart.
    mic = DeadMic()
    let now = Date()
    #expect(!press(2, 0, now.addingTimeInterval(-300), now))
    #expect(!press(2, 0, now.addingTimeInterval(-300), now))
}
