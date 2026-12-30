import Foundation

/// A dictation split into words that can be put back exactly, and the test a proposed cut must pass.
/// The splitting is adapted from Hex (github.com/anomalyco/hex, MIT, © 2026 Christopher Langton; packaging/HEX-LICENSE.txt):
/// the model was trained on words split this way. The test for a cut is Larynx's own.
struct RestartText {
    private struct Atom { var core: String; var gap: String }
    private let leading: String
    private let atoms: [Atom]

    init(_ text: String) {
        let s = Array(text.unicodeScalars)
        func string(_ r: Range<Int>) -> String { var v = String.UnicodeScalarView(); v.append(contentsOf: s[r]); return String(v) }
        func space(_ i: Int) -> Bool { s[i].properties.isWhitespace }
        func dash(_ i: Int) -> Bool { s[i] == "\u{2014}" || s[i] == "\u{2013}" }
        func hyphens(_ i: Int) -> Bool { i + 1 < s.count && s[i] == "-" && s[i + 1] == "-" }
        var at = s.indices.first { !space($0) } ?? s.count
        leading = string(0..<at)
        var built: [Atom] = []
        while at < s.count {
            let start = at
            var end = at
            while end < s.count, !space(end) { end += 1 }
            let token = string(start..<end)
            if token.contains("://") || token.contains("@") || token.hasPrefix("--") { at = end }  // links, addresses, flags
            else { repeat { at += 1 } while at < end && !dash(at) && !hyphens(at) }
            let coreEnd = at
            while at < s.count {
                if space(at) || dash(at) { at += 1 } else if at == coreEnd, hyphens(at) { at += 2 } else { break }
            }
            built.append(Atom(core: string(start..<coreEnd), gap: string(coreEnd..<at)))
        }
        atoms = built
    }

    var words: [String] { atoms.map(\.core) }
    /// What the model reads: each word with the dash that follows it.
    var modelWords: [String] {
        atoms.map { atom in
            var gap = atom.gap
            while let last = gap.unicodeScalars.last, last.properties.isWhitespace { gap.unicodeScalars.removeLast() }
            return atom.core + gap
        }
    }

    /// The text without those of `cuts` that are true restarts, or nil when none is.
    func cutting(_ cuts: [Range<Int>]) -> String? {
        let taken = cuts.filter(isRestart)
        guard !taken.isEmpty else { return nil }
        var kept = atoms
        for range in taken where range.upperBound < atoms.count {
            // The word after the cut takes over the capital (or its absence) of the one it replaces.
            let first = atoms[range.lowerBound].core, next = atoms[range.upperBound].core
            let sameWord = Self.stem(first) == Self.stem(next)
            let opens = range.lowerBound == 0 || Self.endsSentence(atoms[range.lowerBound - 1])
            if first.first?.isUppercase == true, sameWord || opens { kept[range.upperBound].core = next.prefix(1).uppercased() + next.dropFirst() }
            else if first.first?.isLowercase == true, sameWord { kept[range.upperBound].core = next.prefix(1).lowercased() + next.dropFirst() }
        }
        let dropped = Set(taken.flatMap { Array($0) })
        return leading + kept.indices.filter { !dropped.contains($0) }.map { kept[$0].core + kept[$0].gap }.joined()
    }

    /// Most words a cut may hold. Longer ones are where a wrong cut costs most.
    static let longestCut = 6

    /// The model also cuts fillers and words it finds needless ("I like really spicy food"). A cut is taken only when it
    /// is a restart: its first word is said again within the two words after it ("we could, we should"). Never one that
    /// holds a "not", a number, a name in code or a hyphenated word, nor a repeat that sounds meant: a word with weight
    /// said again after a pause ("loud, loud"), or "that that".
    func isRestart(_ cut: Range<Int>) -> Bool {
        guard !cut.isEmpty, cut.count <= Self.longestCut, cut.lowerBound >= 0, cut.upperBound < atoms.count,
              !atoms[cut].contains(where: { Self.mustStay($0.core) || $0.gap.contains("\n") }) else { return false }
        let first = Self.stem(atoms[cut.lowerBound].core)
        guard !first.isEmpty, atoms[cut.upperBound...].prefix(2).contains(where: { Self.stem($0.core) == first }) else { return false }
        if cut.count == 1, first == "that" { return false }
        let said = atoms[cut].map { Self.bare($0.core) }
        let unit = Set(said).count == 1 ? 1 : said.count  // "rain, rain, rain" is one word three times
        guard said.prefix(unit) == atoms[cut.upperBound...].prefix(unit).map({ Self.bare($0.core) })[...],
              let mark = atoms[cut.upperBound - 1].core.last, ",.?!;:".contains(mark) else { return true }
        // Small words said twice around a pause are a stumble ("he, he left"); a full stop after two of them is not.
        return said.allSatisfy(Self.small.contains) && (said.count == 1 || !".?!".contains(mark))
    }

    private static let small: Set<String> = [
        "i", "you", "he", "she", "it", "we", "they", "i'm", "you're", "he's", "she's", "it's", "we're", "they're",
        "the", "a", "an", "my", "your", "his", "her", "its", "our", "their", "this", "there", "and", "but", "or", "if", "because", "when", "as",
        "to", "of", "in", "on", "at", "for", "from", "with", "am", "is", "was", "are", "were", "be", "have", "has", "had",
        "do", "does", "did", "can", "could", "will", "would", "should", "might",
    ]

    private static let stays: Set<String> = ["like", "no", "not", "never", "none", "nothing", "nobody", "cannot", "neither", "nor", "without"]

    private static func mustStay(_ word: String) -> Bool {
        let bare = bare(word)
        if stays.contains(bare) || bare.hasSuffix("n't") { return true }
        if word.contains(where: { $0.isNumber || "@/\\_`".contains($0) }) { return true }
        let inner = word.drop { !$0.isLetter }
        let core = String(inner.reversed().drop { !$0.isLetter }.reversed())
        if core.contains("-") || core.contains(".") { return true }  // ex-employer, README.md
        return zip(core, core.dropFirst()).contains { $0.isLowercase && $1.isUppercase }  // useState
    }

    static func bare(_ word: String) -> String {
        word.lowercased().replacingOccurrences(of: "\u{2019}", with: "'").filter { $0.isLetter || $0.isNumber || $0 == "'" }
    }
    /// "it's" and "it" open the same thing said twice.
    private static func stem(_ word: String) -> String { String(bare(word).prefix { $0 != "'" }) }

    private static func endsSentence(_ atom: Atom) -> Bool {
        atom.gap.contains("\n") || (atom.core.last { !"\"')\u{201D}\u{2019}".contains($0) }.map { ".?!".contains($0) } ?? false)
    }
}
