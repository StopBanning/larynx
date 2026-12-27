import Foundation
import Testing
@testable import LarynxCore

// MARK: Which cuts are taken

private func cut(_ text: String, _ range: Range<Int>) -> String? { RestartText(text).cutting([range]) }

@Test func aRestartIsCutWhenItsFirstWordIsSaidAgain() {
    #expect(cut("It's really it was really good", 0..<2) == "It was really good")  // "it's", then "it"
    #expect(cut("We could we should ask them", 0..<2) == "We should ask them")
    #expect(cut("I think we went to the, to the shop", 3..<5) == nil)  // starts at "to", not at what is repeated
    #expect(cut("So we take the, and the bus is late", 3..<4) == "So we take and the bus is late")
}

@Test func aCutThatIsNotARestartIsRefused() {
    #expect(cut("I like really spicy food", 1..<2) == nil)
    #expect(cut("Ah, that explains it", 0..<1) == nil)
    #expect(cut("Send it on Monday morning", 3..<5) == nil)
}

/// Said twice on purpose. The rules have already looked at plain repeats; what they left, stays.
@Test func aRepeatMadeOnPurposeStays() {
    #expect(cut("The room was loud, loud in there", 3..<4) == nil)
    #expect(cut("Rain, rain, rain all week", 0..<2) == nil)
    #expect(cut("We did try. We did try hard", 0..<3) == nil)
    #expect(cut("If they agree, they agree", 3..<5) == nil)
    #expect(cut("I hope that that works", 2..<3) == nil)
    #expect(cut("We tried that, but that failed", 2..<3) == nil)
    #expect(cut("She knows we will. We will wait", 2..<4) == nil)
    #expect(cut("It was, it was late", 0..<2) == "It was late")  // small words: a stumble
    #expect(cut("We want to go to go home", 2..<4) == "We want to go home")  // no pause between: a stumble
}

@Test func negationsNumbersAndHyphenatedWordsStay() {
    #expect(cut("I do not I do want it", 0..<3) == nil)
    #expect(cut("He can't he can come", 0..<2) == nil)
    #expect(cut("Take 40 take the rest", 0..<2) == nil)
    #expect(cut("The ex-employer the new one", 0..<2) == nil)
    #expect(cut("Open README.md open the docs", 0..<2) == nil)
    #expect(cut("We w- we should go", 0..<2) == "We should go")  // a cut-off word is no hyphenated name
}

@Test func aLongCutIsRefused() {
    #expect(cut("we went over there to the big we went home", 0..<7) == nil)
}

@Test func theSentenceKeepsItsCapitalsPunctuationAndLines() {
    #expect(cut("But he, he left", 1..<2) == "But he left")
    #expect(cut("That is. That was good", 0..<2) == "That was good")
    #expect(cut("Then the. The door shut", 1..<2) == "Then the door shut")
    #expect(cut("One\nWe can we will go", 1..<3) == "One\nWe will go")
    #expect(cut("Yes. The, and the rest", 1..<2) == "Yes. And the rest")
}

@Test func nothingProposedIsNil() {
    #expect(RestartText("Good as it is").cutting([]) == nil)
    #expect(RestartText("").cutting([]) == nil)
}

// MARK: Words handed to the model

@Test func wordsKeepTheirDashes() {
    let text = RestartText("So\u{2014}the plan--it works")
    #expect(text.words == ["So", "the", "plan", "it", "works"])
    #expect(text.modelWords == ["So\u{2014}", "the", "plan--", "it", "works"])
}

// MARK: Tokenizer (a made-up five-word vocabulary)

private func tinyTokenizer() throws -> RestartTokenizer {
    var vocab: [String: Int] = [:]
    for byte in 0..<256 { vocab[String(RestartTokenizer.byteScalars[byte])] = byte }
    vocab["th"] = 300; vocab["the"] = 301
    let file: [String: Any] = [
        "added_tokens": [["id": 1000, "content": "[CLS]"], ["id": 1001, "content": "[SEP]"], ["id": 1002, "content": "<asr:parakeet>"]],
        "model": ["type": "BPE", "vocab": vocab, "merges": [["t", "h"], ["th", "e"]]],
    ]
    return try RestartTokenizer(json: JSONSerialization.data(withJSONObject: file))
}

@Test func tokenizerMergesByRankAndMarksEachWord() throws {
    let t = try tinyTokenizer()
    #expect(t.encode("the") == [301])
    #expect(t.encode("then") == [301, 110])
    #expect(t.encode("the,") == [301, 44])
    let w = try #require(t.windows(["the", "a"], limit: 512, prefix: [1002]).first)
    #expect(w.ids == [1000, 1002, 301, 97, 1001])
    #expect(w.first == [2, 3])
}

@Test func longTextIsReadInOverlappingWindows() throws {
    let t = try tinyTokenizer()
    let windows = t.windows(Array(repeating: "the", count: 50), limit: 32, prefix: [])
    #expect(windows.allSatisfy { $0.ids.count <= 32 })
    #expect(windows.first?.words == 0..<30)
    #expect(windows.last?.words.upperBound == 50)
    #expect(zip(windows, windows.dropFirst()).allSatisfy { $0.words.upperBound - $1.words.lowerBound == 16 })
}

// MARK: Decoder

/// Zero weights: only the scores and the rules about which label may follow which decide.
private func plainDecoder(floor: Double = 0.5) -> RestartDecoder {
    RestartDecoder(start: Array(repeating: 0, count: 15), end: Array(repeating: 0, count: 15),
                   transitions: Array(repeating: Array(repeating: 0, count: 15), count: 15), keepBias: 0, floor: floor)
}
private func scores(_ label: Int, _ value: Float = 20) -> [Float] {
    var row = [Float](repeating: 0, count: 15); row[label] = value; return row
}

@Test func decoderFindsARestart() {
    #expect(plainDecoder().cuts([scores(8), scores(10), scores(0), scores(0)]) == [0..<2])
    #expect(plainDecoder().cuts([scores(0), scores(7), scores(0)]) == [1..<2])
    #expect(plainDecoder().cuts([scores(0), scores(0)]) == [])
    #expect(plainDecoder().cuts([]) == [])
}

@Test func decoderLeavesAnUnsureCutAlone() {
    #expect(plainDecoder(floor: 0.99).cuts([scores(0), scores(7, 1), scores(0)]) == [])
}

/// "if, you know, you want": the rules decide on fillers, and "you" twice would pass for a restart.
@Test func decoderLeavesFillersToTheRules() {
    #expect(plainDecoder().cuts([scores(0), scores(4), scores(6), scores(0)]) == [])
    #expect(plainDecoder().cuts([scores(4), scores(6), scores(8), scores(10), scores(0)]) == [2..<4])  // "you know, we could, we"
    #expect(plainDecoder().cuts([scores(7), scores(3), scores(0)]) == [0..<2])  // "we, um, we"
}

@Test func decoderNeverCutsAnOpener() {
    #expect(plainDecoder().cuts([scores(1), scores(0), scores(0)]) == [])
}

// MARK: The real model, where it is installed (never in CI: it isn't in the repo)

private let realModel = ProcessInfo.processInfo.environment["LARYNX_RESTART_MODEL"].map { URL(fileURLWithPath: $0, isDirectory: true) }

@Test func aMissingModelIsNil() async {
    let tagger = RestartTagger(folder: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    #expect(!tagger.isInstalled)
    #expect(await tagger.proposal("We could we should ask them") == nil)
}

@Test(.enabled(if: realModel != nil)) func theRealModelCutsARestartAndKeepsAGoodSentence() async throws {
    let tagger = RestartTagger(folder: try #require(realModel))
    #expect(await tagger.proposal("We could we should ask them about the budget.") == "We should ask them about the budget.")
    #expect(await tagger.proposal("I like really spicy food.") == nil)
}

@Test(.enabled(if: realModel != nil)) func theRealTokenizerMatchesThePublishedCases() throws {
    struct File: Decodable { struct Case: Decodable { let words: [String]; let input_ids: [Int32]; let first: [Int] }; let cases: [Case] }
    let folder = try #require(realModel)
    let file = try JSONDecoder().decode(File.self, from: Data(contentsOf: folder.appendingPathComponent("tokenizer-parity.json")))
    let t = try RestartTokenizer(json: Data(contentsOf: folder.appendingPathComponent("tokenizer.json")))
    // Not the case with the model's own markers typed out as words: nobody dictates those.
    for c in file.cases where !c.words.contains(where: { $0.contains("[MASK]") || $0.contains("<|") || $0.contains("|||") }) {
        let w = try #require(t.windows(c.words, limit: 512, prefix: []).first)
        #expect(w.ids == c.input_ids && w.first == c.first, "\(c.words)")
    }
}
