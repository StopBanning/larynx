import Foundation

/// File and code names written the way the project writes them. In AI apps, "user service.ts" becomes UserService.ts
/// and "slash joiner" becomes slashJoiner when that name is on screen (the window title, the field, recent dictations):
/// only the screen knows whether a project writes UserService.ts, user_service.ts or user-service.ts.
public enum CodeNames {
    /// Small words that also start ordinary phrases ("is enabled", "has value", "get started"): a name starting with
    /// one is never matched without its file extension, or "the toggle is enabled" would become "the toggle isEnabled".
    static let phraseWords: Set<String> = ["is", "has", "get", "set", "the", "and", "for", "not", "can", "did", "was",
        "are", "use", "add", "all", "any", "new", "old", "out", "on", "to", "do", "be", "of", "in", "my", "no", "with",
        "should", "will", "make", "show", "open", "load", "find", "run", "go", "let", "if", "at", "by", "or", "as"]

    /// Replaces spoken forms of the identifiers and file names in `names` with the names themselves. Names of one
    /// word change only with their extension ("tidy.swift" -> Tidy.swift); plain words are left alone.
    public static func apply(_ text: String, names: [String]) -> String {
        var s = text
        var done = Set<String>()
        for name in names.sorted(by: { $0.count > $1.count }) {
            guard let (words, ext) = spokenParts(name), done.insert(name.lowercased()).inserted else { continue }
            if ext == nil {
                guard words.count >= 2, !phraseWords.contains(words[0]), words.allSatisfy({ $0.count >= 2 }) else { continue }
            }
            let body = words.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "[\\s_\\-]?")
            let tail = ext.map { "\\." + NSRegularExpression.escapedPattern(for: $0) } ?? ""
            let pattern = "(?i)(?<![\\w./\\-])" + body + tail + "(?![\\w\\-]|\\.\\w)"
            s = s.replacingOccurrences(of: pattern, with: NSRegularExpression.escapedTemplate(for: name), options: .cached)
        }
        return s
    }

    /// "UserService.ts" -> (["user", "service"], "ts"); "slash_joiner" -> (["slash", "joiner"], nil). Nil for
    /// anything that isn't a name: plain words, sentences, paths.
    static func spokenParts(_ name: String) -> ([String], String?)? {
        var base = Substring(name), ext: String?
        if let dot = name.lastIndex(of: "."), dot != name.startIndex {
            let e = name[name.index(after: dot)...]
            guard !e.isEmpty, e.count <= 5, e.allSatisfy({ $0.isLetter }) else { return nil }
            ext = String(e)
            base = name[..<dot]
        }
        guard base.count >= 3, base.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }),
              base.first?.isLetter == true else { return nil }
        var words: [String] = [], current = ""
        let chars = Array(base)
        for (i, c) in chars.enumerated() {
            if c == "_" || c == "-" { if !current.isEmpty { words.append(current) }; current = ""; continue }
            if !current.isEmpty, c.isUppercase {
                let prev = chars[i - 1]
                let nextLower = i + 1 < chars.count && chars[i + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextLower) { words.append(current); current = "" }
            }
            current.append(c)
        }
        if !current.isEmpty { words.append(current) }
        words = words.map { $0.lowercased() }
        // A name of one word without an extension is a plain word ("Session"), not something to match.
        guard words.count >= 2 || ext != nil else { return nil }
        return (words, ext)
    }
}
