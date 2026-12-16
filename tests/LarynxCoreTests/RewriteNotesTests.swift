import Foundation
import Testing
@testable import LarynxCore

/// "Write the notes again" writes the notes from the transcript without its echoes, but saves the transcript as it
/// was recorded: a "You" line taken for an echo stays in the saved meeting.
@Test func writingTheNotesAgainKeepsTheTranscript() async throws {
    let segments = [MeetingSegment(speaker: "On the call", start: 0, end: 8, text: "The new warehouse lease starts on March first and the movers come on Friday."),
                    MeetingSegment(speaker: "You", start: 3, end: 5, text: "Lease starts on March first.")]
    let meeting = Meeting(id: "t", started: Date(timeIntervalSince1970: 0), duration: 8, segments: segments)
    nonisolated(unsafe) var seen: [MeetingSegment] = []
    let rewritten = try await meeting.withNotesWrittenAgain { m in
        seen = m.segments
        return MeetingNotes(title: "Lease", summary: ["The lease starts on March first."], decisions: [], actionItems: [],
                            openQuestions: [], model: "on-device", seconds: 1)
    }
    #expect(seen == [segments[0]])
    #expect(rewritten.segments == segments)
    #expect(rewritten.notes?.title == "Lease")
}
