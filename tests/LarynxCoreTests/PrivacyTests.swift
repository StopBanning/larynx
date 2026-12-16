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
