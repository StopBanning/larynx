import AppKit
import AVFoundation
import Foundation
import LarynxCore
import LarynxText

// Talk keys: --key, else the `keys` setting, else Right Option. New users pick one in the setup window. Until Nov 28 the
// default was Fn, Right Option and Right Command together: a right-hand ⌘C flashed the microphone, and Fn is also the
// Globe key. Anyone set up before then keeps those three, written into their settings once.
let savedKeys = (Settings.shared.string(.keys)).split(separator: ",").compactMap { Hotkey.Key(rawValue: String($0)) }
let listenKeys: [Hotkey.Key] = {
    if let key = option("--key").flatMap(Hotkey.Key.init(rawValue:)) { return [key] }
    if !savedKeys.isEmpty { return savedKeys }
    if inApp, Settings.shared.string(.onboarded) == "true" {
        let earlier: [Hotkey.Key] = [.fn, .rightOption, .rightCommand]
        try? Settings.shared.set(earlier.map(\.rawValue).joined(separator: ","), for: .keys)
        return earlier
    }
    return [.rightOption]
}()
// MARK: - Menu bar (app mode)

let inApp = Bundle.main.bundleURL.pathExtension == "app"
nonisolated(unsafe) var statusItem: NSStatusItem?
nonisolated(unsafe) var statusLine: NSMenuItem?

func setStatus(_ text: String, recording: Bool = false) {
    DispatchQueue.main.async {
        statusLine?.title = text
        statusItem?.button?.image = NSImage(systemSymbolName: recording ? "mic.fill" : "mic", accessibilityDescription: "Larynx")
    }
}

func makeMenuBarItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "mic", accessibilityDescription: "Larynx")
    let menu = NSMenu()
    menu.delegate = MenuController.shared
    item.menu = menu
    statusItem = item
    statusLine = MenuController.shared.statusLine
}

extension Hotkey.Key {
    var label: String {
        switch self {
        case .fn: return "Fn"
        case .rightOption: return "Right Option"
        case .rightCommand: return "Right Command"
        case .rightControl: return "Right Control"
        }
    }
}

/// Professional when the professional key started this dictation, or when the menu's Professional Style is on
///. Fixed at key-down, like the target app.
func dictationStyle(key: Hotkey.Key?, settings: Settings = .shared) -> Style {
    if let key, settings.string(.professionalKey) == key.rawValue { return .professional }
    return Style(rawValue: settings.string(.style)) ?? .casual
}

/// The talk keys plus the professional key, which has to be one of them to be heard.
func withProfessionalKey(_ keys: [Hotkey.Key], settings: Settings = .shared) -> [Hotkey.Key] {
    Hotkey.listening(talk: keys, professional: settings.string(.professionalKey))
}

/// The talk keys as chosen, without the professional key the hotkey also listens for (menus and Settings show these).
func chosenTalkKeys(settings: Settings = .shared) -> [Hotkey.Key] {
    Hotkey.talkKeys(saved: settings.string(.keys), fallback: listenKeys)
}

/// Runs a made-up sentence through the cleanup, so its rules are ready before the first dictation (28 to 114 ms for the
/// first one after a launch, 7 after that).
func warmCleanup() {
    Task.detached(priority: .utility) {
        let text = "So, um, I think we should meet on Tuesday at five thirty, no, six, and bring twenty two copies."
        let sample = Transcript(text: text, raw: text, engine: engine.rawValue, mode: .standard, audioSeconds: 1, asrMs: 0,
                                rewriteMs: 0, totalMs: 0, rewrite: "off", rewritten: false)
        let context = Pipeline.Context(tidy: true, rewrite: false, forceRewrite: false, snippets: Snippets.load(), dictionary: Dictionary.load(),
                                       caseTerms: [], screenTerms: [], settings: Settings.shared.snapshot(), style: .casual)
        _ = await Pipeline().run(sample, context: context)
        _ = Vocabulary.isEnglish("copies")
    }
}

@MainActor func runListen(keys: [Hotkey.Key]) async {
    setStatus("Asking for permissions...")
    guard await requestMicrophone() else { setStatus("Microphone access refused"); log("microphone access was refused"); return }
    if !Hotkey.canListen {
        Hotkey.requestListen()
        log("waiting for Input Monitoring: System Settings > Privacy & Security > Input Monitoring")
    }
    if !Inserter.isTrusted {
        Inserter.requestTrust()
        log("waiting for Accessibility: System Settings > Privacy & Security > Accessibility")
    }
    var watch = PermissionWatch()
    while !Hotkey.canListen {
        setStatus(Inserter.isTrusted ? "Needs Input Monitoring permission" : "Needs Accessibility permission")
        if inApp, watch.needsRestart(accessibility: Inserter.isTrusted, canListen: Hotkey.canListen) {
            log("Accessibility was switched on but this copy still can't listen: restarting to pick it up")
            FirstRun.reopenAfterRestart()
            restartLarynx()
            return
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }
    if inApp { Task { @MainActor in MeetingController.shared.recoverCutOff() } }
    if inApp { switchAppsBackAtQuit() }

    // Each press is one utterance with its own target app, captured at key-down, so switching apps mid-sentence
    // (or a slow result) never sends text to the wrong place.
    // The menu bar app keeps the microphone open for `micWarm` seconds after a dictation, so the next press starts
    // instantly (a cold start loses the first 150-300 ms). Command-line tools and serve close it at once.
    if inApp { recorder.warmSeconds = { Double(Settings.shared.string(.micWarm)) ?? 30 } }
    recorder.deviceUID = { Settings.shared.string(.micDevice) }
    let keys = withProfessionalKey(keys)
    var modelReady = false
    let hotkey = Hotkey(keys: keys, onDown: {
        guard modelReady else {
            // The first start after an update can take a minute or more. The key did nothing at all until then.
            log("dictation key: the speech model is still loading")
            if inApp { Pill.shared.message("Still loading the speech model. Try again in a moment", symbol: "hourglass", seconds: 2) }
            return
        }
        // A dictation during a meeting is for another app, not the meeting: the meeting's microphone side pauses.
        if inApp { DispatchQueue.main.async { MeetingController.shared.setDictating(true) } }
        let session = ListenSession(target: NSWorkspace.shared.frontmostApplication)
        session.style = dictationStyle(key: activeHotkey?.pressedKey)
        // Which key started it (no text): a macro pad or a keyboard without some keys makes this the only way to know.
        log("dictation key: \(activeHotkey?.pressedKey?.label ?? "?")\(session.style == .professional ? ", professional" : "")")
        // Wake the speech model while you talk: after a pause it sleeps, and a short dictation would wait for it.
        // Started before the microphone, which itself takes 0.1 to 1.2 s to open after a pause on a busy Mac (Nov 28).
        if inApp {
            ListenSession.warming = true
            Task.detached(priority: .userInitiated) {
                await transcriber.warmUp()
                await MainActor.run { ListenSession.warming = false }
            }
        }
        let micStart = Date()
        // How long ago the key really went down: a busy Mac can get to the press seconds late (Dec 1).
        let late = activeHotkey?.secondsSincePress()
        do { try recorder.start(lateBy: late ?? 0) } catch {
            session.reset(); log("microphone would not open: \(error)")
            setStatus("The microphone would not open")
            if inApp { Task { @MainActor in Pill.shared.message("The microphone would not open. Check it in Settings", symbol: "mic.slash", tint: .systemOrange, seconds: 3) } }
            if inApp { DispatchQueue.main.async { MeetingController.shared.setDictating(false) } }
            return
        }
        let micMs = ms(since: micStart)
        if let problem = recorder.lastStartProblem { log("microphone: \(problem)"); recorder.lastStartProblem = nil }
        session.timing.micMs = micMs
        if let pid = session.target?.processIdentifier { session.timing.accessibilityWasOff = !AccessibilityModes.isHeld(pid: pid) }
        if let last = ListenSession.lastDelivered { session.timing.gapSeconds = Int(Date().timeIntervalSince(last)) }
        ListenSession.current = session
        ListenSession.nextPreview = .distantPast
        session.privateField = Privacy.isPrivate(app: session.target)
        // Have the app build its accessibility tree while you speak, so the paste can be checked.
        if inApp, !session.privateField {
            let target = session.target
            DispatchQueue.global(qos: .userInitiated).async { Inserter.wake(target) }
            // Keep it on for as long as you talk: a 30 s dictation outlasts the 25 s switch-off and found the tree off
            // at paste time (3 of 18 on Nov 12, all over 25 s).
            Task { @MainActor [weak session] in
                while true {
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard let session, session.state.phase == .recording, ListenSession.current === session else { return }
                    DispatchQueue.global(qos: .userInitiated).async { Inserter.wake(target) }
                }
            }
        }
        NSSound(named: "Tink")?.play()
        setStatus("Listening...", recording: true)
        log("recording... [\(session.target?.bundleIdentifier ?? "?")] mic \(micMs) ms, late \(late.map { "\(Int($0 * 1000)) ms" } ?? "?")")
        // Names on screen for this dictation, gathered and turned into a vocabulary while you speak (never waited for).
        if inApp, !session.privateField { startContext(for: session) }
        guard inApp, Pill.enabled else { return }
        Pill.shared.listen(app: session.target, privateField: session.privateField, professional: session.style == .professional,
                           field: Inserter.focusedFieldFrame(in: session.target), level: { recorder.level })
        session.previewTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak session] _ in
            Task { @MainActor in
                guard let session, session.isCurrentRecording, !ListenSession.previewBusy, !ListenSession.warming, recorder.isRecording,
                      Date() >= ListenSession.nextPreview else { return }
                // A busy Mac or a password field gets no live words (BusyMac), but the speech model still needs to stay awake: without the
                // previews it slept mid-dictation, and long dictations waited on it (Dec 7-10: p90 0.5 s to 1.7 s).
                // A warm-up is half a second of near-silence, at most once every 4 s.
                guard BusyMac.allowsPreview(load: loadAverage(), privateField: session.privateField) else {
                    ListenSession.previewBusy = true
                    await transcriber.warmUp()
                    ListenSession.previewBusy = false
                    return
                }
                let all = recorder.snapshot()
                guard Double(all.count) / Recorder.sampleRate >= 0.5 else { return }
                let window = Int(Recorder.sampleRate * 12)
                let trimmed = all.count > window
                let snap = trimmed ? Array(all.suffix(window)) : all
                ListenSession.previewBusy = true
                let previewStart = Date()
                var words = (try? await transcriber.transcribe(snap)) ?? ""
                // On a slow or busy Mac the preview backs off (three times its own last run, never under the 0.8 s
                // tick), so the final transcription gets the machine. On a fast Mac nothing changes.
                ListenSession.nextPreview = previewStart.addingTimeInterval(max(0.8, 3 * Date().timeIntervalSince(previewStart)))
                if trimmed, let cut = words.firstIndex(of: " ") { words = "…" + words[words.index(after: cut)...] }
                ListenSession.previewBusy = false
                if session.isCurrentRecording, recorder.isRecording, !words.isEmpty { Pill.shared.words(words) }
            }
        }
    }, onUp: {
        guard let session = ListenSession.current, session.state.finish() else { return }
        recorder.willStop()  // a press before this recording is collected gets one of its own
        if inApp { DispatchQueue.main.async { MeetingController.shared.setDictating(false) } }
        session.stopPreview()
        let keyUp = Date(), keyUpHost = mach_absolute_time()
        session.timing.load = loadAverage()
        session.timing.previewRunning = ListenSession.previewBusy
        Task { @MainActor in
        let (samples, tailMs, behindMs) = await recorder.stopAfterTail(keyUp: keyUpHost)
        session.timing.tailMs = tailMs
        session.timing.micBehindMs = behindMs
        if let behindMs, behindMs >= 50 { log("the microphone's audio was \(behindMs) ms behind at key-up: waited for it") }
        if tailMs > 0 { log("kept listening \(tailMs) ms after the key: a word was still being said") }
        // Shadow test (Dec 11): 0.3 s more of what the warm microphone hears after the key, transcribed after the paste.
        let afterRelease: Task<[Float]?, Never>? = inApp ? Task { await recorder.afterStop(seconds: 0.3) } : nil
        let app = session.target
        let heldFor = keyUp.timeIntervalSince(session.pressedAt), audioFor = Double(samples.count) / Recorder.sampleRate
        if inApp, deadMic.press(heldSeconds: heldFor, audioSeconds: audioFor, lastRestart: UserDefaults.standard.object(forKey: "deadMicRestart") as? Date) {
            session.reset()
            log("no audio at all on two presses in a row: restarting Larynx to reconnect the microphone")
            Pill.shared.message("Reconnecting the microphone…", symbol: "arrow.clockwise", tint: .systemOrange, seconds: 3)
            UserDefaults.standard.set(Date(), forKey: "deadMicRestart")
            restartLarynx()
            return
        }
        guard audioFor >= 0.3 else {
            let held = heldFor
            session.reset()
            if held >= 1.0 {
                // Held for a second or more and almost no audio came in: the microphone, not a tap.
                log(String(format: "no sound from the microphone: key held %.1f s, %.2f s of audio", held, Double(samples.count) / Recorder.sampleRate))
                setStatus("No sound from the microphone")
                Pill.shared.message("No sound from the microphone. Check it in Settings", symbol: "mic.slash", tint: .systemOrange, seconds: 3)
            } else {
                log(String(format: "a tap (%.2f s), not dictation", held))
                setStatus("Ready"); Pill.shared.hide()
            }
            return
        }
        let mode = CleanupMode.forApp(bundleID: app?.bundleIdentifier)
        // Written to disk alongside transcription, not before it: the save takes tens of milliseconds (now and then
        // a second on a busy disk), and once it's done a crash can't lose the words. Only a crash in those first
        // tens of milliseconds after key-up could, on top of the recording itself, which is only ever in memory.
        let bundleID = app?.bundleIdentifier, privateField = session.privateField
        let saving = Task.detached(priority: .userInitiated) {
            History.shared.begin(samples: samples, app: bundleID, mode: mode, privateField: privateField)
        }
        session.timing.waitMs = ms(since: keyUp)
        // Transcription starts before the sound and the pill: on a busy Mac those held the main thread, and the words
        // with it, for 0.15 s in one dictation of ten and now and then for seconds (Dec 24).
        let screen = session.contextTerms, style = session.style
        let words = Task.detached(priority: .userInitiated) {
            try await finish(samples, clean: wantsClean, mode: mode, style: style, screenTerms: screen ?? [])
        }
        NSSound(named: "Pop")?.play()
        setStatus("Transcribing...")
        Pill.shared.transcribing()
        Task {
            defer { session.reset() }
            do {
                var result = try await words.value
                let finished = Date()
                session.timing.asrMs = result.asrMs
                session.timing.cleanMs = result.totalMs - result.asrMs
                let text = result.text
                guard !text.isEmpty else {
                    History.shared.discard(await saving.value)
                    if session.shouldPresent { Pill.shared.message("Didn't catch that", symbol: "ear", seconds: 1.2); setStatus("Heard nothing") }
                    log("heard nothing in \(result.audioSeconds) s of audio (mic muted, or Microphone permission missing?)")
                    return
                }
                guard session.state.deliver() else { return }
                // "Scratch that" on its own, soon after a dictation into the same app: undo that dictation instead.
                if Undo.isCommand(text), let last = Undo.last, last.matches(app) {
                    History.shared.discard(await saving.value)
                    Undo.perform(last)
                    if session.shouldPresent { Pill.shared.message("Undid the last dictation", symbol: "arrow.uturn.backward", seconds: 1.5); setStatus("Ready") }
                    return
                }
                let terms = Set(vocabularyCache.terms)
                let deliverStart = Date()
                Inserter.lastPasteSent = nil
                let delivery = await Inserter.deliver(text, to: app, privateField: session.privateField, keepsCapital: { terms.contains($0) })
                session.timing.deliverMs = ms(since: deliverStart)
                if let sent = Inserter.lastPasteSent { session.timing.keyUpToPasteMs = Int(sent.timeIntervalSince(keyUp) * 1000) }
                session.timing.reason = delivery.reason
                ListenSession.lastDelivered = Date()
                if let paste = session.timing.keyUpToPasteMs, paste > 1000 {
                    // Where a slow paste's time went, to fix the right thing (Nov 28: up to 9 s on a busy Mac).
                    let parts = Inserter.lastSteps.filter { $0.1 >= 20 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
                    log("slow paste, \(paste) ms after the key: speech and cleanup done at \(Int(finished.timeIntervalSince(keyUp) * 1000)) ms, "
                        + "delivery began at \(Int(deliverStart.timeIntervalSince(keyUp) * 1000)) ms\(parts.isEmpty ? "" : "; before the paste: " + parts)")
                }
                // Say how it went now, not after the save below: on a Mac short of memory the save can take seconds,
                // and the pill sat on "Transcribing" (or the "Copied" notice came) that long after the words were in.
                let copiedWhy: String? = { if case .copied(let why) = delivery { return why } else { return nil } }()
                if session.shouldPresent, Inserter.isTrusted, !(delivery.reason ?? "").contains("-25211") {
                    if copiedWhy != nil {
                        NSSound(named: "Funk")?.play(); setStatus("Copied, press ⌘V")
                        let wait = Int(Inserter.concealedSeconds)
                        Pill.shared.message(session.privateField || Inserter.secureInputActive ? "Copied for \(wait) s: press ⌘V to paste" : "Copied: press ⌘V to paste",
                                            symbol: "doc.on.clipboard", tint: .systemOrange, seconds: 2.5)
                    } else {
                        Pill.shared.hide()
                        setStatus(delivery.isInserted ? "Ready" : "Ready (also on the clipboard)")
                    }
                }
                // The save to History finishes after the paste, not before it: on a Mac short of memory the disk is
                // busy moving memory, and the paste used to wait for the save (Nov 28).
                let saveWait = Date()
                let pending = await saving.value
                if ms(since: saveWait) > 100 { log("the save to History finished \(ms(since: saveWait)) ms after the words were delivered") }
                await addContextShadow(&result, screen: screen)
                if !privateField { await addRestartShadow(&result) }
                if !privateField { await addTailShadow(&result, samples: samples, extra: await afterRelease?.value) }
                // Off the main thread: encoding the kept audio and writing the row take 15-50 ms, and the talk key is
                // heard on the main thread.
                let (finalResult, label, timing) = (result, delivery.label, session.timing)
                let flags: [String] = session.style == .professional ? ["professional"] : []
                let saved = await Task.detached(priority: .utility) {
                    History.shared.complete(pending, transcript: finalResult, delivery: label, flags: flags, timing: timing)
                }.value
                if delivery.isInserted { Undo.last = Undo.Entry(id: saved?.id, pid: app?.processIdentifier, time: Date()) }
                if let doubtful = result.doubtful { log("not sure about: \(doubtful.count) word\(doubtful.count == 1 ? "" : "s")") }
                MenuController.shared.remember(text)
                // Said it again with a word fixed? Learn the fix (never from password fields or snippets).
                let learned = session.privateField || result.snippet != nil ? { Relearn.reset(); return [] }()
                    : Relearn.check(text, app: app?.bundleIdentifier)
                // A repeat with a word fixed: the new words are what the previous dictation should have said.
                if !learned.isEmpty, let saved, let previous = History.shared.recent(limit: 2).first(where: { $0.id != saved.id }),
                   Golden.isWordFix(previous.text, text) {
                    History.shared.recordCorrection(id: previous.id, text: text, source: "repeat")
                }
                // macOS took away Larynx's Accessibility access (an update, or a reset): every paste goes blind until
                // it is added back, so say so plainly instead of a quiet "copied" each time.
                let accessLost = !Inserter.isTrusted || (delivery.reason ?? "").contains("-25211")
                if accessLost {
                    log("Accessibility access is off: the words were left on the clipboard")
                    if session.shouldPresent {
                        setStatus("Accessibility is off: add Larynx again in System Settings")
                        Pill.shared.message("Accessibility is off for Larynx. Your words are on the clipboard", symbol: "exclamationmark.triangle", tint: .systemRed, seconds: 4)
                    }
                } else if let why = copiedWhy {
                    // Nowhere to type: said above where the user is looking; the words stay on the clipboard.
                    log("copied: \(why)")
                } else {
                    if delivery.isInserted { watchForFixes(text, in: app, id: saved?.id) }
                    if !learned.isEmpty {
                        log("learned from a repeat: " + Relearn.describe(learned))
                        Task { await reloadVocabulary() }
                        if session.shouldPresent { Pill.shared.message("Learned " + Relearn.describe(learned), symbol: "sparkles", seconds: 2.5) }
                    } else if let doubtful = result.doubtful, session.shouldPresent, !session.privateField,
                              Settings.shared.string(.doubtHint) != "off" {
                        // The model was unsure of a word: say which, so a glance catches it before sending.
                        Pill.shared.message("Not sure about " + doubtful.prefix(2).map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", "),
                                            symbol: "questionmark.circle", tint: .systemYellow, seconds: 2)
                    }
                }
                logTranscript("\(result.totalMs) ms [\(mode.rawValue) \(app?.bundleIdentifier ?? "?")] \(delivery.label), rewrite: \(logNote(result.rewrite)) (\(result.rewriteMs) ms), \(text.split(separator: " ").count) words, \(pending.persists ? pending.id : "not saved"); \(session.timing.summary)", text: text)
            } catch {
                // The spool keeps the audio; the next launch transcribes it again.
                let pending = await saving.value
                if session.shouldPresent { Pill.shared.hide(); setStatus("Error: \(error)") }
                log("\(error)\(pending.persists ? " (audio kept for recovery: \(pending.id))" : "")")
            }
        }
        }  // tail task
    }, onCancel: {
        if ListenSession.current?.locked == true { NSSound(named: "Bottle")?.play() }
        ListenSession.current?.reset()
        recorder.stop()
        Task { @MainActor in Pill.shared.hide() }
        setStatus("Ready")
        log("cancelled: another key was pressed (a shortcut, or Esc in hands-free)")
    }, onLock: {
        // Double-tap (or a toggle key): keep recording with no key held until the next press.
        guard let session = ListenSession.current, session.isCurrentRecording else { return }
        session.locked = true
        Pill.shared.lock()
        setStatus("Hands-free: press the key to finish, Esc to cancel", recording: true)
        log("hands-free")
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 30 * 60 * 1_000_000_000)  // a forgotten recording stops after 30 minutes
            if ListenSession.current === session, session.state.phase == .recording { activeHotkey?.finishLocked() }
        }
    })
    hotkey.doubleTapLocks = Settings.shared.string(.handsFree) != "off"
    hotkey.toggleKeys = Settings.shared.string(.toggleKeys).split(separator: ",")
        .compactMap { Hotkey.Key(rawValue: $0.trimmingCharacters(in: .whitespaces)) }
    let started = await MainActor.run { hotkey.start() }
    guard started else { setStatus("macOS refused the key listener"); log("macOS refused the key listener"); return }
    Inserter.note = { log($0) }
    hotkey.onTapRestarted = { why in log("key listener: macOS switched it off (\(why)); switched back on") }
    activeHotkey = hotkey
    setStatus("Loading speech model...")
    // A failed download or load tries again by itself (10 s, 30 s, then every 2 minutes) and says so.
    var attempt = 0
    while true {
        do { try await Loader.shared.task.value; ModelLoadFailure.shared.current = nil; break } catch {
            attempt += 1
            let wait = attempt == 1 ? 10 : attempt == 2 ? 30 : 120
            ModelLoadFailure.shared.current = (ModelSetup.plainReason(error), Date().addingTimeInterval(Double(wait)))
            log("speech model failed to load (try \(attempt)), trying again in \(wait) s: \(error)")
            setStatus("Model failed to load: trying again in \(wait) s. Check the internet connection")
            try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
            Loader.shared.retry()
        }
    }
    modelReady = true
    _ = Loader.shared.vocabulary  // starts loading in the background
    warmCleanup()
    setStatus(Inserter.isTrusted ? "Ready" : "Ready (needs Accessibility to paste)")
    var ready = "ready: hold " + keys.map(\.label).joined(separator: " or ") + ", speak, release"
    if hotkey.doubleTapLocks { ready += "; double-tap for hands-free" }
    let toggles: [String] = hotkey.toggleKeys.map(\.label)
    if !toggles.isEmpty { ready += "; " + toggles.joined(separator: " or ") + " toggles hands-free" }
    log(ready)
    let recovered = await recoverAbandoned(before: launchedAt)
    if !recovered.isEmpty {
        if ListenSession.current == nil {
            Pill.shared.message("Recovered \(recovered.count == 1 ? "a dictation" : "\(recovered.count) dictations") from before a crash: see Recent",
                                symbol: "arrow.counterclockwise", seconds: 4)
        }
    }
    History.shared.prune()
}

let launchedAt = Date()

/// Transcribes recordings a crash left in the spool and saves each as a recovered dictation.
/// A recording that fails again stays in the spool for the next launch.
func recoverAbandoned(before cutoff: Date) async -> [History.Row] {
    var rows: [History.Row] = []
    for (pending, samples) in History.shared.abandoned(olderThan: cutoff) {
        do {
            let result = try await finish(samples, clean: false, mode: pending.mode)
            guard !result.text.isEmpty else { History.shared.discard(pending); continue }
            if let row = History.shared.complete(pending, transcript: result, delivery: "recovered", flags: ["recovered"]) {
                rows.append(row)
                logTranscript("recovered dictation \(row.id) (\(row.text.split(separator: " ").count) words)", text: row.text)
            }
        } catch {
            log("could not recover \(pending.id): \(error)")
        }
    }
    return rows
}

/// Transcript text stays out of the log unless `debugText` is on.
func logTranscript(_ line: String, text: String) {
    // "said:" marks where the words start, so "Send a Report…" can always leave them out.
    log(Settings.shared.string(.debugText) == "on" ? "\(line) | said: \(text)" : line)
}

/// Rewrite notes can quote the rejected model output; keep only the decision.
func logNote(_ note: String) -> String {
    if let r = note.range(of: ": rejected") { return String(note[..<r.upperBound]) }
    return note
}

/// Watches the text field for 20 seconds after a paste and learns any word the user corrected.
/// `defaults write com.automatedworkflow.larynx learn off` turns it off.
func watchForFixes(_ pasted: String, in app: NSRunningApplication?, id: String? = nil) {
    guard Settings.shared.string(.learn) != "off" else { return }
    Task { @MainActor in
        // "edit watch:" lines count outcomes without any text (proves learning from edits fires).
        guard let field = Learner.focusedTextElement(in: app) else { log("edit watch: field not readable"); return }
        // Look every second for 20 s and keep the last version that still holds the pasted words: people fix a word
        // and hit send within seconds, and after sending the field is empty. A fix that reads the same two seconds in a
        // row is learned at once, so "Learned" shows while you're still looking at the word (not halfway through typing
        // it, and not up to 20 seconds later).
        var latest: String?
        var seen = ""
        for _ in 0..<20 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let now = Learner.text(of: field) else { break }
            if Learner.stillHolds(pasted, in: now) { latest = now } else if latest != nil { break }
            guard let latest else { continue }
            let found = Learner.fixes(pasted: pasted, now: latest).map { "\($0.heard)>\($0.fixed)" }.joined(separator: "|")
            if !found.isEmpty, found == seen { break }
            seen = found
        }
        guard let now = latest else { log("edit watch: readable, dictation not found in it"); return }
        let fixes = Learner.fixes(pasted: pasted, now: now)
        guard !fixes.isEmpty else { log("edit watch: readable, no word fixed"); return }
        log("edit watch: readable, \(fixes.count) word\(fixes.count == 1 ? "" : "s") fixed")
        // What the dictation should have said, for the golden set.
        if let id { History.shared.recordCorrection(id: id, text: Learner.applying(fixes, to: pasted), source: "edit") }
        let added = Learner.learn(fixes)
        log("learned from your fix: " + fixes.map { "\($0.heard) -> \($0.fixed)" }.joined(separator: ", "))
        guard !added.isEmpty else { return }
        Task { await reloadVocabulary() }
        if ListenSession.current == nil { Pill.shared.message("Learned: " + added.joined(separator: ", "), symbol: "sparkles", seconds: 2) }
    }
}



/// "Scratch that": undo the last dictation (⌘Z once in the app it went to) when it is said on its own within 30 s,
/// into the same app. Otherwise the words are typed like any others. Also the menu's Undo Last Dictation.
enum Undo {
    struct Entry {
        let id: String?
        let pid: pid_t?
        let time: Date
        func matches(_ app: NSRunningApplication?) -> Bool {
            Date().timeIntervalSince(time) <= Undo.window && pid != nil && app?.processIdentifier == pid
        }
    }
    static let window: TimeInterval = 30
    nonisolated(unsafe) static var last: Entry?

    static func isCommand(_ text: String) -> Bool { VoiceCommand.isUndo(text) }

    static func perform(_ entry: Entry) {
        Inserter.sendUndo()
        if let id = entry.id { History.shared.addFlag("undone", to: id) }
        last = nil
        log("undid the last dictation (scratch that)")
    }
}


/// Starts gathering screen context for `session` in the background: the field and window (`ScreenContext`), plus
/// recent dictations into the same app, turned into names and terms. Logged as counts and times only, never text.
@MainActor func startContext(for session: ListenSession) {
    let app = session.target
    Task.detached {
        let started = Date()
        let recent = History.shared.list(limit: 20)
            .filter { $0.app == app?.bundleIdentifier && Date().timeIntervalSince($0.time) < 1800 }.map(\.text)
        guard let ctx = ScreenContext.gather(app: app) else { return }
        let terms = ContextTerms.extract([String(ctx.before.suffix(600))] + recent + [ctx.windowTitle, ctx.after, ctx.visible],
                                         isEnglish: { Vocabulary.isEnglish($0) })
        let took = ms(since: started)
        await MainActor.run {
            guard session.isCurrentRecording else { log("context: \(terms.count) terms in \(took) ms: too late, not used"); return }
            session.contextTerms = terms
            log("context: \(terms.count) terms from \(ctx.elements) elements in \(took) ms")
        }
    }
}


/// Counts presses that got no audio at all (see DeadMic).
@MainActor var deadMic = DeadMic()

/// Opens a fresh copy of Larynx, then quits this one: what fixed a dead microphone connection on Dec 11.
@MainActor func restartLarynx() {
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }
}

/// The machine's 1-minute load average, recorded with each dictation (is the Mac busy when one is slow?).
func loadAverage() -> Double? {
    var loads = [Double](repeating: 0, count: 3)
    guard getloadavg(&loads, 3) > 0 else { return nil }
    return (loads[0] * 10).rounded() / 10
}

/// Larynx turns on other apps' accessibility support (Claude, Chrome, Slack...) to read their text fields. At quit,
/// including the plain kill an update uses, switch it back off rather than leave it to each app.
private var quitSignal: DispatchSourceSignal?
func switchAppsBackAtQuit() {
    NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
        AccessibilityModes.disableAll()
    }
    signal(SIGTERM, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())  // not main: a busy main thread must not block quitting
    source.setEventHandler { AccessibilityModes.disableAll(); exit(0) }
    source.resume()
    quitSignal = source
}
