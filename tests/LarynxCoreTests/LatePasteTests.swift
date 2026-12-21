import AppKit
import Testing
@testable import LarynxCore

// A busy app can act on Larynx's ⌘V late. Whatever is on the clipboard at that moment is what it pastes, so it must
// still be the new words, not the clipboard from before (often the previous dictation).

@Test func aPasteTheAppHasNotTakenYetKeepsTheNewWordsOnTheClipboard() async throws {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    board.clearContents(); board.setString("Book the dentist for Tuesday.", forType: .string)
    let borrowed = Inserter.Borrowed(writing: "The invoice goes out on Friday.", to: board)
    borrowed.giveBack(after: Inserter.unseenPasteHold)
    try await Task.sleep(nanoseconds: 1_500_000_000)  // the app is busy and pastes now, 1.5 s after the ⌘V
    #expect(board.string(forType: .string) == "The invoice goes out on Friday.")
}

@Test func theOldClipboardComesBackOnceThePasteIsSeen() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    board.clearContents(); board.setString("Book the dentist for Tuesday.", forType: .string)
    let borrowed = Inserter.Borrowed(writing: "The invoice goes out on Friday.", to: board)
    borrowed.giveBack()
    #expect(board.string(forType: .string) == "Book the dentist for Tuesday.")
}

@Test func somethingCopiedMeanwhileIsNeverOverwritten() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    board.clearContents(); board.setString("Book the dentist for Tuesday.", forType: .string)
    let borrowed = Inserter.Borrowed(writing: "The invoice goes out on Friday.", to: board)
    board.clearContents(); board.setString("a link the user just copied", forType: .string)
    borrowed.giveBack()
    #expect(board.string(forType: .string) == "a link the user just copied")
}

@Test func onlyTheNewWordsCountAsArrived() {
    let before = "Notes: "
    let text = "The invoice goes out on Friday."
    #expect(Inserter.arrived(text, in: before + text, before: before))
    // The field changed, but to the old clipboard: the new words did not arrive.
    #expect(!Inserter.arrived(text, in: before + "Book the dentist for Tuesday.", before: before))
    // An editor that turns the spaces into non-breaking ones, or a line break into a space, still got the words.
    #expect(Inserter.arrived("The invoice goes\nout on Friday.", in: before + "The invoice\u{00A0}goes out on Friday.", before: before))
    // A field that was emptied (the message was sent) is not the words arriving.
    #expect(!Inserter.arrived(text, in: "", before: before))
}

/// Two dictations close together, the first never seen arriving: the clipboard from before both comes back, not the
/// first dictation's words.
@Test func aSecondPasteGivesBackTheClipboardFromBeforeTheFirst() {
    let board = NSPasteboard(name: NSPasteboard.Name("larynx-test-\(UUID())"))
    defer { board.releaseGlobally() }
    board.clearContents(); board.setString("Book the dentist for Tuesday.", forType: .string)
    let first = Inserter.Borrowed(writing: "The invoice goes out on Friday.", to: board)
    let second = Inserter.Borrowed(writing: "Ask Sam about the venue.", to: board)
    second.giveBack()
    first.giveBack()
    #expect(board.string(forType: .string) == "Book the dentist for Tuesday.")
}
