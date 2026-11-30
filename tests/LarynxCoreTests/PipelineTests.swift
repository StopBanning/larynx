import Foundation
import Testing
@testable import LarynxCore

private func transcript(_ text: String, mode: CleanupMode = .standard) -> Transcript {
    Transcript(text: text, raw: text, engine: "fixture", mode: mode, audioSeconds: 1,
               asrMs: 2, rewriteMs: 0, totalMs: 0, rewrite: "off", rewritten: false)
}

/// The tidy-era contract: everything except the numbers stage, which deliberately changes "42 dollars" to "$42".
private let withoutNumbers = Settings.Snapshot(values: [.numbersStage: "off"])

@Test func pipelinePreservesExistingTextContract() async throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let data = try Data(contentsOf: root.appendingPathComponent("tests/cases.json"))
    let cases = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let text = try #require(cases["text"] as? [[String: String]])
    let unchanged = try #require(cases["mustNotChange"] as? [[String: String]])
    for c in text {
        let input = try #require(c["in"])
        let modeName = try #require(c["mode"])
        let mode = try #require(CleanupMode(rawValue: modeName))
        let result = await Pipeline().run(transcript(input, mode: mode), context: .init(rewrite: false, settings: withoutNumbers))
        #expect(result.text == c["expect"], "\(c["id"] ?? "")")
        #expect(result.raw == input)
    }
    for c in unchanged {
        let input = try #require(c["in"])
        for mode in [CleanupMode.standard, .ai, .correspondence] {
            let result = await Pipeline().run(transcript(input, mode: mode), context: .init(rewrite: false, settings: withoutNumbers))
            #expect(result.text == input, "\(c["id"] ?? "") \(mode.rawValue)")
        }
    }
}

@Test func pipelineUsesExistingOrderAndBypassesLiteralSnippets() async {
    let context = Pipeline.Context(rewrite: false, snippets: ["my link": "the the prisma"],
                                   dictionary: ["lynx": "prisma"], caseTerms: ["Prisma"])
    let result = await Pipeline().run(transcript("the the lynx"), context: context)
    #expect(result.text == "The Prisma")
    #expect(result.steps.map(\.stage) == ["snippet", "dictionary", "vocabularyCase", "tidy", "numbers", "rewrite"])
    #expect(result.steps[1].before == "the the lynx")
    #expect(result.steps[1].after == "the the prisma")
    #expect(result.steps[2].after == "the the Prisma")
    let snippet = await Pipeline().run(transcript("Insert my link!"), context: context)
    #expect(snippet.text == "the the prisma")
    #expect(snippet.snippet == "my link")
    #expect(snippet.rewrite == "snippet")
    #expect(snippet.steps.count == 1)
    let verbatim = await Pipeline().run(transcript("the the lynx"), context: .init(tidy: false, rewrite: false, dictionary: context.dictionary))
    #expect(verbatim.text == "the the lynx")
    #expect(verbatim.steps.allSatisfy { !$0.applied })
}

@Test func shadowProposalsNeverFeedLaterStages() async {
    let settings = Settings.Snapshot(values: [.dictionaryStage: "shadow", .vocabularyCaseStage: "off"])
    let result = await Pipeline().run(transcript("the the lynx"), context: .init(rewrite: false,
        dictionary: ["lynx": "Prisma"], settings: settings))
    #expect(result.text == "The lynx")
    #expect(result.steps[1].after == "the the Prisma")
    #expect(!result.steps[1].applied)
    #expect(result.steps[2].before == "the the lynx")
    #expect(result.steps[2].after == "the the lynx")
    #expect(!result.steps[2].applied)
    let snippet = await Pipeline().run(transcript("my link"), context: .init(rewrite: false,
        snippets: ["my link": "expanded"], settings: .init(values: [.snippetStage: "shadow"])))
    #expect(snippet.text == "My link")
    #expect(snippet.snippet == nil)
    #expect(snippet.steps.count == 6)
    #expect(snippet.steps[0].after == "expanded")
}

@Test func disabledStagesAreNotInvokedAndShadowRewriteKeepsText() async {
    let forbidden = Pipeline.Stage(name: "rewrite", setting: .rewriteStage) { input, _ in
        Issue.record("disabled stage was invoked")
        return input
    }
    let off = await Pipeline(stages: [forbidden]).run(transcript("Original"), context: .init(settings: .init(values: [.rewriteStage: "off"])))
    #expect(off.text == "Original")
    #expect(off.steps == [Step(stage: "rewrite", before: "Original", after: "Original", applied: false)])
    let rewrite = Pipeline.Stage(name: "rewrite", setting: .rewriteStage) { input, context in
        #expect(context.forceRewrite)
        var result = input
        result.text = "Candidate"
        result.rewritten = true
        result.rewrite = "forced"
        result.rewriteMs = 17
        return result
    }
    let shadow = await Pipeline(stages: [rewrite]).run(transcript("Original"), context: .init(forceRewrite: true, settings: .init(values: [.rewriteStage: "shadow"])))
    #expect(shadow.text == "Original")
    #expect(!shadow.rewritten)
    #expect(shadow.rewrite == "shadow: forced")
    #expect(shadow.rewriteMs == 17)
    #expect(shadow.steps.first?.after == "Candidate")
    #expect(shadow.steps.first?.applied == false)
}

@Test func sessionsFinishIndependentlyAndRejectInvalidTransitions() {
    var first = SessionState()
    let transition0 = first.finish()
    #expect(!transition0)
    let transition1 = first.deliver()
    #expect(!transition1)
    let transition2 = first.start()
    #expect(transition2)
    let transition3 = first.start()
    #expect(!transition3)
    let transition4 = first.deliver()
    #expect(!transition4)
    let transition5 = first.finish()
    #expect(transition5)
    var next = SessionState()
    let transition6 = next.start()
    #expect(transition6)
    let transition7 = first.deliver()
    #expect(transition7)
    first.reset()
    #expect(first.phase == .idle)
    #expect(next.phase == .recording)
    next.reset()
    let transition8 = next.finish()
    #expect(!transition8)
    let transition9 = next.start()
    #expect(transition9)
}

@Test func numbersStageRunsInEveryModeIncludingAIApps() async {
    for mode in [CleanupMode.ai, .standard, .correspondence] {
        let result = await Pipeline().run(transcript("we have fable at ninety-four and opus five point five", mode: mode),
                                          context: .init(rewrite: false))
        #expect(result.text.contains("94") && result.text.contains("5.5"), "\(mode.rawValue): \(result.text)")
        #expect(result.steps.first { $0.stage == "numbers" }?.applied == true)
    }
    let shadow = await Pipeline().run(transcript("it was ninety-four"), context: .init(rewrite: false,
        settings: .init(values: [.numbersStage: "shadow"])))
    #expect(shadow.text == "It was ninety-four")
    #expect(shadow.steps.first { $0.stage == "numbers" }?.after == "It was 94")
}

@Test func numbersAloneNeverWakeTheRewrite() {
    // The numbers stage turns them into digits in 0 ms; the rewrite would cost over a second in Mail and Messages.
    #expect(Cleaner.reason(for: "The invoice comes to four hundred dollars.", mode: .correspondence) == nil)
    #expect(Cleaner.reason(for: "Sales went up fifteen percent.", mode: .correspondence) == nil)
    #expect(Cleaner.reason(for: "Get two pizzas, make that three.", mode: .correspondence) == "correction")
}

@Test func shadowRulesRecordProposalsButNeverChangeTheText() async {
    let input = "Send it over tomorrow question mark"
    let result = await Pipeline().run(transcript(input, mode: .ai), context: .init(rewrite: false))
    #expect(result.text == input)
    let shadow = result.steps.first { $0.stage == "shadow:spoken-punctuation" }
    #expect(shadow?.applied == false)
    #expect(shadow?.after == "Send it over tomorrow?")
    // Nothing to propose: no shadow step at all.
    let plain = await Pipeline().run(transcript("We should go with plan b because it is cheaper.", mode: .ai), context: .init(rewrite: false))
    #expect(!plain.steps.contains { $0.stage.hasPrefix("shadow:") })
}

/// The lone-letter rule left shadow on Nov 22 (its 13 proposals on real dictations were all right): it now changes the
/// text, and still leaves labels alone.
@Test func loneLetterStumblesAreRemovedButLabelsStay() async {
    let result = await Pipeline().run(transcript("We can b maybe borrow it tomorrow.", mode: .ai), context: .init(rewrite: false))
    #expect(result.text == "We can maybe borrow it tomorrow.")
    for keep in ["Take vitamin d daily for a week.", "Press k to keep it.", "It is in the b branch, so check that branch.", "Both x and y are broken."] {
        let r = await Pipeline().run(transcript(keep, mode: .ai), context: .init(rewrite: false))
        #expect(r.text == keep, "\(keep)")
    }
}

@Test func countedListsAreProposedInShadowOnly() async {
    let input = "There are three things for today. I want you to water the plants, feed the cat, take out the trash."
    let result = await Pipeline().run(transcript(input, mode: .ai), context: .init(rewrite: false))
    #expect(result.text == input)
    #expect(result.steps.first { $0.stage == "shadow:counted-list" }?.after
            == "There are three things for today. I want you to:\n1. Water the plants\n2. Feed the cat\n3. Take out the trash")
    let story = await Pipeline().run(transcript("We tried three things, but none of them worked.", mode: .ai), context: .init(rewrite: false))
    #expect(!story.steps.contains { $0.stage == "shadow:counted-list" })
}

@Test func spokenPunctuationIsProposedInShadowOnly() async {
    let r = await Pipeline().run(transcript("Can you send it tomorrow question mark", mode: .ai), context: .init(rewrite: false))
    #expect(r.text == "Can you send it tomorrow question mark")
    #expect(r.steps.first { $0.stage == "shadow:spoken-punctuation" }?.after == "Can you send it tomorrow?")
    for keep in ["It happened over a period of time.", "Put a comma after the name.", "The question mark goes at the end."] {
        let k = await Pipeline().run(transcript(keep, mode: .ai), context: .init(rewrite: false))
        #expect(!k.steps.contains { $0.stage == "shadow:spoken-punctuation" }, "\(keep)")
    }
}

/// The English rules leave other languages alone: German "um" means "at", "nous nous" and "sie sie" are grammar,
/// and "que no, que no" is not a spoken correction. English still gets cleaned.
@Test func otherLanguagesPassThroughTheEnglishRules() async {
    for said in ["Nous nous sommes levés tôt ce matin.", "Vous vous trompez, je crois.",
                 "Wir treffen uns um halb acht, also um sieben Uhr dreißig.",
                 "Ich weiß, dass sie sie gestern gesehen hat.", "Ella dijo que no, que no venía."] {
        let result = await Pipeline().run(transcript(said), context: .init(rewrite: false))
        #expect(result.text == said, "\(said) -> \(result.text)")
        #expect(result.steps.contains { $0.stage.hasPrefix("language:") }, "\(said)")
    }
    let english = await Pipeline().run(transcript("um so we we should meet at three thirty"), context: .init(rewrite: false))
    #expect(english.text == "So we should meet at 3:30", "\(english.text)")
    #expect(!english.steps.contains { $0.stage.hasPrefix("language:") })
    #expect(SpokenLanguage.nonEnglish("Danke schön") == nil)  // too short to be sure: treated as English
}

/// Mostly words from the English list: English at once, without the language model (10-74 ms on a cold Mac).
@Test func plainEnglishSkipsTheLanguageModel() {
    #expect(SpokenLanguage.nonEnglish("Can you check whether the build finished and what failed?") == nil)
    #expect(SpokenLanguage.nonEnglish("Je voudrais une table pour deux personnes ce soir.") == "fr")
    #expect(SpokenLanguage.nonEnglish("No sé si vamos a ir a la fiesta esta noche.") == "es")
}

@Test func screenCodeNamesApplyOnlyInAIApps() async {
    let said = "fix the bug in user service dot ts"
    let context = Pipeline.Context(rewrite: false, screenTerms: ["UserService.ts"])
    let ai = await Pipeline().run(transcript(said, mode: .ai), context: context)
    #expect(ai.text == "Fix the bug in UserService.ts")
    let mail = await Pipeline().run(transcript(said, mode: .correspondence), context: context)
    #expect(mail.text == "Fix the bug in user service.ts.")
}
