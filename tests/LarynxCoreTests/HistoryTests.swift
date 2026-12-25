import AppKit
import Foundation
import SQLite3
import Testing
@testable import LarynxCore

private final class HistoryFixture {
    let folder: URL
    let suite: String
    let defaults: UserDefaults
    let settings: Settings
    let history: History
    init(_ json: String = "{}") throws {
        folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("larynx-history-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        suite = "larynx-history-tests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        settings = Settings(url: folder.appendingPathComponent("settings.json"), defaults: defaults)
        try Data(json.utf8).write(to: settings.url)
        history = History(root: folder, settings: settings)
    }
    deinit {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
    func transcript(_ text: String) -> Transcript {
        Transcript(text: text, raw: text.lowercased(), engine: "clean", mode: .ai, audioSeconds: 1.5, asrMs: 40,
                   rewriteMs: 0, totalMs: 55, rewrite: "not needed", rewritten: false,
                   steps: [Step(stage: "tidy", before: text.lowercased(), after: text, applied: true)])
    }
    var spoolFiles: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: history.spoolDir.path)) ?? []).sorted() }
}

private let tone: [Float] = (0..<16_000).map { sinf(Float($0) * 0.05) * 0.2 }

@Test func spoolExistsBeforeTranscriptionAndClearsAfterSaving() throws {
    let f = try HistoryFixture()
    let pending = f.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
    #expect(pending.persists)
    #expect(f.spoolFiles == ["\(pending.id).json", "\(pending.id).wav"])
    let row = f.history.complete(pending, transcript: f.transcript("Ship the deploy on Friday."), delivery: "inserted")
    #expect(row?.text == "Ship the deploy on Friday.")
    #expect(f.spoolFiles.isEmpty)
    let saved = f.history.recent()
    #expect(saved.count == 1)
    #expect(saved.first?.steps.first?.stage == "tidy")
    #expect(saved.first?.app == "com.example.app")
    #expect(saved.first?.audioPath == nil)  // keepAudio defaults to off
}

@Test func spooledAudioRoundTripsThroughTheWAVFile() throws {
    let f = try HistoryFixture()
    let pending = f.history.begin(samples: tone, app: nil, mode: .standard, privateField: false)
    // A single AVAudioFile read returns only part of a float WAV; every sample must come back.
    #expect((try? loadAudioFile(pending.spool!).count) == tone.count)
    let left = f.history.abandoned(olderThan: Date().addingTimeInterval(60))
    #expect(left.count == 1)
    #expect(left.first?.pending.id == pending.id)
    #expect(left.first?.samples.count == tone.count)
    #expect(abs((left.first?.samples[100] ?? 0) - tone[100]) < 1e-6)
    // A recording still in progress (newer than the cutoff) is not touched.
    #expect(f.history.abandoned(olderThan: Date().addingTimeInterval(-60)).isEmpty)
}

@Test func privateFieldsAndHistoryOffNeverTouchTheDisk() throws {
    let f = try HistoryFixture()
    let secret = f.history.begin(samples: tone, app: "com.apple.Passwords", mode: .standard, privateField: true)
    #expect(!secret.persists)
    #expect(f.history.complete(secret, transcript: f.transcript("hunter two"), delivery: "inserted") == nil)
    #expect(f.spoolFiles.isEmpty)
    let off = try HistoryFixture(#"{"history":"off"}"#)
    let pending = off.history.begin(samples: tone, app: nil, mode: .standard, privateField: false)
    #expect(!pending.persists)
    #expect(off.history.complete(pending, transcript: off.transcript("Nothing saved."), delivery: "inserted") == nil)
    #expect(!FileManager.default.fileExists(atPath: off.history.databaseURL.path))
    #expect(Privacy.builtInApps.contains("com.apple.Passwords"))
}

@Test func searchMatchesWordsAndPrefixesAndSurvivesPunctuation() throws {
    let f = try HistoryFixture()
    for text in ["Ship the deploy on Friday.", "Lunch with Priya tomorrow?", "Deploying the hotfix now."] {
        let p = f.history.begin(samples: tone, app: nil, mode: .ai, privateField: false)
        f.history.complete(p, transcript: f.transcript(text), delivery: "inserted")
    }
    #expect(Set(f.history.search("deplo").map(\.text)) == ["Ship the deploy on Friday.", "Deploying the hotfix now."])
    #expect(f.history.search("priya lunch").map(\.text) == ["Lunch with Priya tomorrow?"])
    #expect(f.history.search("\"); DROP TABLE dictations; --").isEmpty)
    #expect(f.history.recent().count == 3)
}

@Test func retentionPrunesOldTextAndKeepAudioMovesTheRecording() throws {
    let f = try HistoryFixture(#"{"historyDays":7,"keepAudio":"3"}"#)
    let old = f.history.begin(samples: tone, app: nil, mode: .ai, privateField: false, now: Date().addingTimeInterval(-10 * 86_400))
    let kept = f.history.complete(old, transcript: f.transcript("Old words."), delivery: "inserted")
    #expect(kept?.audioPath != nil)
    #expect(FileManager.default.fileExists(atPath: kept?.audioPath ?? ""))
    // Kept audio is FLAC: every sample comes back (to 16 bits), in far fewer bytes than the float WAV.
    #expect(kept?.audioPath?.hasSuffix(".flac") == true)
    let restored = try loadAudioFile(URL(fileURLWithPath: kept!.audioPath!))
    #expect(restored.count == tone.count)
    #expect(zip(restored, tone).allSatisfy { abs($0 - $1) < 0.001 })
    let bytes = (try FileManager.default.attributesOfItem(atPath: kept!.audioPath!)[.size] as? Int) ?? .max
    #expect(bytes < tone.count * 4 / 2)
    let fresh = f.history.begin(samples: tone, app: nil, mode: .ai, privateField: false)
    f.history.complete(fresh, transcript: f.transcript("New words."), delivery: "inserted")
    #expect(f.history.recent().map(\.text) == ["New words."])  // complete() prunes the 10-day-old row
    #expect(f.history.search("old").isEmpty)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-5 * 86_400)], ofItemAtPath: kept!.audioPath!)
    f.history.prune()
    #expect(!FileManager.default.fileExists(atPath: kept!.audioPath!))
}

@Test func emptyTranscriptsAreNotSaved() throws {
    let f = try HistoryFixture()
    let p = f.history.begin(samples: tone, app: nil, mode: .ai, privateField: false)
    #expect(f.history.complete(p, transcript: f.transcript(""), delivery: "inserted") == nil)
    #expect(f.spoolFiles.isEmpty)
    #expect(f.history.recent().isEmpty)
}

@Test func editWatcherKeepsTheLastVersionThatStillHoldsThePaste() {
    let pasted = "Tell Gavy to dim the lights"
    #expect(Learner.stillHolds(pasted, in: "Tell Govee to dim the lights"))
    #expect(Learner.stillHolds(pasted, in: "Hey, Tell Govee to dim the lights please"))
    #expect(!Learner.stillHolds(pasted, in: ""))  // sent
    #expect(!Learner.stillHolds(pasted, in: "Something else entirely"))
    #expect(Learner.fixes(pasted: pasted, now: "Tell Govee to dim the lights").map(\.fixed) == ["Govee"])
    // Capitalisation tidy-ups of ordinary words teach nothing; a name's spelling does.
    #expect(Learner.fixes(pasted: "You know what I mean", now: "you know what I mean").isEmpty)
    #expect(Learner.fixes(pasted: "we moved to prisma today", now: "we moved to Prisma today").map(\.fixed) == ["Prisma"])
}

@Test func builtInTermsNeverReplaceRealEnglishWords() {
    // "next" and the built-in "Nuxt" share every consonant: only a term the user chose may replace a real word.
    #expect(Transcriber.swap("next", for: "Nuxt", in: "What next?") == "What next?")
    #expect(Transcriber.swap("going", for: "Golang", in: "How are things going?") == "How are things going?")
    #expect(Transcriber.swap("next", for: "Nuxt", in: "What next?", personal: ["nuxt"]) == "What Nuxt?")
    // Made-up words the model produced still get fixed by any term.
    #expect(Transcriber.swap("Gavy", for: "Govee", in: "Ask Gavy to dim it") == "Ask Govee to dim it")
    // "macropod" is a real word (a kangaroo's family), so it takes the user's own project name to replace it.
    #expect(Transcriber.swap("macropod", for: "Macropad", in: "my macropod key") == "my macropod key")
    #expect(Transcriber.swap("macropod", for: "Macropad", in: "my macropod key", personal: ["macropad"]) == "my Macropad key")
}

@Test func correctionsAndTheGoldenSetStayPrivateAndFollowTheirDictation() throws {
    let f = try HistoryFixture(#"{"keepAudio": "30"}"#)
    let pending = f.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
    let row = try #require(f.history.complete(pending, transcript: f.transcript("Book the Compaq room for Friday."), delivery: "inserted"))
    f.history.recordCorrection(id: row.id, text: "Book the compact room for Friday.", source: "edit")
    f.history.recordCorrection(id: "no-such-dictation", text: "ignored", source: "edit")
    #expect(f.history.corrections().count == 1)
    #expect(f.history.corrections()[row.id]?.text == "Book the compact room for Friday.")

    let clip = try Golden.add(row, text: "Book the compact room for Friday.", source: "edit", root: f.folder)
    #expect(FileManager.default.fileExists(atPath: clip.audio))
    #expect(clip.audio.hasPrefix(Golden.directory(root: f.folder).path))
    let mode = try FileManager.default.attributesOfItem(atPath: clip.audio)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    #expect(Golden.load(root: f.folder).map(\.id) == [row.id])
    #expect(throws: (any Error).self) { try Golden.add(row, text: "  ", source: "user", root: f.folder) }
    #expect(try Golden.remove(id: row.id, root: f.folder))
    #expect(Golden.load(root: f.folder).isEmpty && !FileManager.default.fileExists(atPath: clip.audio))

    // A correction goes when its dictation does.
    f.history.prune(now: Date().addingTimeInterval(40 * 86_400))
    #expect(f.history.corrections().isEmpty)
}

@Test func goldenNamesAndWordFixes() {
    #expect(Golden.names(in: "Ask Priya about Opus. Then I'll ping Claude, okay?") == ["Priya", "Opus", "Claude"])
    #expect(Golden.isWordFix("Can we book the Compaq room before the Robus meeting?", "Can we book the compact room before the Rome bus meeting?"))
    #expect(Golden.isWordFix("Send it to Mike tomorrow morning.", "Send it to Mike tomorrow evening."))
    #expect(!Golden.isWordFix("Send it to Mike tomorrow.", "Send it to Mike tomorrow."))
    #expect(!Golden.isWordFix("Send it to Mike tomorrow.", "Actually, let's wait until next week to decide."))
}

@Test func pastesAreMarkedTransientForClipboardManagers() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    Inserter.writeTransient("Ship it on Friday.", to: board)
    #expect(board.string(forType: .string) == "Ship it on Friday.")
    for type in Inserter.transientTypes { #expect(board.types?.contains(type) == true) }
}

/// A dictation into a password field that could not be pasted: concealed and transient for clipboard managers, and
/// gone from the clipboard after a while unless something else was copied since.
@Test func aPrivateCopyIsConcealedAndClearedLater() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    let written = Inserter.copyOnly("blue lantern forty", concealed: true, to: board)
    #expect(board.string(forType: .string) == "blue lantern forty")
    for type in Inserter.concealedTypes { #expect(board.types?.contains(type) == true, "\(type.rawValue)") }
    Inserter.clearIfUnchanged(board, since: written)
    #expect(board.string(forType: .string) == nil)
}

@Test func theClearLeavesWhateverWasCopiedSince() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    let written = Inserter.copyOnly("blue lantern forty", concealed: true, to: board)
    board.clearContents(); board.setString("the shopping list", forType: .string)
    Inserter.clearIfUnchanged(board, since: written)
    #expect(board.string(forType: .string) == "the shopping list")
}

@Test func anOrdinaryCopyStaysPlain() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    Inserter.copyOnly("Ship it on Friday.", to: board)
    #expect(board.string(forType: .string) == "Ship it on Friday.")
    for type in Inserter.concealedTypes { #expect(board.types?.contains(type) != true) }
}

/// The History window lists thousands of dictations and shows neither the steps nor the timing of any.
@Test func theHistoryListIsTheSameWithoutTheStepsAndTiming() throws {
    let f = try HistoryFixture()
    for text in ["Book the table.", "Send the deck."] {
        let pending = f.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
        f.history.complete(pending, transcript: f.transcript(text), delivery: "inserted", timing: History.Timing(asrMs: 80))
    }
    let full = f.history.recent(), list = f.history.list(limit: 10)
    #expect(full.allSatisfy { $0.timing != nil })
    #expect(list.map(\.id) == full.map(\.id) && list.map(\.text) == full.map(\.text) && list.map(\.audioPath) == full.map(\.audioPath))
    #expect(list.allSatisfy { $0.timing == nil && $0.steps.isEmpty })
    #expect(f.history.list(limit: 1).count == 1)
}

@Test func undoneDictationsAreFlaggedOnce() throws {
    let f = try HistoryFixture()
    let pending = f.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
    let row = try #require(f.history.complete(pending, transcript: f.transcript("Send the deck."), delivery: "inserted"))
    f.history.addFlag("undone", to: row.id)
    f.history.addFlag("undone", to: row.id)
    #expect(f.history.recent(limit: 1).first?.flags == ["undone"])
}

@Test func timingIsKeptWithTheDictationAndOldDatabasesGainTheColumn() throws {
    // A database from before the timing column (user_version 1) opens, gains the column and keeps its rows.
    let f = try HistoryFixture()
    var db: OpaquePointer?
    #expect(sqlite3_open(f.history.databaseURL.path, &db) == SQLITE_OK)
    let old = """
        CREATE TABLE dictations (id TEXT PRIMARY KEY, time REAL NOT NULL, app TEXT, mode TEXT, engine TEXT, raw TEXT,
            text TEXT, steps TEXT, audioSeconds REAL, totalMs INTEGER, delivery TEXT, audioPath TEXT, flags TEXT);
        INSERT INTO dictations VALUES ('old-1', \(Date().timeIntervalSince1970 - 10), 'com.example.app', 'ai', 'clean',
            'move the call to noon', 'Move the call to noon.', '[]', 1.2, 60, 'inserted', NULL, '');
        PRAGMA user_version = 1;
        """
    #expect(sqlite3_exec(db, old, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)

    let pending = f.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
    let timing = History.Timing(micMs: 0, tailMs: 120, waitMs: 130, asrMs: 80, cleanMs: 9, keyUpToPasteMs: 225,
                                deliverMs: 640, gapSeconds: 31, load: 2.1, accessibilityWasOff: true,
                                reason: "no-focused-element", previewRunning: false)
    f.history.complete(pending, transcript: f.transcript("Book the table for four."), delivery: "pasted+copied", timing: timing)
    let rows = f.history.recent()
    #expect(rows.count == 2)
    #expect(rows.first { $0.id == pending.id }?.timing == timing)
    #expect(rows.first { $0.id == "old-1" }?.timing == nil)
    #expect(timing.summary == "mic 0 tail 120 wait 130 asr 80 clean 9 paste 225 deliver 640 gap 31 s load 2.1 (ax was off) reason no-focused-element")
}

@Test func theRandomGoldenSampleSpreadsOverLengthsAndSkipsWhatItShould() {
    func row(_ id: String, _ seconds: Double, app: String? = "com.example.notes", audio: String? = "/clips/x.flac") -> History.Row {
        History.Row(id: id, time: Date(), app: app, mode: "standard", engine: "ultra", raw: "", text: "",
                    steps: [], audioSeconds: seconds, totalMs: 0, delivery: "inserted", audioPath: audio, flags: [])
    }
    var rows = (0..<10).map { row("s\($0)", 2) } + (0..<10).map { row("m\($0)", 9) } + (0..<2).map { row("l\($0)", 30) }
    rows += [row("private", 9, app: "com.1password.1password"), row("noaudio", 9, audio: nil), row("tiny", 0.3),
             row("have", 9), row("gone", 9, audio: "/clips/deleted.flac")]
    let pick = { Golden.sample(rows, n: 9, skip: ["have"], privateApps: Privacy.builtInApps, seed: 7,
                               hasAudio: { $0 != "/clips/deleted.flac" }) }
    let ids = pick().map(\.id)
    #expect(ids.count == 9)
    #expect(Set(ids).count == 9)
    #expect(ids == pick().map(\.id))  // the same seed, the same pick
    #expect(!ids.contains { ["private", "noaudio", "tiny", "have", "gone"].contains($0) })
    // Both long clips taken; the short and medium bands share the rest.
    #expect(ids.filter { $0.hasPrefix("l") }.count == 2)
    #expect(abs(ids.filter { $0.hasPrefix("s") }.count - ids.filter { $0.hasPrefix("m") }.count) <= 1)
    #expect(Golden.band(4.9) == "short" && Golden.band(15) == "medium" && Golden.band(15.1) == "long")
}

@Test func engineAgreementProposesALabelOnlyWhenTheWordsMatch() {
    let typed = "Move the stand-up to Thursday, please."
    let same = ["ultra": "move the stand up to thursday please", "clean": "Move the stand-up to Thursday, please."]
    #expect(Golden.agreed(heard: same, typed: typed) == typed)
    // Typed text was cleaned into other words: the engines' own words are proposed instead.
    #expect(Golden.agreed(heard: same, typed: "Move the standup to Thursday.") == "Move the stand-up to Thursday, please.")
    #expect(Golden.agreed(heard: ["ultra": "move the stand up to thursday", "clean": "move the stand up to tuesday"], typed: typed) == nil)
    #expect(Golden.agreed(heard: ["ultra": typed], typed: typed) == nil)  // one engine is not agreement
    #expect(Golden.agreed(heard: ["ultra": "", "clean": ""], typed: "") == nil)
}

@Test func pendingClipsRoundTripPrivately() throws {
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("larynx-pending-\(UUID())")
    defer { try? FileManager.default.removeItem(at: folder) }
    var item = Golden.Pending(id: "a", audio: "/clips/a.flac", audioSeconds: 3.2, band: "short")
    item.heard = ["ultra": "water the plants", "clean": "water the plants"]
    item.agreed = "Water the plants."
    try Golden.savePending([item], root: folder)
    #expect(Golden.loadPending(root: folder) == [item])
    let mode = try FileManager.default.attributesOfItem(atPath: Golden.pendingFile(root: folder).path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
}

@Test func labelProposalsTakeTheMajorityAndShowOnlyWhereEnginesDiffer() {
    let typed = "Send the draft to Priya tonight."
    let heard = ["a": "send the draft to priya tonight", "b": "send the draft to priya tonight", "c": "Send the draft to Priya tonight.",
                 "d": "send the graph to priya tonight", "e": "send draft to maria tonight"]
    #expect(Golden.proposal(heard: heard, typed: typed) == (typed, 3))
    #expect(Golden.proposal(heard: ["a": "one two", "b": "one too", "c": "won two", "d": "one to"], typed: typed) == (typed, 0))
    #expect(Golden.proposal(heard: ["a": "water the plants", "b": "water the plants"], typed: "Water the plants.") == ("Water the plants.", 2))
    let d = Golden.differences(typed, heard["e"]!)
    #expect(d.map(\.base) == ["the", "priya"] && d.map(\.other) == ["", "maria"])
    #expect(Golden.differences(typed, heard["d"]!).map { "\($0.base)>\($0.other)" } == ["draft>graph"])
    #expect(Golden.differences(typed, "send the draft to priya tonight").isEmpty)
    #expect(Golden.differences("a b", "a b c").map(\.other) == ["c"])
}

@Test func aFixInTheHistoryWindowIsSavedJoinsTheGoldenSetAndTeachesTheWord() throws {
    let f = try HistoryFixture(#"{"keepAudio": "30"}"#)
    let words = BundledWordList.shared
    let pending = f.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
    let row = try #require(f.history.complete(pending, transcript: f.transcript("Ask Zorvex to start the build."), delivery: "inserted"))

    // An invented word fixed to a name: saved, in the golden set with the fixed text, and a dictionary lesson.
    let out = HistoryFix.apply(row, fixed: "Ask Zorbax to start the build. ", history: f.history, words: words)
    #expect(out.saved && out.addedToGolden)
    #expect(out.lessons == [.dictionary(heard: "Zorvex", meant: "Zorbax"), .vocabulary("Zorbax")])
    #expect(f.history.corrections()[row.id]?.text == "Ask Zorbax to start the build.")
    #expect(f.history.corrections()[row.id]?.source == "fix")
    let clip = try #require(Golden.load(root: f.folder).first)
    #expect(clip.text == "Ask Zorbax to start the build." && clip.source == "user")

    // Unchanged or empty: nothing is written.
    #expect(!HistoryFix.apply(row, fixed: " Ask Zorvex to start the build. ", history: f.history, words: words).saved)
    #expect(!HistoryFix.apply(row, fixed: "  ", history: f.history, words: words).saved)

    // Two real words that sound alike are only a suggestion; a rewrite teaches nothing but is still saved.
    #expect(HistoryFix.changes(typed: "We sent the report on Friday.", fixed: "We send the report on Friday.")
            == [Corrections.Change(heard: "sent", meant: "send")])
    #expect(Corrections.lessons(HistoryFix.changes(typed: "We sent the report on Friday.", fixed: "We send the report on Friday."), words: words)
            == [.suggestion(heard: "sent", meant: "send")])
    let rewrite = HistoryFix.apply(row, fixed: "Tell the other team to begin whenever they like.", history: f.history, words: words)
    #expect(rewrite.saved && rewrite.lessons.isEmpty)

    // A fix is deliberate, so a one- or two-word dictation counts (a repeat that short does not).
    #expect(Corrections.changes(previous: "Thanks Zorvex.", current: "Thanks Zorbax.").isEmpty)
    #expect(HistoryFix.changes(typed: "Thanks Zorvex.", fixed: "Thanks Zorbax.") == [Corrections.Change(heard: "Zorvex", meant: "Zorbax")])
    #expect(HistoryFix.changes(typed: "Thanks Zorvex.", fixed: "Cheers Zorbax.").isEmpty)
    #expect(HistoryFix.changes(typed: "Thanks.", fixed: "Thanks a lot.").isEmpty)

    // No recording kept: the fix is still saved, just not added to the golden set.
    let g = try HistoryFixture()
    let p2 = g.history.begin(samples: tone, app: "com.example.app", mode: .ai, privateField: false)
    let row2 = try #require(g.history.complete(p2, transcript: g.transcript("Ask Zorvex to start the build."), delivery: "inserted"))
    let out2 = HistoryFix.apply(row2, fixed: "Ask Zorbax to start the build.", history: g.history, words: words)
    #expect(out2.saved && !out2.addedToGolden && Golden.load(root: g.folder).isEmpty)
}

@Test func theSetupWindowKnowsWhetherTheModelIsDownloadingPreparingOrReady() throws {
    let mb: Int64 = 1_048_576
    // Downloading: a fraction, megabytes, and a time once the speed is known.
    #expect(ModelSetup.state(loaded: false, bytes: 150 * mb, expected: 600 * mb, bytesPerSecond: 5 * Double(mb))
            == .downloading(fraction: 0.25, megabytes: 150, of: 600, secondsLeft: 90))
    #expect(ModelSetup.state(loaded: false, bytes: 0, expected: 600 * mb, bytesPerSecond: nil)
            == .downloading(fraction: 0, megabytes: 0, of: 600, secondsLeft: nil))
    // All but the last few percent on disk and not loaded yet: macOS is preparing it.
    #expect(ModelSetup.state(loaded: false, bytes: 590 * mb, expected: 600 * mb, bytesPerSecond: 0) == .preparing)
    #expect(ModelSetup.state(loaded: false, bytes: 700 * mb, expected: 600 * mb, bytesPerSecond: nil) == .preparing)
    // A failed try says so until the next one starts; then the download shows again. Loaded still wins.
    let now = Date()
    #expect(ModelSetup.state(loaded: false, bytes: 150 * mb, expected: 600 * mb, bytesPerSecond: nil,
                             failure: ("No internet", now.addingTimeInterval(29.5)), now: now) == .failed(reason: "No internet", retryIn: 30))
    #expect(ModelSetup.state(loaded: false, bytes: 150 * mb, expected: 600 * mb, bytesPerSecond: nil,
                             failure: ("No internet", now.addingTimeInterval(-1)), now: now)
            == .downloading(fraction: 0.25, megabytes: 150, of: 600, secondsLeft: nil))
    #expect(ModelSetup.state(loaded: true, bytes: 0, expected: 600 * mb, bytesPerSecond: nil, failure: ("x", now.addingTimeInterval(60)), now: now) == .ready)
    #expect(ModelSetup.plainReason(URLError(.notConnectedToInternet)) == "This Mac isn't connected to the internet")
    #expect(ModelSetup.plainReason(CocoaError(.fileWriteOutOfSpace)).hasPrefix("There isn't enough free disk space"))
    // Loaded wins, whatever the folder says.
    #expect(ModelSetup.state(loaded: true, bytes: 0, expected: 600 * mb, bytesPerSecond: nil) == .ready)
    #expect(ModelSetup.timeLeft(8) == "about 10 s" && ModelSetup.timeLeft(41) == "about 50 s")
    #expect(ModelSetup.timeLeft(90) == "about 2 min" && ModelSetup.timeLeft(140) == "about 3 min")

    // The folder's size counts every file under it, and a missing folder is 0.
    let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("larynx-model-\(UUID())")
    #expect(ModelSetup.folderBytes(folder) == 0)
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("a.mlmodelc"), withIntermediateDirectories: true)
    try Data(count: 300_000).write(to: folder.appendingPathComponent("a.mlmodelc/weights.bin"))
    try Data(count: 100_000).write(to: folder.appendingPathComponent("vocab.json"))
    #expect(ModelSetup.folderBytes(folder) >= 400_000)
    try FileManager.default.removeItem(at: folder)
    for e in Engine.allCases { #expect(ModelSetup.expectedBytes(e) > 400 * mb) }
}

@Test func theProfessionalStyleIsAValidSettingWithSafeDefaults() throws {
    let f = try HistoryFixture()
    #expect(f.settings.string(.style) == "casual")
    #expect(f.settings.string(.professionalKey) == "none")
    #expect(f.settings.string(.professionalSwearing) == "remove")
    try f.settings.set("professional", for: .style)
    try f.settings.set("rightCommand", for: .professionalKey)
    #expect(f.settings.string(.style) == "professional" && f.settings.string(.professionalKey) == "rightCommand")
    #expect(throws: (any Error).self) { try f.settings.set("formal", for: .style) }
    #expect(throws: (any Error).self) { try f.settings.set("capsLock", for: .professionalKey) }
}

@Test func learningNeverRewritesWordsYouUseOnPurpose() {
    let dictionary = ["clawed": "Claude", "gavy": "Govee"]
    let terms: Set<String> = ["claude", "govee", "prisma"]
    // One "Google Claude" fixed to "Google Cloud" must not turn every later "Claude" into "Cloud".
    #expect(!Learner.mayLearn(heard: "Claude", written: "Cloud", dictionary: dictionary, terms: terms))
    #expect(!Learner.mayLearn(heard: "claude", written: "Cloud", dictionary: [:], terms: ["claude"]))
    // The opposite entry already exists: the two would undo each other.
    #expect(!Learner.mayLearn(heard: "Govee", written: "Gavy", dictionary: ["gavy": "Govee"], terms: []))
    // An edit read while still being typed.
    #expect(!Learner.mayLearn(heard: "Henderson", written: "Hend", dictionary: [:], terms: []))
    // A made-up word the speech model produced still becomes the fix.
    #expect(Learner.mayLearn(heard: "Logus", written: "Locust", dictionary: dictionary, terms: terms))
    #expect(Learner.mayLearn(heard: "google claude", written: "Google Cloud", dictionary: dictionary, terms: terms))
}

/// The spool holds a dictation's audio before it is transcribed: only its owner may read the folder.
@Test func theSpoolFolderIsOwnerOnly() throws {
    let f = try HistoryFixture()
    #expect(f.history.begin(samples: tone, app: nil, mode: .ai, privateField: false).persists)
    let mode = try FileManager.default.attributesOfItem(atPath: f.history.spoolDir.path)[.posixPermissions] as? NSNumber
    #expect(mode?.int16Value == 0o700)
}
