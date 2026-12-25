import AppKit
import LarynxText
import ApplicationServices
import Carbon.HIToolbox

/// Puts text into whatever app has focus: clipboard plus a synthetic Cmd+V, then the old clipboard comes back.
public enum Inserter {
    /// True once the user has allowed this app in System Settings > Privacy & Security > Accessibility.
    public static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows macOS's own Accessibility prompt. The user flips the switch; we never do.
    public static func requestTrust() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    /// Password fields turn on Secure Input, which blocks synthetic keystrokes.
    public static var secureInputActive: Bool { IsSecureEventInputEnabled() }

    /// How long the words stay on the clipboard when nobody sees the paste arrive, before the old clipboard comes back.
    /// A busy app can act on the ⌘V late, and it pastes whatever is on the clipboard then: with the old clipboard back
    /// after half a second (until 21 Dec), that was often the previous dictation instead of the new words.
    public static let unseenPasteHold: TimeInterval = 5

    /// Pastes `text` with a ⌘V. The old clipboard comes back after `delay`, or sooner when the caller sees the words
    /// arrive and calls `giveBack()` on what this returns.
    @discardableResult
    public static func paste(_ text: String, restoreAfter delay: TimeInterval = unseenPasteHold, restore: Bool = true) throws -> Borrowed? {
        guard !text.isEmpty else { return nil }
        guard isTrusted else { throw LarynxError.notTrusted }
        guard !secureInputActive else { throw LarynxError.secureInput }

        let readStart = Date()
        let borrowed = Borrowed(writing: text, to: NSPasteboard.general)
        step("clipboard", since: readStart)

        if ProcessInfo.processInfo.environment["LARYNX_TEST_DROP_PASTE"] != "1" { sendCommandV() }  // tests: a paste that never arrives
        lastPasteSent = Date()
        guard restore else { return nil }
        borrowed.giveBack(after: delay)
        return borrowed
    }

    /// The clipboard a paste borrowed: what was on it, kept so it can be given back once the paste is done with it.
    public final class Borrowed: @unchecked Sendable {
        let board: NSPasteboard
        let saved: [[(NSPasteboard.PasteboardType, Data)]]
        let ourChange: Int

        /// Saves what's on `board`, then puts `text` there (marked transient, see writeTransient).
        /// If the clipboard still holds an earlier paste's words (that paste not yet given back), what that paste saved
        /// is what this one gives back, so the user's own clipboard is never replaced by a dictation.
        public init(writing text: String, to board: NSPasteboard) {
            self.board = board
            if let earlier = Borrowed.latest, earlier.board == board, board.changeCount == earlier.ourChange {
                saved = earlier.saved
            } else {
                saved = (board.pasteboardItems ?? []).map { item in
                    item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
                }
            }
            Inserter.writeTransient(text, to: board)
            ourChange = board.changeCount
            Borrowed.latest = self
        }

        nonisolated(unsafe) static weak var latest: Borrowed?

        /// Puts the old clipboard back now, unless something new was copied since (or it was already given back).
        public func giveBack() {
            guard board.changeCount == ourChange else { return }
            board.clearContents()
            let items = saved.map { pairs -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in pairs { item.setData(data, forType: type) }
                return item
            }
            if !items.isEmpty { board.writeObjects(items) }
            Inserter.lastRestore = Date()
        }

        public func giveBack(after seconds: TimeInterval) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { self.giveBack() }
        }
    }

    /// When the clipboard was last put back after a paste.
    nonisolated(unsafe) static var lastRestore: Date?
    /// Where the late-paste check reports (the app's log). Counts only, never words.
    nonisolated(unsafe) public static var note: ((String) -> Void)?

    /// Measuring for a day whether a "missed" paste was only late (Big Brother R2, Nov 28): 2 s after Larynx inserted
    /// the words a second way, or gave up, how many copies of their start are in the field, and whether the old
    /// clipboard was already back when the second way ran (a late ⌘V would then paste the old clipboard).
    @MainActor static func checkLater(_ element: AXUIElement, text: String, after method: String) {
        let start = String(text.prefix(60))
        let clipboardBack = (lastRestore ?? .distantPast) > (lastPasteSent ?? .distantFuture)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let field = value(of: element) else { note?("late-paste check after \(method): field unreadable 2 s later"); return }
            let copies = field.components(separatedBy: start).count - 1
            note?("late-paste check after \(method): \(copies >= 2 ? "2+" : String(copies)) copies of the words 2 s later; old clipboard \(clipboardBack ? "already back" : "not back yet") when it ran")
        }
    }

    /// The clipboard for a paste: marked transient and auto-generated (the nspasteboard.org convention), so clipboard
    /// managers don't record every dictation. The "copied, press ⌘V" fallback is written normally instead, except for a
    /// password field (copyOnly's `concealed`).
    /// When the last ⌘V was sent, for the key-up-to-paste time in each dictation's record.
    nonisolated(unsafe) public static var lastPasteSent: Date?
    /// How long each part of the last delivery took before the ⌘V went out, in ms (for the log when a paste is slow).
    nonisolated(unsafe) public static var lastSteps: [(String, Int)] = []
    static func step(_ name: String, since start: Date) { lastSteps.append((name, Int(Date().timeIntervalSince(start) * 1000))) }

    public static let transientTypes = [NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
                                        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")]
    public static func writeTransient(_ text: String, to board: NSPasteboard) {
        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for type in transientTypes { item.setData(Data(), forType: type) }
        board.writeObjects([item])
    }

    /// Puts text on the clipboard and leaves it there, for when pasting is impossible. The transcript is never lost.
    /// `concealed`: words meant for a password field. They are marked concealed and transient (clipboard managers
    /// leave them out) and taken off the clipboard after `concealedSeconds`, unless something else was copied since.
    @discardableResult
    public static func copyOnly(_ text: String, concealed: Bool = false, to board: NSPasteboard = .general) -> Int {
        board.clearContents()
        guard concealed else {
            board.setString(text, forType: .string)
            return board.changeCount
        }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        for type in concealedTypes { item.setData(Data(), forType: type) }
        board.writeObjects([item])
        let written = board.changeCount
        nonisolated(unsafe) let later = board
        DispatchQueue.main.asyncAfter(deadline: .now() + concealedSeconds) { clearIfUnchanged(later, since: written) }
        return written
    }

    public static let concealedSeconds: TimeInterval = 30
    public static let concealedTypes = [NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")] + transientTypes

    /// Empties the clipboard if nothing was copied after the write that returned `changeCount`.
    public static func clearIfUnchanged(_ board: NSPasteboard, since changeCount: Int) {
        if board.changeCount == changeCount { board.clearContents() }
    }

    public enum Delivery: Sendable, Equatable {
        case inserted
        case copied(String)  // why the paste didn't happen
        case pastedAndCopied(String)  // pasted, but unconfirmed, so it's also on the clipboard; the payload is a reason code
        case insertedBy(String)  // the paste didn't arrive; inserted another way ("accessibility", "typing")

        /// The words are in the field (pasted, or inserted another way).
        public var isInserted: Bool {
            switch self { case .inserted, .insertedBy: return true; default: return false }
        }

        /// A short code for why the words weren't confirmed in the field (nil when they were), kept in history.
        public var reason: String? {
            switch self {
            case .inserted, .insertedBy: return nil
            case .pastedAndCopied(let code): return code
            case .copied(let why): return "copied: " + why
            }
        }

        public var label: String {
            switch self {
            case .inserted: return "inserted"
            case .copied: return "copied"
            case .pastedAndCopied: return "pasted+copied"
            case .insertedBy(let how): return "inserted by " + how
            }
        }
    }

    /// Pastes into `target` (the app that was in front when the user started talking), bringing it back to the front
    /// first if they switched away. Anything that stops the paste falls back to leaving the text on the clipboard.
    /// `LARYNX_FORCE_COPY=1` forces the fallback, for testing.
    @MainActor
    public static func deliver(_ text: String, to target: NSRunningApplication? = nil, privateField: Bool = false,
                               keepsCapital: ((String) -> Bool)? = nil) async -> Delivery {
        var text = text
        lastSteps = []
        if ProcessInfo.processInfo.environment["LARYNX_FORCE_COPY"] == "1" {
            copyOnly(text, concealed: privateField || secureInputActive); return .copied("LARYNX_FORCE_COPY is set")
        }
        var start = Date()
        if let target, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            defer { step("front", since: start) }
            guard !target.isTerminated else { copyOnly(text, concealed: privateField || secureInputActive); return .copied("the app you started in has quit") }
            target.activate()
            for _ in 0..<6 where NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                copyOnly(text, concealed: privateField || secureInputActive); return .copied("could not bring \(target.localizedName ?? "the app") back to the front")
            }
            try? await Task.sleep(nanoseconds: 80_000_000)  // let its window take key focus
        }
        start = Date()
        let focus = focusedField(in: target ?? NSWorkspace.shared.frontmostApplication)
        step("focus", since: start)
        guard focus.editable != false else {
            // Nothing to type into: pressing ⌘V would lose the words, so leave them on the clipboard.
            copyOnly(text, concealed: privateField || secureInputActive); return .copied("no text field has focus (\(focus.role))")
        }
        // Where the field's text can be read, note it now so we can tell whether the paste arrived.
        start = Date()
        let element = focus.editable == true ? focusedElement(in: target ?? NSWorkspace.shared.frontmostApplication) : nil
        let before = element.flatMap(value(of:))
        // Fit the words to what's already there: a missing space, or a capital that only meant "new sentence".
        if let keepsCapital, let element, Settings.shared.string(.fitToField) != "off", let cursor = textBeforeCursor(element) {
            text = Fit.adjust(text, before: cursor.before, replacingSelection: cursor.selected > 0,
                              keepsCapital: keepsCapital, isEnglish: { Vocabulary.isEnglish($0) })
        }
        step("read", since: start)
        let borrowed: Borrowed?
        do {
            // When macOS can't say whether a text field has focus, paste anyway but keep the words on the clipboard.
            borrowed = try paste(text, restore: focus.editable == true)
        }
        catch { copyOnly(text, concealed: privateField || secureInputActive); return .copied("\(error)") }
        guard focus.editable == true else { return .pastedAndCopied(Self.reasonCode(forRole: focus.role)) }
        guard let element, let before, Settings.shared.string(.verifyPaste) != "off" else { return .inserted }
        // Only a field that is readable, still the same field, and still exactly the same text after 0.6 s counts as
        // a paste that didn't arrive. Anything else (it changed, can't be read, or the app replaced the field, as
        // Claude does right after a message is sent) is left alone, so text is never inserted twice.
        let app = target ?? NSWorkspace.shared.frontmostApplication
        switch await outcome(element, in: app, from: before, text: text, within: 0.6) {
        case .changed: borrowed?.giveBack(); return .inserted  // the app has taken the paste: the clipboard is done with
        // Can't tell (the app replaced the field, or it can't be read): never paste again, but leave the words on
        // the clipboard too, so a paste that missed is one ⌘V away instead of gone.
        case .unknown(let why): copyOnly(text, concealed: privateField || secureInputActive); return .pastedAndCopied("paste " + why)
        case .unchanged: break
        }
        if AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFString) == .success {
            switch await outcome(element, in: app, from: before, text: text, within: 0.3) {
            case .changed: checkLater(element, text: text, after: "accessibility"); return .insertedBy("accessibility")
            case .unknown(let why): copyOnly(text, concealed: privateField || secureInputActive); return .pastedAndCopied("insert " + why)
            case .unchanged: break
            }
        }
        if case .unchanged = await outcome(element, in: app, from: before, text: text, within: 0) {
            // Typed keys take on any modifier held at that moment. With the talk key (Right Command) already down
            // for the next dictation, the words arrived as ⌘-shortcuts (Claude's sidebar closed, a folder opened).
            // Type only once every modifier is let go; otherwise leave the words on the clipboard.
            guard await modifiersReleased(within: 1.0) else {
                copyOnly(text, concealed: privateField || secureInputActive); return .copied("a key was held down, so the words were not typed")
            }
            typeUnicode(text)
            if case .changed = await outcome(element, in: app, from: before, text: text, within: 0.5) {
                checkLater(element, text: text, after: "typing"); return .insertedBy("typing")
            }
        }
        checkLater(element, text: text, after: "giving up")
        copyOnly(text, concealed: privateField || secureInputActive)
        return .copied("the paste didn't arrive in the field")
    }

    /// The focused element in `app` (nil when there's none or it can't be read).
    static func focusedElement(in app: NSRunningApplication?) -> AXUIElement? {
        guard isTrusted, let app else { return nil }
        var value: CFTypeRef?
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)  // a hung or sleeping app must not stall delivery
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }

    /// The field's text before the cursor and how many characters are selected (nil when it can't be read).
    static func textBeforeCursor(_ element: AXUIElement) -> (before: String, selected: Int)? {
        guard let text = value(of: element) else { return nil }
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return nil }
        let utf16 = Array(text.utf16)
        guard range.location >= 0, range.location <= utf16.count else { return nil }
        return (String(decoding: utf16[..<range.location], as: UTF16.self), range.length)
    }

    static func value(of element: AXUIElement) -> String? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &v) == .success ? v as? String : nil
    }

    /// Every question to another app is given up after a quarter of a second, unless it sets its own limit. macOS waits
    /// 6 s by default, a limit set on an app doesn't carry over to its fields, and many of these questions are asked on
    /// the main thread, where the talk key is heard. Called once at launch.
    public static func limitWaits() { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.25) }

    enum FieldOutcome { case changed, unchanged, unknown(String) }

    /// The reason code for a paste sent without knowing a text field had focus.
    static func reasonCode(forRole role: String) -> String {
        if role == "window without a focused element" { return "no-focused-element" }
        if role == "unknown" { return "not-trusted" }
        if role.hasPrefix("unknown (") { return "focus-error-" + role.dropFirst(9).dropLast() }
        return "role-" + role
    }

    /// Checks every 50 ms for `seconds`, always against the field that has focus now. `.changed`: the same field's
    /// text differs from `before`, or the focused field (even a rebuilt one, as Claude makes after a message is sent)
    /// now contains the dictated words. `.unchanged`: the same field still holds exactly `before`. `.unknown`: neither
    /// could be established by the deadline (unreadable, or a different field without the words).
    static func outcome(_ element: AXUIElement, in app: NSRunningApplication?, from before: String, text: String,
                        within seconds: Double) async -> FieldOutcome {
        let deadline = Date().addingTimeInterval(seconds)
        let needle = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        var result = FieldOutcome.unknown("unreadable")
        repeat {
            if let now = focusedElement(in: app) {
                if let value = value(of: now) {
                    if CFEqual(now, element) {
                        if arrived(text, in: value, before: before) { return .changed }
                        // Changed, but not to the words (the app pasted something else): never insert them again.
                        result = value == before ? .unchanged : .unknown("changed-not-the-words")
                    } else {
                        if !needle.isEmpty, value.contains(needle) { return .changed }
                        result = .unknown("field-replaced")
                    }
                } else {
                    result = .unknown(CFEqual(now, element) ? "value-unreadable" : "replaced-unreadable")
                }
            } else {
                result = .unknown("no-focused-element")
            }
            if seconds == 0 { return result }
            try? await Task.sleep(nanoseconds: 50_000_000)
        } while Date() < deadline
        return result
    }

    /// Whether a paste of `text` has arrived in a field that held `before` and now holds `value`: the field holds one
    /// more copy of the words' start than it did. Any other change (the old clipboard pasted, the field emptied) is not
    /// the words arriving. Runs of spaces, line breaks and non-breaking spaces count as one space, as editors change them.
    public static func arrived(_ text: String, in value: String, before: String) -> Bool {
        func flat(_ s: String) -> String {
            s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        let needle = String(flat(text).prefix(60))
        guard !needle.isEmpty else { return value != before }
        return flat(value).components(separatedBy: needle).count > flat(before).components(separatedBy: needle).count
    }

    /// Whether the field's text differs from `before` at some point within `seconds` (checked every 50 ms).
    static func changes(_ element: AXUIElement, from before: String, within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if let now = value(of: element), now != before { return true }
            if seconds == 0 { return false }
            try? await Task.sleep(nanoseconds: 50_000_000)
        } while Date() < deadline
        return false
    }

    /// Posts a key event marked as Larynx's own, so the talk-key listener ignores it.
    static func postOwn(_ event: CGEvent?) {
        event?.setIntegerValueField(.eventSourceUserData, value: Hotkey.ownEventMarker)
        event?.post(tap: .cghidEventTap)
    }

    static let modifierKeys: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]

    /// True once no modifier key is physically held, waiting up to `seconds`.
    static func modifiersReleased(within seconds: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if CGEventSource.flagsState(.hidSystemState).intersection(modifierKeys).isEmpty { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    /// Types `text` as Unicode key events, a few characters at a time: the fallback for fields that ignore ⌘V.
    /// Each event says outright that no modifier is held, so it can never be read as a shortcut.
    static func typeUnicode(_ text: String) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let units = Array(text.utf16)
        var i = 0
        while i < units.count {
            let chunk = Array(units[i..<min(i + 16, units.count)])
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                chunk.withUnsafeBufferPointer { event?.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: $0.baseAddress) }
                event?.flags = []
                postOwn(event)
            }
            usleep(4000)
            i += 16
        }
    }

    /// ⌘Z in the front app, for "scratch that" (the key that types "z" in the current layout).
    public static func sendUndo() {
        guard isTrusted else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(keyCode(for: "z", fallback: kVK_ANSI_Z))
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: down)
            event?.flags = .maskCommand
            postOwn(event)
        }
    }

    /// What has keyboard focus in `app`: `editable` is true for a text field, false for something that can't take
    /// text (a button, a list, the window itself, nothing at all), nil when the app doesn't say.
    /// Asks the app to build its accessibility tree now (Chrome and Electron apps only do so when asked), so its
    /// text field can be read by the time the words are pasted. Called at key-down; cheap when it's already on.
    public static func wake(_ app: NSRunningApplication?) {
        guard isTrusted, let app else { return }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        AccessibilityModes.enable(appElement, pid: app.processIdentifier)
    }

    public static func focusedField(in app: NSRunningApplication?) -> (editable: Bool?, role: String) {
        guard isTrusted, let app else { return (nil, "unknown") }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, 0.25)  // a hung or sleeping app must not stall delivery
        // Chrome and Electron apps (Claude, Slack, VS Code) only build their accessibility tree when asked.
        AccessibilityModes.enable(appElement, pid: app.processIdentifier)
        var value: CFTypeRef?
        var err = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &value)
        // A tree switched on moments ago may not be built yet: the app reports no focus, or only its window. Wait
        // until it has been on for `buildSeconds` at most (it is woken at key-down, so this rarely waits at all).
        while err == .noValue || role(of: value) == kAXWindowRole,
              let since = AccessibilityModes.secondsSinceTurnedOn(pid: app.processIdentifier), since < AccessibilityModes.buildSeconds {
            usleep(30_000)
            value = nil
            err = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &value)
        }
        if err == .noValue {
            // Chrome can report no focused element even with a page open; only trust "nothing" when there's no window either.
            var window: CFTypeRef?
            let hasWindow = AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &window) == .success
            return hasWindow ? (nil, "window without a focused element") : (false, "no window")
        }
        guard err == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return (nil, "unknown (\(err.rawValue))") }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)  // the app's own timeout doesn't carry over to its elements
        func string(_ attr: String) -> String? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attr as CFString, &v) == .success ? v as? String : nil
        }
        let role = string(kAXRoleAttribute) ?? "?"
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return (true, role) }
        var settable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success, settable.boolValue {
            return (true, role)
        }
        var editable: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXEditable" as CFString, &editable) == .success, (editable as? Bool) == true {
            return (true, role)
        }
        // Terminals and some custom editors take typing without looking like text fields.
        if ["AXScrollArea", "AXGroup", "AXUnknown", "AXWebArea"].contains(role) { return (nil, role) }
        return (false, role)
    }

    private static func role(of value: CFTypeRef?) -> String? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var role: CFTypeRef?
        return AXUIElementCopyAttributeValue(value as! AXUIElement, kAXRoleAttribute as CFString, &role) == .success ? role as? String : nil
    }

    private static func sendCommandV() {
        let source = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(keyCode(for: "v", fallback: kVK_ANSI_V))
        let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        postOwn(down)
        postOwn(up)
    }

    /// The key that types `letter` in the current layout (Dvorak, AZERTY...), falling back to the US position.
    private static func keyCode(for letter: Character, fallback: Int) -> Int {
        let kVK_ANSI_V = fallback
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return kVK_ANSI_V }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes -> Int in
            guard let layout = bytes.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return kVK_ANSI_V }
            for code in 0..<128 {
                var deadKeys: UInt32 = 0
                var length = 0
                var chars = [UniChar](repeating: 0, count: 4)
                let status = UCKeyTranslate(
                    layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                    OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars)
                if status == noErr, length == 1, chars[0] == UniChar(letter.asciiValue ?? 0) { return code }
            }
            return kVK_ANSI_V
        }
    }
}


/// Chrome and Electron apps (Claude, Slack, VS Code) only build their accessibility tree when asked, through two
/// attributes. Left on, the app keeps that tree up to date for as long as it runs, which costs it real work on a very
/// long page (suspected in two Claude freezes, Nov 11). So Larynx turns them on only for the apps it reads, and turns
/// them back off `holdSeconds` after the last use, unless they were already on before it came (VoiceOver, say).
public enum AccessibilityModes {
    static let attributes = ["AXManualAccessibility", "AXEnhancedUserInterface"]
    public static let holdSeconds: TimeInterval = 25
    private static let lock = NSLock()
    nonisolated(unsafe) private static var enabledByUs: [pid_t: [String]] = [:]
    nonisolated(unsafe) private static var release: [pid_t: DispatchWorkItem] = [:]
    nonisolated(unsafe) private static var turnedOnAt: [pid_t: Date] = [:]
    /// How long an app may take to build its tree after Larynx switched it on, before a read gives up waiting.
    public static let buildSeconds: TimeInterval = 1.5

    /// Seconds since Larynx switched the app's tree on (nil if it didn't, or it was already on).
    public static func secondsSinceTurnedOn(pid: pid_t) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return turnedOnAt[pid].map { Date().timeIntervalSince($0) }
    }

    /// Returns true when it switched something on just now (the app's tree is still being built).
    @discardableResult
    static func enable(_ appElement: AXUIElement, pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var justTurnedOn = false
        if enabledByUs[pid] == nil {
            var turnedOn: [String] = []
            for attribute in attributes {
                var value: CFTypeRef?
                let wasOn = AXUIElementCopyAttributeValue(appElement, attribute as CFString, &value) == .success && (value as? Bool) == true
                if !wasOn, AXUIElementSetAttributeValue(appElement, attribute as CFString, kCFBooleanTrue) == .success {
                    turnedOn.append(attribute)
                }
            }
            enabledByUs[pid] = turnedOn
            justTurnedOn = !turnedOn.isEmpty
            if justTurnedOn { turnedOnAt[pid] = Date() }
        }
        // Each use pushes the switch-off back: it happens once the app has gone `holdSeconds` without Larynx.
        release[pid]?.cancel()
        let work = DispatchWorkItem { AccessibilityModes.disable(pid: pid) }
        release[pid] = work
        // Not on the main thread: a hung app would hold the talk key while it is asked.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + holdSeconds, execute: work)
        return justTurnedOn
    }

    /// Whether Larynx is holding the app's accessibility tree on right now (false: the next read finds it off,
    /// unless something else such as VoiceOver turned it on).
    public static func isHeld(pid: pid_t) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return enabledByUs[pid] != nil
    }

    /// Turns off what Larynx turned on in that app (nothing it found already on).
    public static func disable(pid: pid_t) {
        lock.lock(); defer { lock.unlock() }
        release[pid] = nil
        turnedOnAt[pid] = nil
        guard let attrs = enabledByUs.removeValue(forKey: pid), !attrs.isEmpty else { return }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        for attribute in attrs { AXUIElementSetAttributeValue(appElement, attribute as CFString, kCFBooleanFalse) }
    }

    /// At quit: switch everything back off.
    public static func disableAll() {
        lock.lock(); let pids = Array(enabledByUs.keys); lock.unlock()
        for pid in pids { disable(pid: pid) }
    }
}
