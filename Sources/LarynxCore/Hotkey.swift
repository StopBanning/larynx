import ApplicationServices
import Carbon.HIToolbox
import Foundation

/// Hold-to-talk on a single modifier key, watched with a keyboard event tap.
/// macOS switches taps off if a callback is slow; we turn ours straight back on.
public final class Hotkey: @unchecked Sendable {
    public enum Key: String, CaseIterable, Sendable {
        case fn, rightOption, rightCommand, rightControl

        var keyCode: Int64 {
            switch self {
            case .fn: return Int64(kVK_Function)
            case .rightOption: return Int64(kVK_RightOption)
            case .rightCommand: return Int64(kVK_RightCommand)
            case .rightControl: return Int64(kVK_RightControl)
            }
        }

        var flag: CGEventFlags {
            switch self {
            case .fn: return .maskSecondaryFn
            case .rightOption: return .maskAlternate
            case .rightCommand: return .maskCommand
            case .rightControl: return .maskControl
            }
        }
    }

    /// Can change while running (the menu bar app's Talk Key menu).
    public var keys: [Key]

    /// The talk keys the person chose (settings.json `keys`), or `fallback` when none are saved. The professional key
    /// is not one of them unless it was chosen as a talk key too.
    public static func talkKeys(saved: String, fallback: [Key]) -> [Key] {
        let keys = saved.split(separator: ",").compactMap { Key(rawValue: String($0)) }
        return keys.isEmpty ? fallback : keys
    }

    /// What to listen for: the talk keys plus the professional key, which has to be heard to work.
    public static func listening(talk: [Key], professional: String) -> [Key] {
        guard let key = Key(rawValue: professional), !talk.contains(key) else { return talk }
        return talk + [key]
    }

    /// The talk keys with `key` turned on or off, in menu order; nil when that would leave none.
    public static func toggled(_ key: Key, in talk: [Key]) -> [Key]? {
        let on = talk.contains(key) ? Set(talk).subtracting([key]) : Set(talk).union([key])
        return on.isEmpty ? nil : Key.allCases.filter(on.contains)
    }
    /// Hands-free: a quick double-tap of a talk key keeps recording after you let go; the next press finishes.
    public var doubleTapLocks = true
    /// Keys that toggle hands-free with a single press (a second macro-pad button, say): press to start, press to finish.
    public var toggleKeys: [Key] = []
    /// The key that started the current dictation (the professional key changes how it is cleaned up).
    public private(set) var pressedKey: Key?
    /// The key event's own timestamp for the current press (0 when unknown): how late Larynx got to it is measured
    /// from here, so a busy Mac that handles the press late doesn't cut off the first words.
    public private(set) var pressStamp: UInt64 = 0
    private var eventStamp: UInt64 = 0
    private let onDown: () -> Void
    private let onUp: () -> Void
    private let onCancel: () -> Void
    private let onLock: () -> Void
    /// Called when macOS switched the listener off (a slow callback, or secure input) and it was switched back on.
    public var onTapRestarted: ((String) -> Void)?
    private var tap: CFMachPort?
    private var isDown = false
    private var cancelled = false
    /// Recording continues with no key held (hands-free).
    public private(set) var isLocked = false
    private var downAt = Date.distantPast
    private var lastTapUp = Date.distantPast
    private var secondTap = false
    /// The press that finished hands-free (or started it with a toggle key): its release does nothing.
    private var swallowUp = false
    /// A press shorter than this counts as a tap.
    static let tapSeconds: TimeInterval = 0.35
    /// The second tap must start within this long after the first one ended.
    static let doubleTapGap: TimeInterval = 0.4

    /// How long ago the current press happened, by the key event's clock; nil when unknown.
    public func secondsSincePress() -> Double? { Hotkey.secondsAgo(pressStamp) }

    /// Seconds from a key event's timestamp to now. CGEvent timestamps are documented as nanoseconds since startup
    /// but have been mach ticks on some Macs, so this takes whichever clock puts the press in the last minute
    /// (on Apple silicon the two differ about 40 times, so only one can fit). Nil when neither does.
    static func secondsAgo(_ stamp: UInt64, machNow: UInt64 = mach_absolute_time(),
                           nanosNow: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
                           timebase: (numer: UInt32, denom: UInt32) = Hotkey.timebase) -> Double? {
        guard stamp > 0 else { return nil }
        if stamp <= machNow {
            let s = Double(machNow - stamp) * Double(timebase.numer) / Double(timebase.denom) / 1e9
            if s < 60 { return s }
        }
        if stamp <= nanosNow {
            let s = Double(nanosNow - stamp) / 1e9
            if s < 60 { return s }
        }
        return nil
    }

    static let timebase: (numer: UInt32, denom: UInt32) = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return (info.numer, info.denom)
    }()

    public convenience init(key: Key, onDown: @escaping () -> Void, onUp: @escaping () -> Void) {
        self.init(keys: [key], onDown: onDown, onUp: onUp, onCancel: {})
    }

    /// Any one of `keys` works as the talk key.
    /// `onCancel` fires instead of `onUp` when another key is pressed while the talk key is held (a shortcut, not dictation).
    public init(keys: [Key], onDown: @escaping () -> Void, onUp: @escaping () -> Void, onCancel: @escaping () -> Void,
                onLock: @escaping () -> Void = {}) {
        self.keys = keys
        self.onCancel = onCancel
        self.onDown = onDown
        self.onUp = onUp
        self.onLock = onLock
    }

    /// Finishes hands-free without a key press (the time limit), exactly as a press would.
    public func finishLocked() { guard isLocked else { return }; isLocked = false; onUp() }

    /// True once the user has allowed this app under Privacy & Security > Input Monitoring.
    public static var canListen: Bool { CGPreflightListenEventAccess() }

    /// Shows macOS's Input Monitoring prompt (once) and lists the app in Settings.
    public static func requestListen() { _ = CGRequestListenEventAccess() }

    /// Needs Input Monitoring permission. Returns false if macOS refused the tap.
    @discardableResult
    public func start() -> Bool {
        let mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue) | CGEventMask(1 << CGEventType.keyDown.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask, callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                Unmanaged<Hotkey>.fromOpaque(refcon).takeUnretainedValue().handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            }, userInfo: me)
        else { return false }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    /// Stamped on every key event Larynx posts itself (the paste's ⌘V, typed words, "scratch that"), so the listener
    /// can tell them from the person's own keys. Without it, a paste landing while the talk key was already held for
    /// the next sentence counted as a shortcut and threw that recording away.
    public static let ownEventMarker: Int64 = 0x4C61_7279_6E78  // "Larynx"

    func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            onTapRestarted?(type == .tapDisabledByTimeout ? "timeout" : "user input")
            return
        }
        if event.getIntegerValueField(.eventSourceUserData) == Hotkey.ownEventMarker { return }
        if type == .keyDown {
            otherKeyDown(code: event.getIntegerValueField(.keyboardEventKeycode))
            return
        }
        guard type == .flagsChanged else { return }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        if ProcessInfo.processInfo.environment["LARYNX_DEBUG"] != nil {
            FileHandle.standardError.write(Data("larynx key: code \(code) flags \(event.flags.rawValue)\n".utf8))
        }
        guard let key = (keys + toggleKeys).first(where: { $0.keyCode == code }) else { return }
        eventStamp = event.timestamp
        defer { eventStamp = 0 }
        keyChanged(key, pressed: Hotkey.isPressed(key, flags: event.flags.rawValue))
    }

    /// Whether `key` is down, from a flagsChanged event's flags.
    public static func isPressed(_ key: Key, flags: UInt64) -> Bool {
        // Left and right bits of each modifier (IOLLEvent.h: NX_DEVICE{L,R}{ALT,CMD,CTL}KEYMASK).
        let sides: (left: UInt64, right: UInt64)
        switch key {
        case .fn: return flags & key.flag.rawValue != 0
        case .rightOption: sides = (0x20, 0x40)
        case .rightCommand: sides = (0x08, 0x10)
        case .rightControl: sides = (0x01, 0x2000)
        }
        // A keyboard that sets neither bit only has the generic flag to go by.
        guard flags & (sides.left | sides.right) != 0 else { return flags & key.flag.rawValue != 0 }
        return flags & sides.right != 0
    }

    /// A non-modifier key went down.
    func otherKeyDown(code: Int64) {
        if isLocked {
            // Hands-free: typing elsewhere is fine; Esc throws the recording away.
            if code == Int64(kVK_Escape) { isLocked = false; onCancel() }
            return
        }
        if isDown { isDown = false; cancelled = true; onCancel() }  // a shortcut, not dictation
    }

    /// A talk or toggle key went down or up. The whole hold / tap / double-tap / hands-free state machine.
    func keyChanged(_ key: Key, pressed: Bool, now: Date = Date()) {
        let isToggle = toggleKeys.contains(key) && !keys.contains(key)
        if pressed {
            guard !isDown, !swallowUp else { return }
            if isLocked { isLocked = false; swallowUp = true; onUp(); return }  // any talk key finishes hands-free
            pressStamp = eventStamp
            if isToggle { pressedKey = key; swallowUp = true; onDown(); isLocked = true; onLock(); return }
            guard !cancelled else { return }
            isDown = true
            downAt = now
            secondTap = doubleTapLocks && now.timeIntervalSince(lastTapUp) < Hotkey.doubleTapGap
            pressedKey = key
            onDown()
        } else {
            if swallowUp { swallowUp = false; return }
            defer { cancelled = false }
            guard isDown else { return }
            isDown = false
            let held = now.timeIntervalSince(downAt)
            if secondTap, held < Hotkey.tapSeconds {
                lastTapUp = .distantPast
                isLocked = true
                onLock()
                return
            }
            lastTapUp = held < Hotkey.tapSeconds ? now : .distantPast
            onUp()
        }
    }
}
