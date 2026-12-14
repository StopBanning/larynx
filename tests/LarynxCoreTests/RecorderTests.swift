import Foundation
import AVFoundation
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

@Test func keyUpWaitsForTheLastWordStillInTheMicrophonesBuffers() async throws {
    let r = Recorder()
    r.beginForTest(); r.appendForTest([Float](repeating: 0, count: 16_000))
    let keyUp = mach_absolute_time()
    r.heardForTest(upTo: keyUp - AVAudioTime.hostTime(forSeconds: 0.2))  // the audio is 200 ms behind
    let lastWord = [Float](repeating: 0.001, count: 4_800)
    Task {
        try? await Task.sleep(nanoseconds: 80_000_000)
        r.appendForTest(lastWord)
        r.heardForTest(upTo: keyUp + AVAudioTime.hostTime(forSeconds: 0.15))
    }
    // The waits here run on Swift's shared task threads, which other test suites keep busy on a small CI machine: a
    // 10 ms sleep has taken over a second there. So the limit is long, and what's checked is that it returns when the
    // word arrives, well before the limit, not how fast the machine is.
    let started = Date()
    let got = await r.stopAfterTail(keyUp: keyUp, maxCatchUpWait: 5.0)
    #expect(got.samples.count == 16_000 + 4_800)  // the last word made it in
    #expect((190...210).contains(got.behindMs ?? 0))
    #expect(Date().timeIntervalSince(started) < 4.0)  // and it didn't sit out the whole wait
}

@Test func keyUpWaitsAtMostALittleWhenTheMicrophoneStops() async {
    let r = Recorder()
    r.beginForTest(); r.appendForTest([Float](repeating: 0, count: 16_000))
    let keyUp = mach_absolute_time()
    r.heardForTest(upTo: keyUp - AVAudioTime.hostTime(forSeconds: 0.5))  // and nothing more ever comes
    let started = Date()
    let got = await r.stopAfterTail(keyUp: keyUp, maxCatchUpWait: 0.1)
    #expect(got.samples.count == 16_000)
    #expect(Date().timeIntervalSince(started) < 4.0)  // it gives up instead of waiting forever (a busy CI machine took 1.7 s)
}
