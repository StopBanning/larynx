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

private func notes(_ summary: [String]) -> GeneratedNotes {
    GeneratedNotes(title: "t", summary: summary, decisions: summary, actionItems: [], openQuestions: [])
}

/// The on-device model credited the only line of a one-speaker meeting to "Dana" (the old example name), then to
/// "Person 1". Nobody but "You" spoke, so a line said by anyone else is left out.
@Test func aLineCreditedToSomeoneWhoNeverSpokeIsLeftOut() {
    let meeting = Meeting(id: "t", started: Date(timeIntervalSince1970: 0), duration: 2,
                          segments: [MeetingSegment(speaker: "You", start: 0, end: 1.7, text: "Please send the report tomorrow.")])
    let checked = MeetingSummarizer.verify(notes(["You asked for the report.", "Person 1 said to send it tomorrow.",
                                                  "Dana said to send it tomorrow.", "The report is due tomorrow."]),
                                           against: meeting)
    #expect(checked.summary == ["You asked for the report.", "The report is due tomorrow."])
    #expect(checked.decisions == checked.summary)
}

/// Someone who spoke, or who was named in the meeting, can still be credited.
@Test func aLineCreditedToSomeoneInTheMeetingStays() {
    let meeting = Meeting(id: "t", started: Date(timeIntervalSince1970: 0), duration: 6, segments: [
        MeetingSegment(speaker: "You", start: 0, end: 1, text: "Go ahead, Priya."),
        MeetingSegment(speaker: "Person 1", start: 1, end: 3, text: "I'll send the report tomorrow."),
    ])
    let lines = ["Priya said she would send the report tomorrow.", "Person 1 said the report comes tomorrow.",
                 "You asked Priya to go ahead."]
    #expect(MeetingSummarizer.verify(notes(lines), against: meeting).summary == lines)
}
