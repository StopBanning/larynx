import Foundation
import Testing
@testable import LarynxCore

private func quiet(_ s: Double) -> [Float] { [Float](repeating: 0, count: Int(16_000 * s)) }
private func tone(_ s: Double) -> [Float] { (0..<Int(16_000 * s)).map { sinf(Float($0) * 0.05) * 0.2 } }

/// A long meeting keeps only the audio not yet transcribed: a silent side is not kept (and rescanned) from the start,
/// and a side that spoke drops what is already in the transcript.
@Test func aLongMeetingKeepsOnlyWhatIsLeftToTranscribe() async throws {
    let session = MeetingSession { _ in "words" }
    await session.append(quiet(120), side: "On the call")
    await session.append(quiet(30) + tone(1) + quiet(60), side: "You")
    try await session.step()
    #expect(await session.samples(side: "On the call").count <= 16_000 * 30)
    #expect(await session.samples(side: "You").count <= 16_000 * 30)
    #expect(await session.duration == 120)
}

/// Lines keep their real times after the audio before them was let go.
@Test func timesStayRightAfterAudioIsLetGo() async throws {
    let session = MeetingSession { _ in "words" }
    await session.append(quiet(40) + tone(1) + quiet(2), side: "You")
    try await session.step()
    await session.append(quiet(40) + tone(1) + quiet(2), side: "You")
    let segments = try await session.finish()
    #expect(segments.count == 2)
    #expect(abs(segments[0].start - 40) < 0.3)
    #expect(abs(segments[1].start - 83) < 0.3)
}

/// A cut-off meeting's spool file is read a minute at a time, never whole, and gives the same transcript.
@Test func aSpoolFileIsReadAMinuteAtATime() async throws {
    let audio = quiet(70) + tone(1) + quiet(70) + tone(1) + quiet(2)
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("larynx-spool-\(UUID()).f32")
    defer { try? FileManager.default.removeItem(at: url) }
    try audio.withUnsafeBufferPointer { try Data(buffer: $0).write(to: url) }
    let session = MeetingSession { _ in "words" }
    let seconds = try await session.appendSpool(url, side: "You")
    #expect(abs(seconds - Double(audio.count) / 16_000) < 0.01)
    #expect(await session.samples(side: "You").count <= 16_000 * 90)
    let segments = try await session.finish()
    #expect(segments.map { Int($0.start.rounded()) } == [70, 141])
}

/// A step whose transcription fails keeps its audio, so the next step can still transcribe it.
@Test func aFailedStepLetsNothingGo() async throws {
    let fails = Flag()
    let session = MeetingSession { _ in
        if await fails.take() { throw CancellationError() }
        return "words"
    }
    await session.append(quiet(5) + tone(1) + quiet(40), side: "You")
    await #expect(throws: CancellationError.self) { try await session.step() }
    let segments = try await session.finish()
    #expect(segments.map { Int($0.start.rounded()) } == [5])
}

private actor Flag {
    var set = true
    func take() -> Bool { defer { set = false }; return set }
}
