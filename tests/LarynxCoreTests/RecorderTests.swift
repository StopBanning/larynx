import Foundation
import Testing
@testable import LarynxCore

/// A second of room noise, then `speech` seconds of a voice-loud tone, then `pause` seconds of room noise.
private func clip(speech: Double, pause: Double) -> [Float] {
    let rate = Recorder.sampleRate
    var rng = SystemRandomNumberGenerator()
    let noise: (Int) -> [Float] = { n in (0..<n).map { _ in Float.random(in: -0.003...0.003, using: &rng) } }
    let tone = (0..<Int(rate * speech)).map { Float(sin(Double($0) * 0.06) * 0.15) }
    return noise(Int(rate)) + tone + noise(Int(rate * pause))
}

@Test func speechRunningIntoKeyUpKeepsListeningAndAPauseDoesNot() {
    #expect(Recorder.speechAtEnd(clip(speech: 1.0, pause: 0)))        // word still being said as the key comes up
    #expect(!Recorder.speechAtEnd(clip(speech: 1.0, pause: 0.3)))     // finished, then a pause: stop at once
    #expect(!Recorder.speechAtEnd(clip(speech: 0, pause: 1.0)))       // nothing said
    #expect(!Recorder.speechAtEnd([Float](repeating: 0.2, count: 400))) // too short to judge
}

@Test func aPressBeforeTheLastRecordingIsCollectedGetsItsOwn() async throws {
    let r = Recorder()
    r.warmSeconds = { 60 }  // no cool-down during the test
    let first = [Float](repeating: 0.001, count: 16_000), second = [Float](repeating: 0.002, count: 8_000)
    r.beginForTest(); r.appendForTest(first)
    r.willStop()            // key up: the collection task hasn't run yet
    try r.start()           // the next press arrives first
    r.appendForTest(second)
    let a = await r.stopAfterTail()
    #expect(a.samples == first)
    #expect(r.isRecording)  // the new dictation is still recording
    let b = await r.stopAfterTail()
    #expect(b.samples == second)
    #expect(r.stop().isEmpty)  // handed over once: never the same audio twice
}

@Test func aLateStartKeepsWhatWasSaidSinceThePress() {

    let ring = (0..<Int(Recorder.sampleRate * (Recorder.preRoll + Recorder.maxCatchUp))).map { Float($0) }
    // On time: only the moment just before the press, as before.
    #expect(Recorder.fromPress(ring, lateBy: 0).count == Int(Recorder.sampleRate * Recorder.preRoll))
    // Handled a second late: that second comes too, ending with the newest sample.
    let late = Recorder.fromPress(ring, lateBy: 1.0)
    #expect(late.count == Int(Recorder.sampleRate * (Recorder.preRoll + 1.0)))
    #expect(late.last == ring.last)
    // Very late: as far back as the ring reaches, no further.
    #expect(Recorder.fromPress(ring, lateBy: 9.0).count == ring.count)
    // Nonsense lateness counts as on time.
    #expect(Recorder.fromPress(ring, lateBy: -3).count == Int(Recorder.sampleRate * Recorder.preRoll))
    #expect(Recorder.fromPress([], lateBy: 1).isEmpty)
}

/// Dec 4: the webcam's microphone was renumbered (153 -> 116) and AVAudioEngine kept asking for 153. The recorder now
/// names the device itself, read fresh each time.
@Test func theMicrophoneIsTheChosenOneElseTheSystemDefaultAsItIsNow() {
    let hasInput: (UInt32) -> Bool = { $0 == 116 || $0 == 120 }
    #expect(AudioDevices.pick(chosen: 120, systemDefault: 116, hasInput: hasInput) == 120)
    #expect(AudioDevices.pick(chosen: nil, systemDefault: 116, hasInput: hasInput) == 116)
    // A default with no input (or none at all) is left to AVAudioEngine.
    #expect(AudioDevices.pick(chosen: nil, systemDefault: 73, hasInput: hasInput) == nil)
    #expect(AudioDevices.pick(chosen: nil, systemDefault: 0, hasInput: hasInput) == nil)
    #expect(AudioDevices.pick(chosen: nil, systemDefault: nil, hasInput: hasInput) == nil)
}
