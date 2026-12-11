import Testing
@testable import LarynxCore

@Test func tailShadowComparesWordsNotPunctuation() {
    #expect(TailShadow.sameWords("Send it to the team.", "send it to the team"))
    #expect(TailShadow.sameWords("Wait, really?", "wait really"))
    #expect(!TailShadow.sameWords("Send it to the", "Send it to the team."))
    #expect(!TailShadow.sameWords("Send it to the team.", "Send it to the team. Okay."))
}

@Test func afterStopIsNilWhenTheMicrophoneIsNotWarm() async {
    let recorder = Recorder()
    #expect(await recorder.afterStop(seconds: 0.05) == nil)
}
