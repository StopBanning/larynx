import CoreGraphics
import Foundation
import Testing
@testable import LarynxCore

/// Records what the key listener asked for, driven by synthetic key changes and timestamps.
private final class Probe {
    var events: [String] = []
    lazy var hotkey = Hotkey(keys: [.rightCommand], onDown: { self.events.append("down") }, onUp: { self.events.append("up") },
                             onCancel: { self.events.append("cancel") }, onLock: { self.events.append("lock") })
    var t = Date(timeIntervalSince1970: 1_000)
    func press(_ key: Hotkey.Key = .rightCommand, after: TimeInterval = 0.05) { t += after; hotkey.keyChanged(key, pressed: true, now: t) }
    func release(_ key: Hotkey.Key = .rightCommand, after: TimeInterval) { t += after; hotkey.keyChanged(key, pressed: false, now: t) }
}

@Test func holdToTalkIsUnchanged() {
    let p = Probe()
    p.press(); p.release(after: 2.0)
    #expect(p.events == ["down", "up"])
    #expect(!p.hotkey.isLocked)
}

@Test func doubleTapLocksAndTheNextPressFinishes() {
    let p = Probe()
    p.press(); p.release(after: 0.12)            // first tap: a too-short recording the app discards
    p.press(after: 0.15); p.release(after: 0.12) // second tap: stays recording
    #expect(p.events == ["down", "up", "down", "lock"])
    #expect(p.hotkey.isLocked)
    p.hotkey.otherKeyDown(code: 0)               // typing elsewhere doesn't stop hands-free
    #expect(p.hotkey.isLocked)
    p.press(after: 20); p.release(after: 0.1)    // one press finishes; its release is ignored
    #expect(p.events == ["down", "up", "down", "lock", "up"])
    #expect(!p.hotkey.isLocked)
}

@Test func slowSecondTapOrLongSecondPressDoesNotLock() {
    let p = Probe()
    p.press(); p.release(after: 0.12)
    p.press(after: 0.9); p.release(after: 0.12)  // too long a gap: two separate taps
    #expect(!p.hotkey.isLocked)
    let q = Probe()
    q.press(); q.release(after: 0.12)
    q.press(after: 0.15); q.release(after: 3.0)  // tap then a real hold: normal dictation
    #expect(q.events == ["down", "up", "down", "up"])
    #expect(!q.hotkey.isLocked)
}

@Test func escapeCancelsHandsFreeAndShortcutsCancelAHold() {
    let p = Probe()
    p.press(); p.release(after: 0.1); p.press(after: 0.1); p.release(after: 0.1)
    p.hotkey.otherKeyDown(code: 53)  // Esc
    #expect(p.events.last == "cancel")
    #expect(!p.hotkey.isLocked)
    let q = Probe()
    q.press(); q.hotkey.otherKeyDown(code: 8)  // ⌘C while holding: a shortcut
    q.release(after: 0.3)
    #expect(q.events == ["down", "cancel"])
}

@Test func toggleKeyStartsAndFinishesWithOnePressEach() {
    let p = Probe()
    p.hotkey.toggleKeys = [.rightControl]
    p.press(.rightControl); p.release(.rightControl, after: 0.1)
    #expect(p.events == ["down", "lock"])
    p.press(.rightControl, after: 10); p.release(.rightControl, after: 0.1)
    #expect(p.events == ["down", "lock", "up"])
    p.hotkey.doubleTapLocks = false
    let q = Probe(); q.hotkey.doubleTapLocks = false
    q.press(); q.release(after: 0.1); q.press(after: 0.1); q.release(after: 0.1)
    #expect(!q.hotkey.isLocked)  // double-tap turned off
}

@Test func larynxsOwnPasteDoesNotCancelTheNextDictation() {
    // The previous dictation's ⌘V lands while the talk key is already held for the next one.
    let p = Probe()
    p.press()
    let own = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
    own.flags = .maskCommand
    own.setIntegerValueField(.eventSourceUserData, value: Hotkey.ownEventMarker)
    p.hotkey.handle(type: .keyDown, event: own)
    p.release(after: 1.0)
    #expect(p.events == ["down", "up"])
    // The person's own ⌘V while holding is still a shortcut.
    let q = Probe()
    q.press()
    let theirs = CGEvent(keyboardEventSource: nil, virtualKey: 9, keyDown: true)!
    theirs.flags = .maskCommand
    q.hotkey.handle(type: .keyDown, event: theirs)
    q.release(after: 1.0)
    #expect(q.events == ["down", "cancel"])
}

@Test func howLateAPressWasHandledReadsEitherKeyEventClock() {
    let tb: (numer: UInt32, denom: UInt32) = (125, 3)  // Apple silicon: one mach tick is 41.67 ns
    let machNow: UInt64 = 780_000_000_000, nanosNow: UInt64 = 32_500_000_000_000
    // Stamp in mach ticks, half a second (12 million ticks) ago.
    let a = Hotkey.secondsAgo(machNow - 12_000_000, machNow: machNow, nanosNow: nanosNow, timebase: tb)
    #expect(a != nil && abs(a! - 0.5) < 0.001)
    // Stamp in nanoseconds, 1.2 s ago.
    let b = Hotkey.secondsAgo(nanosNow - 1_200_000_000, machNow: machNow, nanosNow: nanosNow, timebase: tb)
    #expect(b != nil && abs(b! - 1.2) < 0.001)
    // No stamp (a synthetic press), or one that fits neither clock.
    #expect(Hotkey.secondsAgo(0, machNow: machNow, nanosNow: nanosNow, timebase: tb) == nil)
    #expect(Hotkey.secondsAgo(nanosNow + 5, machNow: machNow, nanosNow: nanosNow, timebase: tb) == nil)
    // A press handled without an event (tests, synthetic keys) has no lateness.
    #expect(Probe().hotkey.secondsSincePress() == nil)
}

/// The professional key is listened for while it is set, but it is not a talk key: the Talk Key menu and Settings
/// start from the saved talk keys, so turning a talk key on or off never saves the professional key as one.
@Test func theProfessionalKeyIsHeardButIsNoTalkKey() {
    #expect(Hotkey.talkKeys(saved: "rightOption", fallback: [.fn]) == [.rightOption])
    #expect(Hotkey.talkKeys(saved: "", fallback: [.fn]) == [.fn])
    #expect(Hotkey.listening(talk: [.rightOption], professional: "rightCommand") == [.rightOption, .rightCommand])
    #expect(Hotkey.listening(talk: [.rightOption, .rightCommand], professional: "rightCommand") == [.rightOption, .rightCommand])
    #expect(Hotkey.listening(talk: [.rightOption], professional: "none") == [.rightOption])
}

@Test func turningATalkKeyOnOrOffKeepsAtLeastOne() {
    #expect(Hotkey.toggled(.fn, in: [.rightOption]) == [.fn, .rightOption])
    #expect(Hotkey.toggled(.fn, in: [.fn, .rightOption]) == [.rightOption])
    #expect(Hotkey.toggled(.rightOption, in: [.rightOption]) == nil)
}

/// Right Option let go while Left Option is still held: the generic Option flag stays on, but the right-hand bit
/// (NX_DEVICERALTKEYMASK) goes off, so the talk key is up. Keyboards that set no left/right bits fall back to the
/// generic flag.
@Test func aRightHandKeyIsUpEvenWhileItsLeftTwinIsHeld() {
    let option = CGEventFlags.maskAlternate.rawValue, command = CGEventFlags.maskCommand.rawValue
    #expect(Hotkey.isPressed(.rightOption, flags: option | 0x40))
    #expect(Hotkey.isPressed(.rightOption, flags: option | 0x20 | 0x40))
    #expect(!Hotkey.isPressed(.rightOption, flags: option | 0x20))
    #expect(!Hotkey.isPressed(.rightCommand, flags: command | 0x08))
    #expect(Hotkey.isPressed(.rightCommand, flags: command | 0x10))
    #expect(Hotkey.isPressed(.rightOption, flags: option))
    #expect(!Hotkey.isPressed(.rightOption, flags: 0))
    #expect(Hotkey.isPressed(.fn, flags: CGEventFlags.maskSecondaryFn.rawValue))
}
