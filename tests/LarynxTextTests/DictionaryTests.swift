import Testing
@testable import LarynxText

/// An entry that writes nothing would delete its word from every dictation, so it is refused.
@Test(arguments: ["", " ", "\n"]) func anEntryThatWritesNothingIsRefused(written: String) {
    #expect(throws: Dictionary.EntryError.self) { try Dictionary.check(heard: "report", written: written) }
}

@Test func anOrdinaryEntryIsAccepted() throws {
    try Dictionary.check(heard: "lynx", written: "Larynx")
}

@Test func anEntryWithNoHeardWordIsRefused() {
    #expect(throws: Dictionary.EntryError.self) { try Dictionary.check(heard: " ", written: "Larynx") }
}
