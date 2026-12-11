import Foundation

/// The after-release shadow test (Dec 11): compares two transcripts of one dictation by their words alone.
public enum TailShadow {
    /// The same words, ignoring capitals and punctuation ("Sorry, sorry." and "sorry sorry" are the same).
    public static func sameWords(_ a: String, _ b: String) -> Bool { words(a) == words(b) }

    static func words(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { $0.isWhitespace }).map { $0.filter { $0.isLetter || $0.isNumber } }.filter { !$0.isEmpty }
    }
}
