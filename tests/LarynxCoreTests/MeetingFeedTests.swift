import Foundation
import Testing
@testable import LarynxCore

/// Audio buffers reach the meeting's transcriber in the order they were recorded, and closing the feed waits until
/// every buffer sent before it is in. One Task per buffer (the old way) could put them out of order under load.
@Test func meetingAudioArrivesInOrderAndCompletely() async {
    let session = MeetingSession { _ in "" }
    let feed = MeetingFeed(session)
    let sent = 2_000
    DispatchQueue.global().async {
        for i in 0..<sent { feed.send([Float(i)], side: "You") }
        feed.send([Float(-1)], side: "On the call")
    }
    try? await Task.sleep(nanoseconds: 50_000_000)
    while await session.samples(side: "On the call").isEmpty, feed.isOpen { try? await Task.sleep(nanoseconds: 1_000_000) }
    await feed.close()
    #expect(await session.samples(side: "You") == (0..<sent).map(Float.init))
    #expect(await session.samples(side: "On the call") == [-1])
}
