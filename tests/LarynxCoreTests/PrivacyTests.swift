import Carbon
import Testing
@testable import LarynxCore

/// Secure Input on (a password field has focus somewhere) makes a dictation private, whatever app is in front.
/// The test turns Secure Input on for this process only, for a moment, and always turns it off again.
@Test func secureInputMakesADictationPrivate() {
    EnableSecureEventInput()
    defer { DisableSecureEventInput() }
    #expect(Privacy.isPrivate(app: nil))
}

/// A field that doesn't answer in time can't be told from a password field, so its words are not kept.
@Test func aFieldThatDoesNotAnswerInTimeCountsAsPrivate() {
    #expect(Privacy.isSecret(role: .is("AXSecureTextField"), subrole: .is(nil)))
    #expect(Privacy.isSecret(role: .is("AXTextField"), subrole: .is("AXSecureTextField")))
    #expect(Privacy.isSecret(role: .noAnswer, subrole: .is(nil)))
    #expect(Privacy.isSecret(role: .is("AXTextField"), subrole: .noAnswer))
    #expect(!Privacy.isSecret(role: .is("AXTextArea"), subrole: .is(nil)))  // no subrole is a normal answer
    #expect(!Privacy.isSecret(role: .is(nil), subrole: .is(nil)))
}
