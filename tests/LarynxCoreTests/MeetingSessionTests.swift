import Foundation
import Testing
@testable import LarynxCore

/// Two spoken bursts with pauses around them: two utterances.
private let twoUtterances: [Float] = {
    func quiet(_ s: Double) -> [Float] { [Float](repeating: 0, count: Int(16_000 * s)) }
    func tone(_ s: Double) -> [Float] { (0..<Int(16_000 * s)).map { sinf(Float($0) * 0.05) * 0.2 } }
    return quiet(1) + tone(1) + quiet(1.5) + tone(1) + quiet(1.5)
}()

/// Stop pressed while the 20-second step is still transcribing: the final step waits for it instead of transcribing
/// the same audio again, so every line is in the transcript once.
@Test func stoppingDuringAStepWritesEachLineOnce() async throws {
    let calls = Calls()
    let session = MeetingSession { _ in
        try await Task.sleep(nanoseconds: 100_000_000)
        return "line \(await calls.next())"
    }
    await session.append(twoUtterances, side: "You")
    let running = Task { try await session.step() }
    try await Task.sleep(nanoseconds: 20_000_000)
    let segments = try await session.finish()
    try await running.value
    #expect(segments.map(\.text) == ["Line 1.", "Line 2."])
    #expect(await calls.count == 2)
}

private actor Calls {
    var count = 0
    func next() -> Int { count += 1; return count }
}
