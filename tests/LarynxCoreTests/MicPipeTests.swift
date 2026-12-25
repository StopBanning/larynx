import AVFoundation
import LarynxObjC
import Testing
@testable import LarynxCore

private let mic = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

/// Hands `samples` to the pipe the way the microphone does, `size` at a time.
private func feed(_ pipe: LarynxMicPipe, _ samples: [Float], size: Int, from host: UInt64) {
    var at = 0
    while at < samples.count {
        let n = min(size, samples.count - at)
        var piece = Array(samples[at..<(at + n)])
        piece.withUnsafeMutableBytes { raw in
            var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress))
            pipe.push(&list, frames: UInt32(n), hostTime: host + AVAudioTime.hostTime(forSeconds: Double(at) / 48_000))
        }
        at += n
    }
}

private final class Heard: @unchecked Sendable {
    let lock = NSLock()
    var samples: [Float] = [], ends: [Double] = []
    func add(_ b: AVAudioPCMBuffer, _ host: UInt64) {
        lock.withLock {
            samples += UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength))
            ends.append(AVAudioTime.seconds(forHostTime: host) + Double(b.frameLength) / 48_000)
        }
    }
}

@Test func everyPieceFromTheMicrophoneArrivesInOrderWithItsTime() throws {
    let heard = Heard()
    let pipe = try #require(LarynxMicPipe(format: mic) { heard.add($0, $1) })
    let said = (0..<48_000).map { Float($0) / 48_000 }
    let start = mach_absolute_time()
    feed(pipe, said, size: 1_200, from: start)  // larger than a slot, and not a multiple of one
    pipe.drain()
    #expect(heard.samples == said)
    #expect(heard.ends == heard.ends.sorted())
    #expect(abs((heard.ends.last ?? 0) - AVAudioTime.seconds(forHostTime: start) - 1) < 0.001)
    #expect(pipe.dropped == 0)
}

@Test func aClosedPipeDeliversNothingMore() throws {
    let heard = Heard()
    let pipe = try #require(LarynxMicPipe(format: mic) { heard.add($0, $1) })
    feed(pipe, [Float](repeating: 0.1, count: 512), size: 512, from: 1)
    pipe.drain()
    pipe.close()
    feed(pipe, [Float](repeating: 0.2, count: 512), size: 512, from: 1)
    pipe.drain()
    #expect(heard.samples == [Float](repeating: 0.1, count: 512))
}

@Test func aFormatThePipeCannotCarryIsRefused() {
    let whole = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: false)!
    #expect(LarynxMicPipe(format: whole) { _, _ in } == nil)
}

/// The recording has to hold the same sound as the 100 ms lumps of a tap made, and its very end too: from lumps, the
/// converter kept back the last 16 ms.
@Test func smallPiecesMakeTheSameRecordingAsLumpsAndKeepItsEnd() throws {
    let said = (0..<48_000).map { Float(sin(Double($0) * 0.05) * 0.2) }
    func recorder() -> Recorder {
        let r = Recorder()
        r.warmSeconds = { 60 }
        r.beginForTest(format: mic)
        return r
    }
    let byTap = recorder()
    for at in stride(from: 0, to: said.count, by: 4_800) {
        let lump = try #require(AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: 4_800))
        lump.frameLength = 4_800
        for i in 0..<4_800 { lump.floatChannelData![0][i] = said[at + i] }
        byTap.append(lump, endingBy: 0)
    }
    let byPipe = recorder()
    let pipe = try #require(LarynxMicPipe(format: mic) { byPipe.append($0, endingBy: $1) })
    feed(pipe, said, size: 480, from: mach_absolute_time())
    pipe.drain()
    let lumps = byTap.stop(), pieces = byPipe.stop()
    #expect(pieces.count >= 15_990 && pieces.count >= lumps.count)
    #expect(lumps.count > 15_000)
    #expect(zip(lumps, pieces).allSatisfy { abs($0 - $1) < 0.001 })
}

/// A reader that falls over 10 s behind loses the newest sound, counted, and never writes over what is waiting.
@Test func aFullPipeCountsWhatItLost() throws {
    let heard = Heard()
    let holding = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
    let pipe = try #require(LarynxMicPipe(format: mic) { piece, host in
        if heard.lock.withLock({ heard.samples.isEmpty }) { holding.signal(); gate.wait() }
        heard.add(piece, host)
    })
    let said = (0..<(48_000 * 12)).map { Float($0) }
    // The reader holds the first piece before the rest comes. Waking up later, to a full pipe, it would free a slot
    // for sound that comes after what was lost.
    feed(pipe, Array(said.prefix(512)), size: 512, from: 1)
    let held = holding.wait(timeout: .now() + 10) == .success
    feed(pipe, Array(said.dropFirst(512)), size: 512, from: 1)
    gate.signal()
    pipe.drain()
    #expect(held)
    #expect(pipe.dropped > 0)
    #expect(heard.samples.count >= 48_000 * 10)
    #expect(heard.samples == Array(said.prefix(heard.samples.count)))
}

/// The wait for the last word trusts this time, so it can never be later than now, whatever the hardware's clock says.
@Test func theMicrophoneIsNeverThoughtToHaveHeardTheFuture() throws {
    let r = Recorder()
    r.beginForTest(format: mic)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: 480))
    buffer.frameLength = 480
    r.append(buffer, endingBy: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: 5))
    #expect(r.heardUpToForTest <= mach_absolute_time())
    // No time at all from the hardware: it counts as heard when it arrived, so the wait still happens.
    let before = mach_absolute_time()
    r.append(buffer, endingBy: 0)
    #expect(r.heardUpToForTest >= before)
}
