import Foundation

/// Hands a live meeting's audio to its `MeetingSession` in the order it was recorded. The two sides' audio callbacks
/// call `send` from their own threads; one task appends everything in arrival order. `close()` returns once every
/// buffer sent before it has been appended, so stopping never loses the last ones.
public final class MeetingFeed: @unchecked Sendable {
    private let continuation: AsyncStream<([Float], String)>.Continuation
    private let drain: Task<Void, Never>
    private let lock = NSLock()
    private var open = true

    public init(_ session: MeetingSession) {
        let (stream, continuation) = AsyncStream<([Float], String)>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        drain = Task { for await (samples, side) in stream { await session.append(samples, side: side) } }
    }

    public var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }

    public func send(_ samples: [Float], side: String) { continuation.yield((samples, side)) }

    public func close() async {
        lock.lock(); open = false; lock.unlock()
        continuation.finish()
        await drain.value
    }
}
