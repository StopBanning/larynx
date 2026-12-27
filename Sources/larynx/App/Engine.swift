import AppKit
import AVFoundation
import Foundation
import LarynxCore
import LarynxText

// MARK: - Engine

let transcriber = Transcriber()
let recorder = Recorder()
nonisolated(unsafe) var activeHotkey: Hotkey?
let engine: Engine = option("--engine").flatMap(Engine.init(rawValue:))
    ?? Engine(rawValue: Settings.shared.string(.engine)) ?? .ultra
/// Loads the speech model on first use only, so text-only commands never touch it.
final class Loader: @unchecked Sendable {
    static let shared = Loader()
    lazy var task: Task<Void, Error> = Task { try await transcriber.load(modelsDir: modelsDir, engine: engine) }
    /// After a failed load: a fresh attempt.
    func retry() { task = Task { try await transcriber.load(modelsDir: modelsDir, engine: engine) } }
    /// Your vocabulary (project names, dictionary, vocabulary.txt). Loads after the speech model; the app doesn't wait for it.
    lazy var vocabulary: Task<Void, Never> = Task { await reloadVocabulary() }
}

/// The last failed model load and when the next try starts, for the setup window; nil once a load succeeds.
final class ModelLoadFailure: @unchecked Sendable {
    static let shared = ModelLoadFailure()
    private let lock = NSLock()
    private var stored: (reason: String, retryAt: Date)?
    var current: (reason: String, retryAt: Date)? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

/// `--vocab off` or `defaults write com.automatedworkflow.larynx vocabulary off` turns vocabulary boosting off.
var vocabularyEnabled: Bool { (option("--vocab") ?? Settings.shared.string(.vocabulary)) != "off" }

/// Vocabulary names to write with their own spelling ("prisma" -> "Prisma"); filled when the vocabulary loads.
final class VocabularyCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    var terms: [String] {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
let vocabularyCache = VocabularyCache()

func reloadVocabulary() async {
    do {
        try await Loader.shared.task.value
        let started = Date()
        let terms = vocabularyEnabled ? Vocabulary.terms() : []
        vocabularyCache.terms = Vocabulary.caseTerms(terms)
        try await transcriber.loadVocabulary(terms, personal: vocabularyEnabled ? Vocabulary.personalTerms() : [], modelsDir: modelsDir)
        if !terms.isEmpty { log("vocabulary: \(await transcriber.vocabularySize) words in \(ms(since: started)) ms") }
    } catch {
        log("vocabulary failed to load: \(error)")
    }
}

/// The other speech model, used only when the main one hears nothing in a clip that clearly has speech in it.
let fallbackTranscriber = Transcriber()
final class FallbackLoader: @unchecked Sendable {
    static let shared = FallbackLoader()
    lazy var task: Task<Void, Error> = Task { try await fallbackTranscriber.load(modelsDir: modelsDir, engine: engine.other) }
}

/// Retries an empty transcript with the other model when the clip is long and loud enough to be speech
/// and that model is already downloaded. `LARYNX_FORCE_FALLBACK=1` treats every first pass as empty, for testing.
func transcribeWithFallback(_ samples: [Float]) async throws -> (heard: Heard, engine: String) {
    let forced = ProcessInfo.processInfo.environment["LARYNX_FORCE_FALLBACK"] == "1"
    let first = forced ? Heard(text: "", confidence: 1, words: []) : try await transcriber.transcribeDetailed(samples)
    guard first.text.isEmpty else { return (first, engine.rawValue) }
    let seconds = Double(samples.count) / Recorder.sampleRate, level = Recorder.rms(samples)
    guard seconds >= 0.5, level >= 0.01 || forced, engine.other.isDownloaded(in: modelsDir) else { return (first, engine.rawValue) }
    try await FallbackLoader.shared.task.value
    let second = try await fallbackTranscriber.transcribeDetailed(samples)
    logTranscript("fallback engine: \(engine.other.rawValue) (\(String(format: "%.1f", seconds)) s, rms \(String(format: "%.3f", level))): \(second.text.isEmpty ? "also empty" : "heard \(second.text.split(separator: " ").count) words")", text: second.text)
    return (second, engine.other.rawValue)
}

func requestMicrophone() async -> Bool {
    if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized { return true }
    return await AVCaptureDevice.requestAccess(for: .audio)
}

/// Transcribes, optionally cleans, and reports timing for one utterance.
func finish(_ samples: [Float], clean: Bool, mode: CleanupMode = .standard, style: Style = .casual, screenTerms: [String] = [],
            tidy: Bool = !verbatim) async throws -> Transcript {
    let started = Date()
    try await Loader.shared.task.value
    if !inApp { await Loader.shared.vocabulary.value }  // command line: results should be repeatable
    let (heard, usedEngine) = try await transcribeWithFallback(samples)
    let raw = heard.text
    let asrMs = ms(since: started)
    let input = Transcript(text: raw, raw: raw, engine: usedEngine, mode: mode,
                           audioSeconds: (Double(samples.count) / Recorder.sampleRate * 100).rounded() / 100,
                           asrMs: asrMs, rewriteMs: 0, totalMs: 0, rewrite: "off", rewritten: false)
    let settings = Settings.shared.snapshot()
    let rewrite = (option("--rewrite") ?? settings.string(.rewrite)) == "auto"
    let context = Pipeline.Context(tidy: tidy, rewrite: rewrite, forceRewrite: clean,
                                   snippets: tidy ? Snippets.load() : [:], dictionary: tidy ? Dictionary.load() : [:],
                                   caseTerms: vocabularyCache.terms, screenTerms: screenTerms, settings: settings, style: style)
    var result = await Pipeline().run(input, context: context)
    result.confidence = (Double(heard.confidence) * 1000).rounded() / 1000
    let doubtful = Doubt.words(heard.words.map { ($0.word, $0.confidence) }, finalText: result.text,
                               isKnown: { word in Vocabulary.isEnglish(word) || vocabularyCache.terms.contains { $0.lowercased() == word } })
    // A cut-off word the model doubted ("I was tra trying to") is dropped; the rest stay doubtful for the hint.
    let isKnownWord: (String) -> Bool = { word in Vocabulary.isEnglish(word) || vocabularyCache.terms.contains { $0.lowercased() == word } }
    let cut = tidy ? Doubt.cutOffs(doubtful, in: result.text, isKnown: isKnownWord, startsAWord: { BundledWordList.shared.startsAWord($0) }) : []
    if !cut.isEmpty {
        let before = result.text
        result.text = Doubt.removing(cut, from: result.text)
        result.steps.append(Step(stage: "cutOff", before: before, after: result.text, applied: true))
    }
    let stillDoubtful = doubtful.filter { !cut.contains($0) }
    result.doubtful = stillDoubtful.isEmpty ? nil : stillDoubtful
    result.totalMs = ms(since: started)
    return result
}

/// Homophones settled by the names on screen ("doc" -> "Dock"), in shadow: recorded, not applied yet. Worked out
/// after the paste, since the tagger costs 8-17 ms, on the text as it stood before any cut-off word was removed,
/// and recorded where it used to be (before the cut-off step).
func addContextShadow(_ result: inout Transcript, screen: [String]?) async {
    guard let terms = screen else { return }
    let cutAt = result.steps.firstIndex { $0.stage == "cutOff" }
    let text = cutAt.map { result.steps[$0].before } ?? result.text
    guard let proposal = await Task.detached(priority: .utility, operation: { ContextWords.proposal(text, screenTerms: terms) }).value else { return }
    result.steps.insert(Step(stage: "shadow:context", before: text, after: proposal, applied: false), at: cutAt ?? result.steps.count)
}

/// Restarts the rules left ("it's really it was really good"), in shadow: what the small tagger would cut is recorded
/// as `shadow:restart`, never applied. Worked out after the paste, so it can't slow one down. Does nothing unless its
/// model is on this Mac (`RestartTagger`).
func addRestartShadow(_ result: inout Transcript, tagger: RestartTagger = .shared) async {
    guard !verbatim, result.snippet == nil, !result.text.isEmpty, tagger.isInstalled,
          !result.steps.contains(where: { $0.stage.hasPrefix("language:") }) else { return }
    let started = Date()
    let proposal = await tagger.proposal(result.text)
    if let why = await tagger.failure { log("restart shadow: the model can't be used: \(why)"); return }
    log("restart shadow: \(proposal == nil ? "same" : "changed") in \(ms(since: started)) ms")
    if let proposal { result.steps.append(Step(stage: "shadow:restart", before: result.text, after: proposal, applied: false)) }
}

/// Shadow test (Dec 11): the same speech model on the recording as it was and with `extra`, the audio from just after
/// the key came up. Recorded only when the words differ; the paste is never changed. Logs "same" or "changed" each
/// time, so the share of dictations a longer listen would change can be counted from the log.
func addTailShadow(_ result: inout Transcript, samples: [Float], extra: [Float]?) async {
    guard let extra, !extra.isEmpty else { return }
    let asItWas = try? await transcriber.transcribe(samples)
    let longer = try? await transcriber.transcribe(samples + extra)
    guard let asItWas, let longer else { return }
    let same = TailShadow.sameWords(asItWas, longer)
    log("tail shadow: \(same ? "same" : "changed") with \(extra.count * 1000 / Int(Recorder.sampleRate)) ms more after the key")
    if !same { result.steps.append(Step(stage: "shadow:tail", before: asItWas, after: longer, applied: false)) }
}
