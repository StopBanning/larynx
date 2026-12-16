import Foundation
import Testing
@testable import LarynxCore

/// The rules every notes model reads must not carry a person's name of their own: the on-device model copied the
/// example name ("Dana") into the notes of a meeting where nobody was named.
@Test func theNotesRulesNameNobody() {
    let rules = MeetingSummarizer.instructions + "\n" + MeetingSummarizer.legend
    // Words the rules use on purpose: the speaker labels and the language.
    let allowed: Set<String> = ["You", "On", "Person", "English"]
    var names: [String] = []
    rules.enumerateSubstrings(in: rules.startIndex..., options: .bySentences) { sentence, _, _, _ in
        let words = (sentence ?? "").split { !$0.isLetter }.map(String.init)
        for word in words.dropFirst() where word.first!.isUppercase && !allowed.contains(word) { names.append(word) }
    }
    #expect(names.isEmpty, "name-like words in the notes rules: \(names)")
}

// Lines credited to someone who never spoke: the shared cases in tests/meeting-cases.json (verify), run on both
// platforms.
