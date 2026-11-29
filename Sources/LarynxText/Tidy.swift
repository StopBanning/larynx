import Foundation

/// How much to polish, chosen from the app you are dictating into.
/// How the text should read. `CleanupMode` is where it is going (an AI chat, a message, an
/// email); the style is the register. Casual is everything Larynx did before; professional also removes what you'd
/// leave out when writing to a client: discourse fillers, "dude", swearing used for emphasis, spoken forms like
/// "gonna", and turns spoken lists into real ones.
/// Texting is casual written the way people text: sentences start lowercase and the last full stop goes ("sounds
/// good, see you at 7"). Names, "I" and acronyms keep their capitals.
public enum Style: String, Codable, Sendable, CaseIterable {
    case casual, professional, texting
}

/// How hard to look for stutters. `normal` is what every rule has to pass: checked on outside speech as well as the
/// dictations it came from. `strong` adds patterns from one speaker with a stutter that are right for that speaker but
/// could now and then cut a word someone else meant; it is off unless the user turns it on.
public enum StutterCleanup: String, Codable, Sendable, CaseIterable {
    case normal, strong
}

public enum CleanupMode: String, Codable, Sendable {
    /// AI chats, terminals, code editors: the model reading it doesn't care about polish. Light tidy, no added period.
    case ai
    /// Mail, Slack, Messages, Notes: text a person reads. Tidy, capitalize, end with punctuation.
    case correspondence
    /// Everything else: tidy and capitalize.
    case standard
    /// Mail apps: like correspondence, plus email layout (greeting and sign-off on their own lines).
    case email

    /// Text a person reads: ends like a sentence.
    public var isForPeople: Bool { self == .correspondence || self == .email }

    static let aiApps: Set<String> = [
        "com.anthropic.claudefordesktop", "com.openai.chat", "com.automatedworkflow.locust",
        "com.todesktop.230313mzl4w4u92", "com.microsoft.VSCode", "dev.zed.Zed", "com.apple.dt.Xcode",
        "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
    ]
    static let emailApps: Set<String> = ["com.apple.mail", "com.microsoft.Outlook", "com.readdle.smartemail-Mac",
                                         "com.superhuman.electron", "it.bloop.airmail2"]
    static let correspondenceApps: Set<String> = [
        "com.tinyspeck.slackmacgap", "com.apple.MobileSMS",
        "net.whatsapp.WhatsApp", "ru.keepcoding.Telegram", "com.hnc.Discord", "com.apple.Notes",
        "com.microsoft.teams2", "notion.id", "com.apple.iWork.Pages", "com.microsoft.Word",
    ]

    public static func forApp(bundleID: String?) -> CleanupMode {
        guard let id = bundleID else { return .standard }
        if aiApps.contains(id) { return .ai }
        if emailApps.contains(id) { return .email }
        if correspondenceApps.contains(id) { return .correspondence }
        return .standard
    }


}

/// Rule-based tidy-up: instant, and it never rewrites a real word.
public enum Tidy {
    static let fillers = "(?:u+m+|u+h+m*|e+r+m+|h+m+)"
    /// Words people stutter on. Doubles of other words ("very very", "had had", "that that", "no no") are left alone.
    static let stutterWords = "the|a|an|to|i|we|you|it|is|and|of|in|on|for|my|our|can|so|but|or|if|he|she|they|this|at|with|be|"
        + "some|which|until|would|are|as|just|keep|i'm|i'll|i've|it's|don't|let's|we're|you're|that's"
    // MARK: Email layout

    static let greetings = "Hi|Hey|Hello|Dear|Good morning|Good afternoon|Good evening|Morning|Afternoon"
    static let signOffs = "Thanks|Thank you|Thanks so much|Many thanks|Best|Best regards|Kind regards|Regards|Cheers|Talk soon|Sincerely|All the best|Warmly"

    /// Mail layout: "Hi Sam, thanks for…" → "Hi Sam,\n\nThanks for…"; "…tomorrow. Thanks, Colin." →
    /// "…tomorrow.\n\nThanks,\nColin". A greeting needs more text after it; a sign-off needs a name after it, so
    /// "Thanks for the help." stays a sentence.
    static func emailLayout(_ text: String) -> String {
        var s = text
        s = s.replacingOccurrences(of: "^((?:\(greetings))(?:\\s+[A-Z][\\w'-]*){0,3})[,.!]?\\s+(?=\\S)", with: "$1,\n\n", options: .cached)
        s = s.replacingOccurrences(of: "(?<=[.!?])\\s+((?:\(signOffs))(?: [a-z]+)?)[,.!]?\\s+([A-Z][\\w'-]*(?:\\s+[A-Z][\\w'-]*)?)[.!]?$",
                                   with: "\n\n$1,\n$2", options: .cached)
        return s
    }

    /// Ends in a sign-off and a name on its own line: no full stop after the name.
    static func emailSignedOff(_ text: String) -> Bool {
        text.range(of: "\n(?:\(signOffs))(?: [a-z]+)?,\n[^\n]+$", options: .cached) != nil
    }

    // MARK: Shadow rules

    /// Experimental rules that run on every dictation but change nothing: each proposal is recorded in history as a
    /// `shadow:<name>` step, and `larynx mine --shadow` lists them. A rule moves into `apply` once its proposals on
    /// real dictations have been read and are right (every risky rule goes through here first).
    public static let shadowRules: [(name: String, apply: (String) -> String)] = [
        ("spoken-list", spokenList),
        ("counted-list", countedList),
        ("spoken-punctuation", spokenPunctuation),
    ]

    /// "Send it tomorrow question mark" -> "Send it tomorrow?": a punctuation name said right after a word becomes
    /// the mark. Not after a determiner or number ("the period of time", "a comma", "two colons"), and only where the
    /// name ends the phrase (end, or another mark or word follows it).
    static func spokenPunctuation(_ text: String) -> String {
        let marks: [(String, String)] = [("question mark", "?"), ("exclamation mark", "!"), ("exclamation point", "!"),
                                         ("full stop", "."), ("period", "."), ("comma", ","), ("semicolon", ";"), ("colon", ":")]
        var s = text
        for (name, mark) in marks {
            let pattern = "(?i)(?<![\\w'])(?!(?:the|a|an|this|that|one|two|three|every|each|no)\\s)([A-Za-z0-9']+)[,.]?\\s+" + name + "[.,!?]?(?=\\s|$)"
            s = s.replacingOccurrences(of: pattern, with: "$1" + mark, options: .cached)
        }
        return s
    }

    /// "extension slash plugin" -> "extension/plugin", "and slash or" -> "and/or", "example.com slash docs" ->
    /// "example.com/docs": "slash" said between two ordinary words joins them. It stays a word where it is one: after
    /// "the", "a" or a pronoun ("the slash command", "we slash prices"), after a verb that names it ("use slash
    /// help", "speaking out slash"), and before "the", a pronoun or a helping verb ("slash should be"). Nov 28: of 7
    /// uses of "slash" in 4,507 real dictations this joins the 2 joiners and leaves the other 5 as said.
    static func slashJoiner(_ text: String) -> String {
        let notBefore: Set<String> = ["the", "a", "an", "this", "that", "these", "those", "my", "your", "our", "their", "its",
            "i", "you", "we", "they", "it", "he", "she", "can", "could", "will", "would", "should", "must", "may", "might",
            "to", "gonna", "wanna", "gotta", "do", "does", "did", "use", "type", "typed", "run", "hit", "press", "try", "say",
            "said", "saying", "call", "called", "write", "out", "forward", "back", "double", "word"]
        let notAfter: Set<String> = ["the", "a", "an", "this", "that", "these", "those", "my", "your", "our", "their", "its",
            "it", "them", "him", "us", "me", "you", "is", "was", "are", "were", "be", "been", "should", "will", "would",
            "can", "could", "must", "may", "might", "through", "off", "down", "at"]
        guard let regex = try? NSRegularExpression(pattern: "(?<![\\w./'])([\\w.']*\\w)\\s+[Ss]lash\\s+([\\w']+)(?![\\w'])") else { return text }
        var s = text
        var changed = true
        while changed {
            changed = false
            let ns = s as NSString
            for m in regex.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
                let left = ns.substring(with: m.range(at: 1)), right = ns.substring(with: m.range(at: 2))
                let lastWord = left.split(separator: ".").last.map { $0.lowercased() } ?? ""
                guard left.contains(".") || !notBefore.contains(lastWord), !notAfter.contains(right.lowercased()),
                      left.lowercased() != "slash", right.lowercased() != "slash" else { continue }
                s = (s as NSString).replacingCharacters(in: m.range, with: left + "/" + right)
                changed = true
                break
            }
        }
        return s
    }

    /// "There are three things I want from you. I want you to provide the report, get it back, ship it off." An
    /// announced count followed by exactly that many comma-separated items (each two words or more) becomes a
    /// numbered list. A lead-in shared by the items ("I want you to") stays above the list.
    static func countedList(_ text: String) -> String {
        let counts = ["two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "2": 2, "3": 3, "4": 4, "5": 5, "6": 6]
        guard let m = text.range(of: "(?i)\\b(two|three|four|five|six|[2-6])\\s+(?:\\w+\\s+)?(things|steps|items|points|tasks|questions|ideas|options)\\b[^.:!?]*[.:]",
                                 options: .cached),
              let countWord = text[m].split(separator: " ").first,
              let n = counts[countWord.lowercased()] else { return text }
        let intro = String(text[..<m.upperBound])
        var body = String(text[m.upperBound...]).trimmingCharacters(in: .whitespaces)
        // The items run to the end of the next sentence.
        var after = ""
        if let end = body.range(of: "[.!?](\\s|$)", options: .cached) {
            after = String(body[end.upperBound...]); body = String(body[..<end.lowerBound])
        }
        var lead = ""
        if let l = body.range(of: "^(?i)(?:I want you to|I need you to|you need to|we need to|we should|please|you should)\\s+", options: .cached) {
            lead = String(body[l]).trimmingCharacters(in: .whitespaces); body = String(body[l.upperBound...])
        }
        let items = body.replacingOccurrences(of: ",?\\s+and\\s+(?=[^,]*$)", with: ", ", options: .cached)
            .components(separatedBy: ", ").map { $0.trimmingCharacters(in: .whitespaces) }
        guard items.count == n, items.allSatisfy({ $0.split(separator: " ").count >= 2 }) else { return text }
        let list = items.enumerated().map { "\($0.offset + 1). " + $0.element.prefix(1).uppercased() + $0.element.dropFirst() }
        var out = intro.trimmingCharacters(in: .whitespaces)
        if !lead.isEmpty { out += " " + lead + ":" }
        out += "\n" + list.joined(separator: "\n")
        let rest = after.trimmingCharacters(in: .whitespaces)
        return rest.isEmpty ? out : out + "\n\n" + rest
    }

    /// "Number one, flights. Number two, hotels." / "First, flights, second, hotels" → a numbered list, one item per
    /// line. Needs at least two items in order starting at one; otherwise nothing changes.
    static func spokenList(_ text: String) -> String {
        let ordinals = ["one|first", "two|second", "three|third", "four|fourth", "five|fifth", "six|sixth"]
        var items: [String] = []
        var rest = Substring(text)
        var lead = ""
        for (n, words) in ordinals.enumerated() {
            // After the first item, "and three ask about..." counts too: an ordinal right after a sentence or comma,
            // with or without its own comma, takes the "and" before it along.
            let pattern = n == 0
                ? "(?i)(?:^|(?<=[.,;:!?])\\s+|\\s+)(?:number\\s+)?(?:\(words))[,.:]\\s+"
                : "(?i)(?:(?:^|(?<=[.,;:!?])\\s+|\\s+)(?:and\\s+)?(?:number\\s+)?(?:\(words))[,.:]\\s+|(?<=[.,;:!?])\\s+(?:and\\s+)?(?:number\\s+)?(?:\(words))\\s+(?=[a-z]))"
            guard let r = rest.range(of: pattern, options: .cached) else { break }
            if n == 0 { lead = String(rest[..<r.lowerBound]) } else { items.append(String(rest[..<r.lowerBound])) }
            rest = rest[r.upperBound...]
        }
        guard !items.isEmpty else { return text }
        items.append(String(rest))
        let clean = items.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ,;.")) }
        guard clean.allSatisfy({ !$0.isEmpty }) else { return text }
        let list = clean.enumerated().map { "\($0.offset + 1). " + $0.element.prefix(1).uppercased() + $0.element.dropFirst() }.joined(separator: "\n")
        let intro = lead.trimmingCharacters(in: .whitespaces)
        return intro.isEmpty ? list : intro + "\n" + list
    }

    /// A lone lowercase letter that starts a word said a little later: "we can b maybe borrow it"
    /// drops the "f". Not when it labels something ("plan b", "vitamin d", "the letter s") or the word follows at once
    /// ("the b branch").
    static func loneLetterRestarts(_ text: String) -> String {
        // A stutter heard as "b as b biking" / "h as half": the letter, an "as", and the word it starts. Not after a
        // label ("plan b as backup").
        var text = text
        if let stammer = Rx.cached(pattern: "(?<![\\w'.-])([b-hj-z])\\s+as\\s+(?:\\1\\s+)?(?=\\1[a-z]{2,})") {
            for m in stammer.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let whole = Range(m.range, in: text) else { continue }
                let before = text[..<whole.lowerBound].split(whereSeparator: \.isWhitespace).last
                    .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) } ?? ""
                if letterLabels.contains(before) { continue }
                text.removeSubrange(whole)
            }
        }
        guard let re = Rx.cached(pattern: "(?<![\\w'.-])([b-hj-z])\\s+((?:[\\w']+\\s+){1,2})(?=\\1[a-z])") else { return text }
        var s = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let letter = Range(m.range(at: 1), in: s) else { continue }
            let before = s[..<letter.lowerBound].split(whereSeparator: \.isWhitespace).last.map { $0.lowercased() } ?? ""
            if letterLabels.contains(before) { continue }
            guard let whole = Range(NSRange(location: m.range.location, length: m.range(at: 1).length + 1), in: s) else { continue }
            s.removeSubrange(whole)
        }
        return s
    }

    // MARK: Strong stutter cleanup

    /// Patterns that only run with `StutterCleanup.strong`: right for a speaker who stutters, too eager for everyone.
    static func strongStutters(_ text: String) -> String {
        var s = text
        // A cut-off word said twice with the same words after it, never finished: "and cle to cle to leave" ->
        // "and to leave". The fragment is not a word but starts one, so it was a word abandoned twice.
        if let re = Rx.cached(pattern: "(?i)(?<![\\w'-])([a-z]{2,6})\\s+((?:[\\w']+\\s+){0,2}[\\w']+)[,.]?\\s+\\1\\s+(?=\\2\\b)") {
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let whole = Range(m.range, in: s), let frag = Range(m.range(at: 1), in: s) else { continue }
                let word = String(s[frag])
                if BundledWordList.shared.contains(word) || !BundledWordList.shared.startsAWord(word) { continue }
                s.removeSubrange(whole)
            }
        }
        // A phrase of two or three words said twice in a row: "ride on a on a bike" -> "ride on a bike". (The normal rules
        // leave doubles of two-word phrases with no comma between them, because some are meant.)
        // Not one word said over and over ("row row row row"): that is meant.
        if let re = Rx.cached(pattern: "(?i)(?<![\\w'])((?:[\\w']+\\s+){1,2}[\\w']+)\\s+\\1(?![\\w'])") {
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let whole = Range(m.range, in: s), let first = Range(m.range(at: 1), in: s) else { continue }
                let phrase = String(s[first])
                let words = phrase.lowercased().split(separator: " ")
                if Set(words).count < 2 { continue }
                // "knocks and knocks and knocks", "and so on and so on": said again on purpose.
                if ["and", "or"].contains(words.last ?? "") || phrase.lowercased().hasSuffix("so on") { continue }
                let around = (s[..<whole.lowerBound].split(whereSeparator: \.isWhitespace).last.map(String.init) ?? "") + " " + s[whole]
                if around.range(of: "(?i)(?<![\\w'])([\\w']+)\\s+(?:and|or)\\s+\\1(?![\\w'])", options: .cached) != nil { continue }
                s.replaceSubrange(whole, with: phrase)
            }
        }
        return s
    }

    /// Strong stutter patterns that need the "uh" or "um" still in place, so they run before the fillers go:
    /// - a cut-off start, a filler, then within two words the word it starts: "it was apar uh apparently
    ///   fine" -> "it was apparently fine" (the start is no word);
    /// - a word, a filler, then a longer word it starts: "she will some um sometimes call" -> "she will sometimes call";
    /// and one that doesn't: a subject said again after a small word, "I just I can't" -> "I just can't".
    static func hesitatedRestarts(_ text: String) -> String {
        var s = text
        if let re = Rx.cached(pattern: "(?<![\\w'-])([a-z]{2,6})[,.]?\\s+\(fillers)[,.]?\\s+(?=[a-z])") {
            for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed() {
                guard let whole = Range(m.range, in: s), let frag = Range(m.range(at: 1), in: s) else { continue }
                let start = String(s[frag])
                let isWord = shortWords.contains(start) || BundledWordList.shared.contains(start)
                if !isWord && !BundledWordList.shared.startsAWord(start) { continue }
                let next = s[whole.upperBound...].split(whereSeparator: \.isWhitespace).prefix(3)
                    .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
                // The word it starts: exactly, or (for a start that is no word, which the speech model may have
                // misheard: "apar" for "appar-") nearly, with the same first letter.
                guard let k = next.firstIndex(where: { word in
                    guard word.count >= start.count + 2 else { return false }
                    if word.hasPrefix(start) { return true }
                    return !isWord && word.first == start.first && LetterSimilarity.ratio(start, String(word.prefix(start.count + 1))) >= 0.8
                }) else { continue }
                // A word or two in between: only a start that is no word. Right before the word: a real word too, if it
                // has four letters or more ("some um sometimes"); "to um today", "an um answer" are left alone.
                if isWord && (k > 0 || start.count < 4) { continue }
                s.removeSubrange(whole)
            }
        }
        s = s.replacingOccurrences(of: "(?i)(?<![\\w'])(i|we|you|they|he|she)\\s+(just|really|actually|also|still|never|always|honestly)\\s+\\1\\s+(?!know\\b|mean\\b|think\\b|guess\\b)(?=[a-z])",
                                   with: "$1 $2 ", options: .cached)
        return s
    }

    /// Words before a lone letter that make it a label, not a stumble: "plan b", "vitamin d", "press k".
    static let letterLabels: Set<String> = ["plan", "vitamin", "letter", "option", "grade", "type", "class", "section", "part",
        "step", "row", "column", "size", "model", "version", "level", "tier", "group", "team", "line", "the", "a", "press", "hit",
        "tap", "key", "and", "or"]

    /// A lone lowercase letter right before a word it starts: "that k kids" -> "that kids", "nearly t ten" -> "nearly
    /// ten". Not "a" or "I", not a capital, and not a label ("plan b because", "the c code").
    static func letterRestarts(_ text: String) -> String {
        // The letter may be said more than once: "used d d dictation" -> "used dictation".
        guard let re = Rx.cached(pattern: "(?<![\\w'.-])([b-hj-z])(?:\\s+\\1)*\\s+(?=\\1[a-z]{2,})") else { return text }
        var s = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(m.range, in: s) else { continue }
            let before = s[..<whole.lowerBound].split(whereSeparator: \.isWhitespace).last
                .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) } ?? ""
            if letterLabels.contains(before) { continue }
            s.removeSubrange(whole)
        }
        return s
    }

    /// Verbs a speaker restarts a sentence with ("I went to the, I drove"); "I phone", "I beam" are not restarts.
    static let restartVerbs = "[a-z]+ed|drove|went|was|think|thought|want|need|have|had|got|get|said|say|mean|guess|told|saw|see|did|do|don't|didn't|put|took|take|made|make|can|could|will|would|just|really|also|bought|came|come|left|ran|found|know|knew|love|like|wanna|gotta|gonna"
    /// Small words a speaker goes back to when correcting the next word ("from your uh from our", "the cat um the dog").
    static let restartWords = "from|to|in|on|at|for|with|of|about|into|the|a|an|my|your|our|their|his|her|this|that"
    static let joinerPreps = "to|at|of|for|with|from|about"
    static let joinerWords = "the|a|an|and|but|or|my|your|our|their"
    /// What may follow "on," / "in," when the comma is a leftover: a determiner, a number, or a capitalized name.
    static let clauseFollowers = "(?:(?i:the|a|an|my|your|our|their|his|her|its)\\b|\\d|(?i:one|two|three|four|five|six|seven|eight|nine|ten)\\b|(?!I\\b|I')[A-Z])"
    /// The subject of a new clause, after which "is," keeps its comma.
    static let clauseStarts = "(?i:i|i'm|i'll|i've|i'd|we|we're|we'll|you|you're|they|they're|he|she|it|it's|there|there's|that's|this|let's|so|then|because|'cause|honestly|actually|okay|ok)\\b"
    /// Words after a comma that close or tag a phrase ("come along with, okay?"); the comma before them is real.
    static let tagWords = "(?i:okay|ok|right|yeah|yes|though|too|honestly|man|dude|bro|then|please|lol)\\b"
    /// Words that open a new phrase. A preposition that ends its own phrase ("what we argued about, without
    /// shouting", "the friend I came with, and her sister") keeps the comma before them.
    static let phraseOpeners = "(?i:without|and|but|or|so|because|if|when|while|since|unless|which|who|where|before|after|"
        + "until|although|whereas|instead|plus|not|even|except|like|just)\\b"

    /// Placeholders for spoken "new line" / "new paragraph" while the rules run (not letters, not whitespace).
    static let lineMark = "\u{E000}", paragraphMark = "\u{E001}"
    /// Joins the copies of a chant ("No way, no way, no way.") so the repeat rules leave it; removed before the end.
    static let chantMark = "\u{2060}"

    public static func apply(_ text: String, mode: CleanupMode, style: Style = .casual, keepSwearing: Bool = false,
                             stutter: StutterCleanup = .normal) -> String {
        var s = text
        // 0a. "New paragraph." / "new line," said as its own phrase between sentence boundaries ("A new line of
        // shoes" stays). Marked now, turned into line breaks after the spacing rules.
        s = s.replacingOccurrences(of: "(?i)(^|[.!?,;:]\\s*)new paragraph[.,!?:;]*(?=\\s|$)", with: "$1 \(paragraphMark) ", options: .cached)
        s = s.replacingOccurrences(of: "(?i)(^|[.!?,;:]\\s*)new line[.,!?:;]*(?=\\s|$)", with: "$1 \(lineMark) ", options: .cached)
        // 0. A phrase restarted after a filler: "from your uh from our shared drive" -> "from our shared drive". The small
        // word said again right after the "uh" marks where the speaker started over; only one word is dropped with it.
        s = s.replacingOccurrences(of: "(?i)\\b(\(restartWords))\\s+[\\w']+,?\\s+(?:\(fillers)|er|ah)[,.]?\\s+(?=\\1\\s+\\w)", with: "",
                                   options: .cached)
        // 0b. "I, uh, pressed that": the comma after a subject pronoun was only the pause before the filler.
        s = s.replacingOccurrences(of: "\\b(I|[Ww]e|[Yy]ou|[Tt]hey|[Hh]e|[Ss]he),\\s*(?i:\(fillers))[,.]?\\s+(?=[a-z])", with: "$1 ",
                                   options: .cached)
        // 0c. Strong stutter cleanup that needs the fillers still there ("the deli um delivery").
        if stutter == .strong { s = hesitatedRestarts(s) }
        // 1. Leftover fillers, with the comma that came with them.
        s = s.replacingOccurrences(of: "(?i)(^|[\\s,])\(fillers)[,.]?(?=\\s|$)", with: "$1", options: .cached)
        // 1b. "er", "ah", "eh" in the middle of a sentence are hesitations ("the total is, er, about"). Lowercase only,
        // so "the ER was packed" stays, and never at the start ("Ah, I see").
        s = s.replacingOccurrences(of: "(?<=[A-Za-z0-9])(?:,?\\s+(?:er|ah|eh)(?=[,.\\s]|$))+[,]?", with: "", options: .cached)
        // 1b2. "The total is, are, about": "er" heard as "are" between commas after "is"/"was", which is never grammar.
        s = s.replacingOccurrences(of: "(?<=\\b(?:is|was|Is|Was)),\\s+are,(?=\\s)", with: ",", options: .cached)
        // "a the keys": a hesitation heard as "a" before "the".
        s = s.replacingOccurrences(of: "\\b[Aa]n?\\s+(?=the\\b)", with: "", options: .cached)
        // A leading "Ah," is a hesitation too when the speaker keeps hesitating ("Ah, I uh need uh the keys");
        // on its own it is a reaction and stays ("Ah, I see").
        if text.range(of: "(?i)\\b(?:uh|um|ah|er)\\b.*\\b(?:uh|um|ah|er)\\b.*\\b(?:uh|um|ah|er)\\b", options: .cached) != nil {
            s = s.replacingOccurrences(of: "^(?:Ah|Eh),?\\s+", with: "", options: .cached)
        }
        // "Hum," and "Ham," starting a sentence are "hmm" as the speech model hears it.
        s = s.replacingOccurrences(of: "(^|[.!?]\\s+)(?:Hum|Ham),\\s+", with: "$1", options: .cached)
        // 1c. "Aye, I, I": a stuttered "I" written as "Aye".
        s = s.replacingOccurrences(of: "(?i)(^|[.!?]\\s+)aye,?\\s+(?=i\\b)", with: "$1", options: .cached)
        // 1d. A false start: an unfinished clause ending on a small word, then the same speaker starts again.
        // "I went to the, I drove to the store" -> "I drove to the store". "I went to the store, I bought milk" stays.
        s = s.replacingOccurrences(of: "(?i)(^|[.!?]\\s+)(i|we|you|he|she|they|it)\\s+(?:[\\w']+\\s+){0,3}(?:the|a|an|to|of|for|with|in|on|at|and|my|your|our|their),\\s+(?=\\2\\b)",
                                   with: "$1", options: .cached)
        // Without the comma only after "the/a/my...": "I went to the I drove" (a determiner never comes before "I").
        s = s.replacingOccurrences(of: "(^|[.!?]\\s+)(I)\\s+(?:[\\w']+\\s+){0,3}(?:the|a|an|my|your|our|their)\\s+(?=I(?:'m|'ll|'ve|'d|\\s+(?:\(restartVerbs))\\b))",
                                   with: "$1", options: .cached)
        // 1d2. A clause dropped after "going to be"/"trying to" and started again with the same subject: "We're going to be
        // we're stuck in traffic" -> "We're stuck in traffic". The first part ends on a word that cannot end a clause.
        s = s.replacingOccurrences(of: "(?i)(^|[.!?,]\\s+)(i'm|i|we're|we|you're|they're|it's|i'll|we'll)\\s+(?:[\\w']+\\s+){0,3}(?:be|to)\\s+(?=\\2\\s+\\w)",
                                   with: "$1", options: .cached)
        // 1d3. A range said as two numbers: "15 20 minutes" -> "15 to 20 minutes" (the second larger, then a unit).
        s = numberRanges(s)
        // A clock time the speech model wrote with a dot: "opens at 8.30 tomorrow" -> "8:30". Only after a word that
        // introduces a time, with an hour of 1 to 12 and minutes under 60, and never before "percent" or a unit.
        s = s.replacingOccurrences(of: "(?i)(?<=\\b(?:at|by|until|till|around|before|after|from)\\s)(1[0-2]|[1-9])\\.([0-5]\\d)(?![\\d.,]\\d|\\s*(?:%|percent|per|times|miles|km|kg|pounds|dollars))\\b",
                                   with: "$1:$2", options: .cached)
        // 1e. A word cut off as the speaker starts the phrase again: "when we w when we finish" -> "when we when we finish"
        // (the repeat is removed next).
        s = cutOffRestarts(s)
        // 1e1. Stutter restarts: "Would sh would you" -> "Would you", "for the dict for the dictation" -> "for the
        // dictation", "sh should" -> "should".
        s = stutterRestarts(s)
        // 1e1b. A lone letter right before the word it starts: "that k kids" -> "that kids".
        s = letterRestarts(s)
        // 1e1c. A lone letter that starts a word said a little later: "walked o over to" -> "walked over to", "we w we
        // can" -> "we we can" (the repeat goes next). Ran in shadow first; its 13 proposals on real dictations were all right.
        s = loneLetterRestarts(s)
        // 1e1d. Strong stutter cleanup, only when turned on.
        if stutter == .strong { s = strongStutters(s) }
        // 1e2. A cut-off word the speech model writes with a hyphen ("J- yeah, just collaborate"). "pre- and post-war"
        // keeps its hyphen: before "and", "or" or "to" it is a word being shared, not a word abandoned.
        s = s.replacingOccurrences(of: "(?<![\\w-])[A-Za-z]{1,4}-\\s+(?!(?:and|or|to)\\b)(?=\\w)", with: "", options: .cached)
        // 2. Words repeated as a false start: "we could, we could maybe" and "at the, the place". Until nothing changes,
        // so a stumble said three times ("we could, we could, we could try") ends as one copy, not two. A phrase said three
        // or more times that ends its sentence ("No way, no way, no way.") is meant, and is marked so this leaves it.
        // 1f. "you know" as a filler, in every style: "it's, you know, fine", "But you know, it works". Before the
        // repeat rules, so "it's you know, it's fine" ends as one "it's".
        s = fillerYouKnow(s)
        s = markChants(s)
        var before = ""
        while before != s {
            before = s
            s = s.replacingOccurrences(of: "(?i)\\b(\\w+(?:\\s+\\w+){1,2}),\\s+\\1\\b", with: "$1", options: .cached)
        }
        s = repeatedPhrases(s)
        s = restartedAroundAside(s)
        var previous = ""
        while previous != s {  // "I, I, I think" needs two passes
            previous = s
            s = s.replacingOccurrences(of: "(?i)\\b(\(stutterWords)),?\\s+\\1\\b(?!\\s+know\\b)", with: "$1", options: .cached)  // "tell you, you know" keeps both
        }
        // 2a. Any word said twice in a row is a stutter ("please add add oat milk"), except the doubles that are meant:
        // "that that", "had had", emphasis ("really really"), set phrases ("bye bye") and numbers ("two two" in a code).
        s = doubledWords(s)
        // 2a2. False starts the speech model wrote as real words: "the memo the mum the momentum" -> "the momentum".
        s = soundedOutStarts(s)
        // 2b. A correction said out loud: "send it to Maria, no, send it to Priya", "starts at six, sorry, at seven",
        // "for four, I mean five people". The words after the cue restart something said earlier in the sentence (keep
        // the restart), or replace a word of the same kind just before the cue (a day, a month, a number).
        s = cuedCorrections(s)
        s = sameKindCorrections(s)
        // 2c. A question restarted with a different opener: "can you could you take a look" -> "could you take a look".
        s = s.replacingOccurrences(of: "(?i)\\b(?:\(questionOpeners))\\s+(?:you|i|we),?\\s+(?=(?:\(questionOpeners))\\s+(?:you|i|we)\\b)",
                                   with: "", options: .cached)
        // 2d. "like" as filler between a form of "be" and an intensifier: "was like really big". "I like really spicy food" stays.
        s = s.replacingOccurrences(of: "(?i)\\b(was|is|are|were|it's|that's|they're|we're|you're|i'm)\\s+like,?\\s+(?=(?:really|so|very|super|totally|pretty|literally)\\b)",
                                   with: "$1 ", options: .cached)
        // 2e. Trailing off: a sentence can't end on "and", "but" or "or" ("I'll call you later and, um.").
        let trailed = s.replacingOccurrences(of: "(?i)[\\s,.]+(?:and|but|or|an)[\\s,.]*$", with: "", options: .cached)
        if trailed != s, !trailed.isEmpty { s = trailed + (mode == .ai ? "" : ".") }
        // 2f. Spoken code: case commands, file names, acronyms.
        s = CodeWords.apply(s)
        // 2f1. "word slash word" -> "word/word" (Nov 28).
        s = slashJoiner(s)
        // 2f. "like" as a filler, only where it cannot be the verb or a comparison.
        s = fillerLike(s)
        // 2g. The professional style's extra cleanup. In the AI mode, the part of it that is only noise
        // ("you know", "I mean", filler "like") runs in casual too: AI mode cleans noise, not voice.
        if style == .professional { s = professional(s, keepSwearing: keepSwearing) }
        else if mode == .ai { s = professional(s, keepSwearing: true, voice: false) }
        // 3. Commas stranded after small words where a filler used to be: "meet on, Thursday".
        // "on" and "in" also end phrasal verbs ("Hold on, I'll check", "Log in, then click save", "come in, sit down"),
        // so they lose the comma only before a determiner, a number or a capitalized name.
        s = s.replacingOccurrences(of: "(?i)\\b(\(joinerPreps)),\\s+(?!\(tagWords))(?!\(phraseOpeners))(?=\\w)", with: "$1 ", options: .cached)
        s = s.replacingOccurrences(of: "(?i)\\b(\(joinerWords)),\\s+(?!\(tagWords))(?=\\w)", with: "$1 ", options: .cached)
        s = s.replacingOccurrences(of: "\\b([Oo]n|[Ii]n),\\s+(?=\(clauseFollowers))", with: "$1 ", options: .cached)
        // "The thing is, we need more time": a be-verb keeps its comma before a new clause's subject.
        s = s.replacingOccurrences(of: "\\b([Ii]s|[Ww]as|[Aa]re|[Ww]ere|[Bb]e),\\s+(?!\(clauseStarts))(?=\\w)", with: "$1 ",
                                   options: .cached)
        // 3b. "if, Opus did it": a comma after "if" is a pause, not punctuation, unless it opens an aside ("if, say, it rains").
        s = s.replacingOccurrences(of: "(?i)\\bif,\\s+(?!(?:\(ifAsides))\\b)", with: "if ", options: .cached)
        // 4. Spacing and doubled punctuation.
        s = s.replacingOccurrences(of: "\\s*,\\s*,+", with: ",", options: .cached)
        s = s.replacingOccurrences(of: "\\s+([,!?;:]|\\.(?![A-Za-z]))", with: "$1", options: .cached)  // but not ".env"
        s = s.replacingOccurrences(of: "^[\\s,.;:]+", with: "", options: .cached)
        s = s.replacingOccurrences(of: "[ \\t]{2,}", with: " ", options: .cached)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        // 4c. Spoken breaks become real ones. A paragraph after a sentence that didn't end gets its full stop.
        if s.contains(lineMark) || s.contains(paragraphMark) {
            let endsSentence = mode == .ai ? "" : "."
            s = s.replacingOccurrences(of: "(?<=[A-Za-z0-9])[,;:]?\\s*\(paragraphMark)", with: endsSentence + paragraphMark, options: .cached)
            s = s.replacingOccurrences(of: "[,;:]?\\s*\(paragraphMark)\\s*", with: "\n\n", options: .cached)
            s = s.replacingOccurrences(of: "[,;:]?\\s*\(lineMark)\\s*", with: "\n", options: .cached)
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if mode == .email { s = emailLayout(s) }
        // 4b. A dictation never ends on a comma or semicolon ("...pack the bags for the trip,"): end it the way the mode ends
        // a trailed-off sentence (step 2e).
        if let last = s.last, last == "," || last == ";" {
            let cut = String(s.dropLast()).trimmingCharacters(in: .whitespaces)
            if !cut.isEmpty { s = cut + (mode == .ai ? "" : ".") }
        }
        s = s.replacingOccurrences(of: chantMark, with: "")
        guard !s.isEmpty else { return s }
        // 4d. "i'll" and a lone "i" are "I'll" and "I". Not in code: "for i in items", "i++", "a[i]".
        s = s.replacingOccurrences(of: "(?<![\\w'])i(?='(?:m|ll|ve|d)\\b)", with: "I", options: .cached)
        s = s.replacingOccurrences(of: "(?<![\\w'.\\-/$\\[(])(?<!for )i(?=\\s+(?!in\\b)[a-z]{2,})", with: "I", options: .cached)
        // 5. Capital letters at the start and after sentence ends.
        s = capitalizeSentences(s)
        // 5b. Days of the week are names ("friday" is "Friday"). Not in AI mode, where the text may be code.
        if mode != .ai { s = capitalizeWeekdays(s) }
        // 5c. "Dad", "Mom" and the like used as a name, when you speak to them: "Hey Dad", "Thanks, Mom", "pretty
        // quick, Dad." "My dad" stays as it is.
        if mode != .ai { s = capitalizeFamilyNames(s) }
        // 6. Text for people ends like a sentence.
        if mode.isForPeople, let last = s.last, !".!?:)\"'".contains(last), !emailSignedOff(s) { s += "." }
        // 7. Professional: a list you said ("first..., second...", "three things: a, b and c") becomes a real one.
        if style == .professional { s = spokenList(countedList(s)) }
        // 8. Texting: lowercase sentence starts, no final full stop.
        if style == .texting { s = texting(s) }
        return s
    }

    /// Lowercases the first word of each sentence when it is an ordinary English word (not "I", not a name, not an
    /// acronym, not a word written with a capital elsewhere in the same text), and drops a final full stop. Question and
    /// exclamation marks stay: they carry meaning.
    static func texting(_ text: String, words: WordList = BundledWordList.shared) -> String {
        guard let re = Rx.cached(pattern: "(^|[.!?]\\s+|\\n\\s*)([A-Z][\\w']*)") else { return text }
        let ns = text as NSString
        let capitalizedMidSentence = Set((Rx.cached(pattern: "(?<=[a-z,;:] )[A-Z][\\w']*"))?
            .matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) } ?? [])
        var out = text
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let word = ns.substring(with: m.range(at: 2))
            let bare = word.split(separator: "'").first.map(String.init) ?? word
            if bare == "I" || (word.count > 1 && word == word.uppercased()) || capitalizedMidSentence.contains(word) { continue }
            guard words.contains(bare.lowercased()) else { continue }
            out = (out as NSString).replacingCharacters(in: m.range(at: 2), with: word.prefix(1).lowercased() + word.dropFirst())
        }
        if out.hasSuffix(".") && !out.hasSuffix("..") { out.removeLast() }
        return out
    }

    /// "you know" where it is only a filler: opening a sentence or a clause with a comma after it ("You know, it's
    /// right there", "and you know, it worked"), between commas ("it was, you know, fine"), in mid-sentence with a
    /// comma after it ("it's you know, it's fine"), or as a tag at the end (", you know." / ", you know?"). Never
    /// without the comma after it ("so you know he's happy", "you know what she said"), and never where it is the verb:
    /// after "do", "if", "as", "that", "what", "how" and the like ("if you know, tell me", "the people that you know").
    static func fillerYouKnow(_ text: String) -> String {
        var s = text
        func re(_ pattern: String, _ template: String) {
            s = s.replacingOccurrences(of: "(?i)" + pattern, with: template, options: .cached)
        }
        let verbBefore = "(?<!\\bdo)(?<!\\bdid)(?<!\\bdon't)(?<!\\bdidn't)(?<!\\bif)(?<!\\bas)(?<!\\bnow)(?<!\\bwhat)(?<!\\bhow)"
            + "(?<!\\bthat)(?<!\\bwho)(?<!\\bwould)(?<!\\bwill)(?<!\\bcould)(?<!\\bshould)(?<!\\bmay)(?<!\\bmight)(?<!\\bwhether)"
            + "(?<!\\bthink)(?<!\\bguess)(?<!\\bbet)(?<!\\bhope)(?<!\\bbelieve)(?<!\\bsuppose)(?<!\\bsure)"  // "I bet you know"
        // A phrase restarted around it: "a lot of times it's you know, a lot of times it's not" -> one copy.
        re("(?<![\\w'])((?:[\\w']+\\s+){1,5}[\\w']+),?\\s+you know,\\s+(?=\\1(?![\\w']))", "")
        re("(^|[.!?]\\s+)you know,\\s+(?=\\w)", "$1")
        re("\\b(and|but|so|or|because)\\s+you know,\\s+(?=\\w)", "$1 ")
        // Between commas: after a word that can't end a phrase ("it was, you know, fine") both commas go; elsewhere one
        // stays, since it usually splits two thoughts ("keep sanding, you know, we can paint tomorrow" -> "keep sanding,
        // we can paint tomorrow").
        let open = "(?<=\\b(?:a|an|the|to|of|for|with|in|on|at|up|out|off|is|was|are|were|be|been|really|just|still|"
            + "always|even|very|quite|pretty|so|too|let's|it's|that's|we're|you're|they're|i'm|can|you|me|us|them|him|her))"
        re(open + verbBefore + ",\\s*you know,\\s*(?=\\w)", " ")
        re(verbBefore + ",\\s*you know,\\s*(?=\\w)", ", ")
        re("(?<=[a-z'])" + verbBefore + "\\s+you know,\\s+(?=\\w)", " ")
        re(",\\s*you know\\?(?=\\s|$)", ".")
        re(",\\s*you know(?=[.!]|$)", "")
        return s
    }

    static func numberRanges(_ text: String) -> String {
        guard let re = Rx.cached(pattern: "\\b(\\d{1,3})\\s+(\\d{1,3})\\s+(?=(?:minutes|mins|hours|days|weeks|months|years|people|dollars|bucks|percent|miles|times|seconds)\\b)") else { return text }
        let ns = text as NSString
        var out = text
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let a = Int(ns.substring(with: m.range(at: 1))), let b = Int(ns.substring(with: m.range(at: 2))), a < b else { continue }
            out = (out as NSString).replacingCharacters(in: m.range, with: "\(a) to \(b) ")
        }
        return out
    }

    static let familyNames = "dad|mom|mum|mommy|mummy|daddy|grandma|grandpa|granny|nana|papa|mama"

    /// Capitalizes a family word used as a name in address: after a greeting or thanks ("hey dad" -> "hey Dad", "love
    /// you mom" -> "love you Mom"), or spoken to at the end of a clause (", dad." -> ", Dad."). Only those two
    /// places, so "my dad", "your mom" and "a dad" are never touched.
    static func capitalizeFamilyNames(_ text: String) -> String {
        let greet = "hey|hi|hello|thanks|thank you|love you|bye|goodbye|morning|good morning|good night|night|sorry|congrats|happy birthday|yes|okay|ok"
        let patterns = [
            "(?i)(?<![\\w'])(?:\(greet)),?\\s+(\(familyNames))(?![\\w'])",
            "(?i),\\s*(\(familyNames))(?=\\s*(?:[.!?,]|$))",
        ]
        var out = text
        for p in patterns {
            guard let re = Rx.cached(pattern: p) else { continue }
            let ns = out as NSString
            for m in re.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed() {
                let r = m.range(at: 1)
                let word = (out as NSString).substring(with: r)
                // A possessive before the comma ("my mom, dad and I") is a list, not someone spoken to.
                let before = (out as NSString).substring(to: m.range.location)
                if p.hasPrefix("(?i),"), before.range(of: "(?i)\\b(?:my|your|his|her|our|their|the)\\s+\\w+$", options: .cached) != nil { continue }
                out = (out as NSString).replacingCharacters(in: r, with: word.prefix(1).uppercased() + word.dropFirst())
            }
        }
        return out
    }

    static func capitalizeWeekdays(_ text: String) -> String {
        guard let re = Rx.cached(pattern: "(?<![\\w./_\\-])(monday|tuesday|wednesday|thursday|friday|saturday|sunday)(s?)(?![\\w/_\\-])") else { return text }
        let ns = text as NSString
        var out = text
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let day = ns.substring(with: m.range(at: 1))
            out = (out as NSString).replacingCharacters(in: m.range(at: 1), with: day.prefix(1).uppercased() + day.dropFirst())
        }
        return out
    }

    /// The professional style's rules. Each was read against every match in 677 real dictations before
    /// it was turned on; the misses that reading found are the exclusions written into the patterns.
    /// `voice: false` runs only the rules that remove noise ("you know", "I mean", filler "like") and leaves the
    /// speaker's voice alone: forms of address, spoken forms like "gonna", swearing, openers like "Yeah,", grammar.
    static func professional(_ text: String, keepSwearing: Bool, voice: Bool = true) -> String {
        var s = text
        func re(_ pattern: String, _ template: String) {
            s = s.replacingOccurrences(of: "(?i)" + pattern, with: template, options: .cached)
        }
        let start = "(^|[.!?]\\s+)"
        // Spoken forms written out. "it's gotta" is "it has to", not "it's have to".
        if voice { re("\\b(there|it|that|he|she)'s\\s+gotta\\b", "$1 has to") }
        let spokenForms: [(String, String)] = voice ? [("wanna", "want to"), ("gonna", "going to"), ("gotta", "have to"), ("kinda", "kind of"),
                                  ("sorta", "sort of"), ("lemme", "let me"), ("gimme", "give me"), ("dunno", "don't know"),
                                  ("'cause", "because"), ("cuz", "because"), ("cos", "because")] : []
        for (spoken, written) in spokenForms {
            re("(?<![\\w'])" + NSRegularExpression.escapedPattern(for: spoken) + "(?![\\w'])", written)
        }
        // "cause" only where it is "because": opening a clause ("the cause of" stays).
        if voice { re("(^|[.!?,]\\s+)cause\\s+(?=(?:i|we|you|they|he|she|it|it's|that's|there's|this|that)\\b)", "$1because ") }
        if voice { re("\\b(for|to|with|at|see|thank|tell|love|miss|help|let|got)\\s+ya\\b", "$1 you") }
        // Tag fillers: "..., you know?", "or whatever", "and stuff", "I mean, ...".
        re(",?\\s*you know\\?(?=\\s|$)", ".")
        re("(?<!\\bif),\\s*you know,\\s*", " ")  // "if, you know, you want" is an aside the shared rules keep
        re(",\\s*you know(?=[.!?]|$)", "")
        re(start + "you know,\\s+", "$1")
        // A trailing tag can stack: "and stuff, you know" (the "you know" goes only with the tag before it).
        if voice {
            re(",?\\s+or whatever(?:,?\\s+you know)?(?=[.!?,]|$)", "")
            re(",?\\s+and (?:stuff|shit)(?: like that)?(?:,?\\s+you know)?(?=[.!?,]|$)", "")
        }
        re(start + "I mean,\\s+", "$1")
        re(start + "I mean\\s+(?=(?:if|it's|that's|we|you|they|the|honestly|obviously|i|there's|this|yeah)\\b)", "$1")
        // A stray word before it ("Is I mean because...", "And I mean, ..."), and "I mean" dropped into the middle before
        // the reason or the thought it introduces. "I mean it" and "what I mean is" stay.
        re(start + "(?:is|it's|like)\\s+I mean,?\\s+(?=\\w)", "$1")
        let afterMean = "(?=(?:because|like|it's|that's|there's|honestly|basically|the|we|you|they)\\b)"
        re(",\\s+I mean,?\\s+" + afterMean, ", ")
        re("(?<!what)(?<!\\bif)(?<=\\w)\\s+I mean,?\\s+" + afterMean, " ")
        // Exclamations that are only emphasis.
        if !keepSwearing { re(start + "(?:god ?damn|damn) it[,.!]*\\s*", "$1") }
        if voice { re(start + "oh my god[,.!]*\\s*", "$1") }
        // Openers and forms of address, as many as are stacked ("Oh yeah, ...", "Alright, yeah, ..."). "So" only
        // when it opens a clause: "So far", "So weird" and "So much" stay.
        var previous = ""
        while previous != s {
            previous = s
            if voice { re(start + "(?:yeah|yep|yup|okay so|ok so|alright|all right|dude|bro|man|big dog|ah|oh)(?:,\\s*|\\s+)(?=\\w)", "$1") }
            // "Well," opening a sentence ("Well, I think so"). Without the comma only before a new clause's subject,
            // so "Well done" and "Well over half" stay.
            if voice { re(start + "well(?:,\\s*|\\s+(?=(?:i|i'm|i'd|we|you|they|he|she|it|it's|that's|there's|this|if|my|our)\\b))(?=\\w)", "$1") }
            // A swear said as an exclamation before the sentence starts: "Oh f***, the oven is still on".
            if !keepSwearing { re(start + "(?:oh\\s+)?(?:fuck|shit|damn|goddamn|god damn|crap)(?:\\s+(?:me|yeah|man|dude))?[,.!]+\\s*(?=\\w)", "$1") }
            if voice { re(start + "so(?:,\\s*|\\s+(?=(?:we|i|you|they|he|she|it|let's|that's|it's|there's|this|if|yeah)\\b))", "$1") }
        }
        // Forms of address ("keep going, big dog") are the speaker's voice: only the professional style drops them.
        if voice { re(",\\s*(?:dude|bro|man|big dog|brother|my brother|buddy|bud|my guy|homie)(?=[.!?,]|$)", "") }
        // Swearing used for emphasis. Not where it is the verb ("they kept f***ing the order up").
        if !keepSwearing {
            re("\\b(?:fucking|fuckin'?|freaking|frickin'?|goddamn|god damn|damn)\\s+(?!(?:it|up|around|with|over|off|me|him|her|them|us|you)\\b)(?!(?:\\w+\\s+){1,2}(?:up|over|around|off)\\b)(?=\\w)", "")
            re("\\bshit like that\\b", "things like that")
            re("\\b(the|this|that|my|your|our|his|her|their)\\s+shit\\b", "$1 stuff")
        }
        // "like" the shared rules leave because it can be a comparison in casual speech.
        re("\\b(it's|it is|it was|that's|that is|is|was)\\s+like,?\\s+(?=(?:can|could|will|would|should|almost|really|so|very|super|totally|pretty|literally|just|not|kind of|sort of)\\b)", "$1 ")
        re("\\balmost like\\s+(?=\\w+ed\\b)", "almost ")
        re("\\b(can|could|will|would|should|must|might)\\s+be\\s+like\\s+(?=\\w)", "$1 be ")
        // "There's two files": a count after "there's" takes "there are".
        if voice { re("\\bthere's\\s+(?=(?:two|three|four|five|six|seven|eight|nine|ten|[2-9]|several|many|a few|a couple of|some|lots of|a lot of)\\s+\\w+s\\b)", "there are ") }
        // "like" as a filler, where it cannot be a verb or a comparison: opening a sentence before a subject ("Like most of
        // them are..."; not before "you" or "the", where it is a comparison: "Like her, I...", "Like the blue one"), between commas ("it's, like, fine"), after "and/but/so" before a clause, and between a preposition and "the/a" ("in like the corner").
        // Not "Like I said" / "like they do in Japan" (a comparison or a set phrase).
        re(start + "like,?\\s+(?=(?:i|i'll|i'm|we|they|he|she|it|it's|that's|there's|most|half|everyone|nobody|honestly|literally|maybe|basically)\\b)(?!(?:i|we|they|he|she|you)\\s+(?:said|say|told|mentioned|do|did|does|used to|always|never)\\b)", "$1")
        re(",\\s+like,\\s+", " ")
        // Not "like it or not" or "and like that, it was gone".
        re("\\b(and|but|so|or|because)\\s+like,?\\s+(?=(?:i|we|you|they|he|she|it|it's|that's|there's|the|this|that|most|all)\\b)(?!it or not\\b)(?!(?:that|this)[,.!?]|(?:that|this)$)(?!(?:i|we|they|he|she|you)\\s+(?:said|say|told|do|did|does)\\b)", "$1 ")
        re("\\b(in|of|on|at|with|from|into)\\s+like\\s+(?=(?:the|a|an|my|your|our|this|that)\\b)", "$1 ")
        // "yep" or "yeah" dropped into the middle before "and": "finish the budget yep and call me".
        re("(?<=\\w),?\\s+(?:yep|yeah|yup)\\s+(?=and\\b)", " ")
        // What the removals leave behind: a comma before a full stop, a doubled mark.
        re(",\\s*([.!?])", "$1")
        re("([!?])\\s*\\.", "$1")
        // Never hand back nothing: a dictation that was only an opener ("Yeah.") stays as it was.
        return s.rangeOfCharacter(from: .letters) == nil ? text : s
    }

    /// Drops "like" where it is only a filler: "to like talk", "for like the whole day", "or like vendors",
    /// "build like a demo", "my like calendar", "Like, does that matter?". It stays wherever it can be the verb
    /// ("I honestly like both"), a comparison ("looks like", "feel like", "it's like a", "more like", "just like",
    /// "like that") or a quotation ("she was like, no"). Each pattern was read against every "like" in 677 real
    /// dictations before it was turned on: 71 removed of 254, none of them a verb or a comparison.
    static func fillerLike(_ text: String) -> String {
        guard text.range(of: "like", options: .caseInsensitive) != nil else { return text }
        let prep = "for|in|on|at|with|of|about|from|by|into|over|around|through|after|before|than|within|during"
        let conj = "and|or|but|so|because|cause|'cause|then|when|if|while|where|which|plus"
        let verbs = "make|made|making|have|has|had|having|get|got|getting|use|used|using|need|needs|want|wanna|build|built|add|added|"
            + "see|saw|take|takes|took|give|gave|put|buy|bought|write|wrote|create|created|run|ran|try|tried|find|found|pay|paid|"
            + "spend|spent|post|posted|send|sent|cut|pick|picked|show|showed|keep|kept|gonna|gotta"
        let det = "a|an|the|my|your|our|their|his|her|its|some|any|every|all|two|three|four|five|six|seven|eight|nine|ten|one|another|"
            + "each|both|\\d[\\d,.]*%?"
        let obj = "that|this|these|those|it|him|her|me|us|them|mine|yours|so"
        let baseVerbs = "speak|talk|say|tell|do|make|have|get|go|come|see|look|use|try|put|take|give|show|send|post|write|read|build|"
            + "run|start|stop|keep|let|help|work|play|move|add|change|check|find|think|know|feel|want|need|ask|call|open|close|set|"
            + "turn|pull|push|cut|pay|buy|sell|bring|leave|meet|learn|test|fix|ship|update|create|explore|explain|share|record|edit|"
            + "finish|wait|watch|listen|pick|click|press|hold|drop|drag|scroll|type|copy|paste|save|load|install|download|upload|"
            + "deploy|merge|commit|review|plan|design|draw|render|zoom|crash|restart|reset|switch|compare|measure|count|track|"
            + "handle|manage|focus|optimize|translate|convert"
        // "Like I said" and "like you said" mean "as": never a filler.
        let notAs = "(?!\\s+(?:i|you|we)\\s+(?:said|say|was saying|were saying|mentioned|told))"
        let opener = "it's|i'm|we're|you're|they're|there's|that's|if|do|did|does|is|are|can|could|should|would|will|maybe|right now|"
            + "literally|honestly|basically|obviously|sometimes"
        let afterPronoun = "don't|didn't|can't|can|feel|think|mean|guess|just|was|had|have|would|could|really|literally|never|kinda|"
            + "still|also|actually|wanna|want|need"
        let start = "(^|[.!?]\\s+)"
        let rules: [(String, String)] = [
            // After a preposition ("of like mind" and "in like manner" are the old adjective).
            ("\\b(\(prep))\\s+like,?\\s+(?!mind\\b|minds\\b|manner\\b|kind\\b)(?=[\\w$])", "$1 "),
            // After a conjunction, unless an object follows ("and like that, it was gone").
            ("\\b(\(conj)),?\\s+like,?\(notAs)\\s+(?!(?:\(obj))\\b)(?=[\\w$])", "$1 "),
            // A verb, "like", then a determiner or number: "build like a demo".
            ("\\b(\(verbs))\\s+like,?\\s+(?=(?:\(det))\\b)", "$1 "),
            // "to like talk": "to like" before a plain verb.
            ("\\bto\\s+like,?\\s+(?=(?:\(baseVerbs))\\b)", "to "),
            // Set off by commas, or opening a sentence with a comma after it.
            (",\\s+like,\\s+", ", "),
            (start + "like,\\s+", "$1"),
            // Opening a clause: "Like it's ...", ", like is that ...", "Like what?", "Like I can't tell".
            ("(^|[.!?]\\s+|,\\s+)like\\s+(?=(?:\(opener))\\b)", "$1"),
            (start + "like\\s+(?=(?:what|how|why|when|where)\\b)", "$1"),
            (start + "like\\s+(?=(?:i|we|he|she|they)\\s+(?:\(afterPronoun))\\b)", "$1"),
            // "my like calendar", "you're like making", "maybe like trying", "it was already like done".
            ("\\b(my|your|our|their|his|its|any)\\s+like\\s+(?=\\w)", "$1 "),
            ("\\b(i'm|you're|we're|they're)\\s+like,?\\s+(?=\\w+ing\\b)", "$1 "),
            ("\\b(maybe)\\s+like,?\\s+(?!(?:\(obj)|\(det))\\b)(?=\\w)", "$1 "),
            ("(?<!\\bi )(?<!\\byou )(?<!\\bwe )(?<!\\bthey )\\b(already|basically)\\s+like,?\\s+(?!(?:\(obj)|\(det))\\b)(?=\\w)", "$1 "),
            // "they like kind of ignore": never before "kind of" ("I'd like kind of a quiet place" keeps it).
            ("(?<!would )(?<!'d )\\blike\\s+(?=(?:kind of|sort of|kinda|sorta)\\b)", ""),
        ]
        var s = text
        for (pattern, template) in rules {
            s = s.replacingOccurrences(of: "(?i)" + pattern, with: template, options: .cached)
        }
        return s
    }

    /// "No way, no way, no way." / "Go team go team go team!": one to three words said three or more times, ending the
    /// sentence. Meant, so the copies are joined with `chantMark` and the repeat rules below don't see a repeat. A
    /// single stutter word ("and then I, I, I.") is not a chant.
    static func markChants(_ text: String) -> String {
        guard let re = Rx.cached(pattern: "(?i)\\b([\\w']+(?:\\s+[\\w']+){0,2})((?:,?\\s+\\1\\b){2,})(?=\\s*(?:[.!?]|$))")
        else { return text }
        let stutters = Set(stutterWords.split(separator: "|").map(String.init))
        var s = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let phrase = Range(m.range(at: 1), in: s), let copies = Range(m.range(at: 2), in: s) else { continue }
            if stutters.contains(s[phrase].lowercased()) { continue }
            let joined = s[copies].replacingOccurrences(of: "(,?)(\\s+)", with: "$1\(chantMark)$2", options: .cached)
            s.replaceSubrange(copies, with: joined)
        }
        return s
    }

    /// "we could we could push", "I want to I want to thank": a 2-3 word phrase said twice in a row. Counting
    /// ("one two one two"), numbers ("one to one to") and repeated single words ("wow wow wow wow") are left alone.
    /// Real one- and two-letter words: never treated as a cut-off word.
    static let shortWords: Set<String> = ["a", "i", "an", "as", "at", "be", "by", "do", "go", "he", "if", "in", "is", "it", "me", "my",
        "no", "of", "on", "or", "so", "to", "up", "us", "we", "am", "oh", "ok", "hi", "ha", "ah", "eh", "er", "um", "uh", "ma", "pa",
        "yo", "ya", "ye", "id", "ex"]

    /// Drops a lowercase one- or two-letter fragment when it is the start of a word said up to three words earlier and
    /// that same word comes right after it: the speaker stumbled and restarted ("when we w when we"). A capital letter
    /// is a label ("plan B because"), and real short words ("an answer is an answer") are never fragments.
    static func cutOffRestarts(_ text: String) -> String {
        guard let re = Rx.cached(pattern: "\\b(([a-z]{1,2})[a-z']+)\\s+((?:[\\w']+\\s+){0,2})\\2\\s+(?=\\1\\b)",
                                                options: [.caseInsensitive]) else { return text }
        var s = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(m.range, in: s), let word = Range(m.range(at: 1), in: s),
                  let between = Range(m.range(at: 3), in: s) else { continue }
            // The fragment is the last token of the match.
            guard let fragment = s[whole].split(whereSeparator: \.isWhitespace).last.map(String.init) else { continue }
            if fragment != fragment.lowercased() || shortWords.contains(fragment) { continue }
            // "them th them": nothing in between, so the word itself was said twice; keep the one that follows.
            s.replaceSubrange(whole, with: s[between].isEmpty ? "" : s[word] + " " + s[between])
        }
        return s
    }

    /// Restarts partway through a word, the way a stutter sounds:
    /// - a word, a fragment that is no word, then the same word again: "Would sh would you" -> "Would you";
    /// - a phrase cut off mid-word and said again whole: "for the dict for the dictation" -> "for the dictation", and on
    ///   its own, a fragment that is no word right before the word it starts: "sh should" -> "should".
    /// A fragment that is a real word ("in into", "be because") is never dropped on its own.
    static func stutterRestarts(_ text: String, words: WordList = BundledWordList.shared) -> String {
        var s = text
        // No vowel ("sh", "th", "pr") is never a word, whatever the word list says ("sh" is in it, as "shh").
        func isFragment(_ f: String) -> Bool {
            f == f.lowercased() && !shortWords.contains(f) && (!words.contains(f) || !f.contains(where: { "aeiouy".contains($0) }))
        }
        if let re = Rx.cached(pattern: "(?i)\\b([a-z']+)\\s+([a-z]{1,3}),?\\s+\\1\\b") {
            for m in re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).reversed() {
                let ns = s as NSString
                let fragment = ns.substring(with: m.range(at: 2))
                // "pow pow pow" is a chant: the middle copy is the same word, not a fragment of it.
                guard isFragment(fragment), fragment.lowercased() != ns.substring(with: m.range(at: 1)).lowercased() else { continue }
                s = ns.replacingCharacters(in: m.range, with: ns.substring(with: m.range(at: 1)))
            }
        }
        if let re = Rx.cached(pattern: "(?i)\\b((?:[a-z']+\\s+){0,3})([a-z]{2,8}),?\\s+\\1(\\2[a-z']+)\\b") {
            for m in re.matches(in: s, range: NSRange(location: 0, length: (s as NSString).length)).reversed() {
                let ns = s as NSString
                let lead = ns.substring(with: m.range(at: 1)), fragment = ns.substring(with: m.range(at: 2))
                // Alone, the fragment must be no word; after a repeated lead-in, the repeat already shows the restart.
                if lead.isEmpty && !isFragment(fragment) { continue }
                if fragment != fragment.lowercased() { continue }
                let secondStart = m.range(at: 3).location - (lead as NSString).length
                let second = ns.substring(with: NSRange(location: secondStart, length: m.range.location + m.range.length - secondStart))
                // Keep the first copy's capital when the sentence started with it.
                let kept = lead.first?.isUppercase == true ? second.prefix(1).uppercased() + second.dropFirst() : second
                s = ns.replacingCharacters(in: m.range, with: kept)
            }
        }
        return s
    }

    static func repeatedPhrases(_ text: String) -> String {
        guard let re = Rx.cached(pattern: "(?i)\\b([\\w']+(?:\\s+[\\w']+){1,2})\\s+\\1\\b") else { return text }
        let numberWords: Set<String> = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "zero"]
        var s = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(m.range, in: s), let phrase = Range(m.range(at: 1), in: s) else { continue }
            let words = s[phrase].lowercased().split(whereSeparator: \.isWhitespace)
            // Numbers ("one to one to the app" is "one-to-one") and one word said over and over ("wow wow wow wow")
            // are meant, not stumbles.
            if words.contains(where: { numberWords.contains(String($0)) || $0.allSatisfy(\.isNumber) }) { continue }
            if Set(words).count == 1 { continue }
            // "tries and tries and tries", "on and on and on", "and so on and so on": said again on purpose. ("and then
            // and then" is still a stumble.)
            if ["and", "or"].contains(words.last ?? "") || words.joined(separator: " ").hasSuffix("so on") { continue }
            s.replaceSubrange(whole, with: String(s[phrase]))
        }
        return s
    }

    /// A phrase of three to five words started, interrupted by "yeah", "okay", "well"... and started again, with the
    /// sentence going on after it: "so we can keep, yeah, so we can keep the lights on" -> "so we can keep the lights
    /// on". Two words ("it works, yeah, it works") or a repeat that ends the sentence ("That's fine, yeah, that's
    /// fine.") is emphasis and stays.
    static func restartedAroundAside(_ text: String) -> String {
        let asides = "yeah|yes|okay|ok|well|oh|like|i mean|sorry|you know"
        guard let re = Rx.cached(pattern: "(?i)\\b([\\w']+(?:\\s+[\\w']+){2,4}),?\\s+(?:\(asides)),?\\s+(\\1)(?=\\s+[\\w'])") else { return text }
        var s = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let whole = Range(m.range, in: s), let second = Range(m.range(at: 2), in: s), let first = Range(m.range(at: 1), in: s) else { continue }
            let kept = s[first].first?.isUppercase == true ? s[second].prefix(1).uppercased() + s[second].dropFirst() : String(s[second])
            s.replaceSubrange(whole, with: kept)
        }
        return s
    }

    /// "the memo the mum the momentum": the speaker sounded out the start of a word ("mo-", "mo-") and the speech
    /// model wrote each try as a real word. A short word after "the/a/my..." is dropped, with its "the", when the same
    /// small word comes next with a longer word that sounds like it starts the same way: same first letter, at least
    /// two letters longer, and half its letters in common with that word's start. With commas between it is a list
    /// ("the house, the horse") and stays; short words ("a bit a big") are left alone.
    static func soundedOutStarts(_ text: String) -> String {
        let lead = "the|a|an|my|your|our|their|his|her|this|that"
        guard let re = Rx.cached(pattern: "\\b(\(lead))\\s+([a-z]{2,6})\\s+(?=(?i:\\1)\\s+([a-z]+)\\b)", options: [.caseInsensitive]) else { return text }
        var s = text
        var changed = true
        while changed {
            changed = false
            let ns = s as NSString
            for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)).reversed() {
                let tryWord = ns.substring(with: m.range(at: 2)), target = ns.substring(with: m.range(at: 3))
                guard tryWord == tryWord.lowercased(), target.count >= 5, tryWord.count <= target.count - 2,
                      tryWord.first == target.first else { continue }
                if LetterSimilarity.ratio(tryWord, String(target.prefix(tryWord.count))) < 0.5 { continue }
                s = ns.replacingCharacters(in: m.range, with: "")
                changed = true
                break
            }
        }
        return s
    }

    static let questionOpeners = "can|could|will|would|should|do|did|shall"
    /// Asides that keep their commas after "if": "if, say, it rains", "if, you know, you want".
    static let ifAsides = "say|you know|honestly|though|i mean|of course|for example|for instance|like|basically|frankly|"
        + "perhaps|maybe|by chance|god forbid|heaven forbid|anything|anyway|in fact|for some reason|somehow|necessary|possible|needed|not|so"

    static let correctionKinds = [
        "(?:monday|tuesday|wednesday|thursday|friday|saturday|sunday|today|tomorrow|tonight)",
        "(?:january|february|march|april|may|june|july|august|september|october|november|december)",
        "(?:\\d+(?::\\d\\d)?(?:\\s?[ap]\\.?m\\.?)?|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|"
            + "fifteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred)",
    ]

    static let meantDoubles = "that|had|has|is|really|very|so|no|yes|yeah|bye|ha|haha|hey|ok|okay|night|knock|chop|well|"
        + "too|far|much|many|long|wait|way|super|tsk|there|now|go|come|do|not|aye|one|two|three|four|five|six|seven|eight|nine|zero|oh"
    static let correctionCues = "no,?\\s+wait|wait|no|sorry|i mean|actually|or rather|rather"

    /// A word said exactly twice in a row with nothing between ("add add") becomes one. Three or more in a row is meant
    /// (a chant, a sound: "pow pow pow"), and so are the doubles in `meantDoubles`.
    static func doubledWords(_ text: String) -> String {
        guard let re = Rx.cached(pattern: "(?i)\\b([a-z']{2,})(?:\\s+\\1\\b)+") else { return text }
        let keep = Set(meantDoubles.split(separator: "|").map(String.init))
        let ns = text as NSString
        var out = text
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let run = ns.substring(with: m.range), word = ns.substring(with: m.range(at: 1))
            guard run.split(whereSeparator: \.isWhitespace).count == 2, !keep.contains(word.lowercased()) else { continue }
            out = (out as NSString).replacingCharacters(in: m.range, with: word)
        }
        // With a comma between, only opening a sentence and running straight on: "Tell, tell Nina the news". Elsewhere
        // the comma is usually meant ("into sound, sound into code", "tell me, me first", "Testing, testing, one").
        guard let lead = Rx.cached(pattern: "(?i)(^|[.!?]\\s+)([a-z']{2,}),\\s+\\2\\s+(?=\\p{Ll})") else { return out }
        let o = out as NSString
        for m in lead.matches(in: out, range: NSRange(location: 0, length: o.length)).reversed() {
            let word = o.substring(with: m.range(at: 2))
            guard !keep.contains(word.lowercased()) else { continue }
            out = (out as NSString).replacingCharacters(in: m.range, with: o.substring(with: m.range(at: 1)) + word + " ")
        }
        return out
    }

    /// "<head>, <cue> <tail>": when the tail's first word was said earlier in the same sentence, the speaker went back
    /// to that point, so everything from there to the cue goes. Otherwise a same-kind word just before the cue is
    /// swapped for the tail's first word. A cue with no restart and no match (", actually, it's fine") is left.
    static func cuedCorrections(_ text: String) -> String {
        // The cue usually follows a comma; the speech model sometimes ends the sentence there instead ("leave at seven. No,
        // let's leave at eight"), so a full stop counts too.
        guard let cue = Rx.cached(pattern: "(?i)([,.])\\s+(\(correctionCues)),?\\s+(?=[\\w$])") else { return text }
        var s = text
        var guardCount = 0
        while guardCount < 6, let m = cue.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)) {
            guardCount += 1
            let ns = s as NSString
            let head = ns.substring(to: m.range.location), tail = ns.substring(from: m.range.location + m.range.length)
            let sentenceStart = head.range(of: "[.!?]\\s+(?=[^.!?]*$)", options: .cached)?.upperBound ?? head.startIndex
            let first = tail.prefix { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "$" }.lowercased()
            guard !first.isEmpty else { break }
            let said0 = ns.substring(with: m.range(at: 2)).lowercased()
            // After a full stop only a cue that means "I said it wrong" counts: ". Actually, the diner closes early" is a
            // new thought, even when its first words match.
            if ns.substring(with: m.range(at: 1)) == ".", !(said0 == "no" || said0.hasPrefix("sorry") || said0 == "i mean"
                || said0 == "or rather" || said0.contains("wait") && said0.hasPrefix("no")) { break }
            let said = ns.substring(with: m.range(at: 2)).lowercased(), afterStop = ns.substring(with: m.range(at: 1)) == "."
            // The cues that only ever mean "I said it wrong". "Actually" and "wait" also start a new thought, and a "no"
            // after a full stop is often an answer.
            let strong = said.hasPrefix("sorry") || said == "i mean" || said == "or rather" || said.hasPrefix("no") && said.contains("wait")
                || (said == "no" && !afterStop)
            // Back to where the tail's first word was said before, in this sentence.
            let sentence = head[sentenceStart...]
            // The restart names the subject with a pronoun and repeats the verb: "The store opens at nine. No, it opens
            // at ten" -> "The store opens at ten". The verb must be among the sentence's first five words, after its
            // first, so the restart picks up right after it.
            if ["it", "he", "she", "they", "we"].contains(first) {
                let tw = tail.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                let hw = sentence.split(whereSeparator: \.isWhitespace)
                if tw.count >= 2 {
                    let verb = tw[1].lowercased().trimmingCharacters(in: .punctuationCharacters)
                    if verb.count >= 2, let i = hw.prefix(5).indices.dropFirst().first(where: {
                        hw[$0].lowercased().trimmingCharacters(in: .punctuationCharacters) == verb }) {
                        s = String(head[..<sentence.startIndex]) + hw[...i].joined(separator: " ") + (tw.count == 3 ? " " + tw[2] : "")
                        continue
                    }
                }
            }
            var cut: String.Index?
            var search = sentence.startIndex
            while let r = sentence.range(of: "\\b" + NSRegularExpression.escapedPattern(for: first) + "\\b", options: [.regularExpression, .caseInsensitive], range: search..<sentence.endIndex) {
                cut = r.lowerBound; search = r.upperBound
            }
            // A small first word ("I", "the", "it") is too common to mark the point gone back to: the first two words must
            // match there. And the jump back is short (six words at most), so a plain "no," answering a question stays.
            if let at = cut {
                let small: Set<String> = ["i", "you", "we", "they", "he", "she", "it", "the", "a", "an", "that", "this", "and", "but", "so", "to"]
                let gone = head[at...].split(whereSeparator: \.isWhitespace)
                let tailWords = tail.split(whereSeparator: \.isWhitespace).prefix(2).map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
                let headWords = gone.prefix(2).map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) }
                // A strong cue with a short swap after a small word is a correction even when the next word differs:
                // "goes to Denver, sorry, to Boulder", "due on the first, sorry, the fifth".
                let shortSwap = strong && gone.count == 2 && tailWords.count == 2
                // After a full stop the restart must repeat the first two words: "They're not going. I mean, they're
                // late" adds to the sentence before rather than replacing it.
                let mustMatch = (small.contains(first) || afterStop) && !shortSwap
                if gone.count > 6 || (mustMatch && (tailWords.count < 2 || headWords != tailWords)) { cut = nil }
            }
            if let cut {
                var restart = String(tail)
                if cut == sentenceStart || head[..<cut].hasSuffix("\n") { restart = restart.prefix(1).uppercased() + restart.dropFirst() }
                s = String(head[..<cut]) + restart
                continue
            }
            // Same kind just before the cue: "for four, I mean five people".
            var replaced = false
            for kind in correctionKinds {
                if let r = head.range(of: "(?i)\\b" + kind + "$", options: .cached),
                   tail.range(of: "(?i)^" + kind + "\\b", options: .cached) != nil {
                    s = String(head[..<r.lowerBound]) + tail; replaced = true; break
                }
            }
            // One word swapped for one word, ending the sentence: "paint it blue, no wait, green".
            if !replaced, strong, said != "no", !said.hasPrefix("sorry"),
               tail.range(of: "^[\\w']+(?=[.!?]?\\s*$)", options: .cached) != nil,
               let last = head.range(of: "\\b[\\w']+$", options: .cached),
               !["i", "it", "you", "we", "they", "the", "a", "an", "is", "was"].contains(head[last].lowercased()) {
                s = String(head[..<last.lowerBound]) + tail
                replaced = true
            }
            if !replaced { break }
        }
        return s
    }

    /// Replaces "<X>, no <Y>" (or "no wait", "sorry", "I mean") with "<Y>" when X and Y are the same kind (weekday,
    /// month, number or time).
    /// Exact and instant, and the shape Apple's model most often gets backwards.
    static func sameKindCorrections(_ text: String) -> String {
        var s = text
        for kind in correctionKinds {
            // The comma before the cue is optional here: the speech model often writes "Thursday No, wait, Friday", and a
            // day or number on both sides of the cue is a correction whatever the punctuation.
            s = s.replacingOccurrences(of: "(?i)\\b\(kind)[,.]?\\s+(?:no,?\\s+wait|no|wait|sorry|i mean|or rather),?\\s+(\(kind))\\b", with: "$1", options: .cached)
        }
        return s
    }

    /// Capitalizes the first letter and the first letter after ". ", "! " or "? ", but not after "..." or inside "example.com".
    static func capitalizeSentences(_ s: String) -> String {
        let chars = Array(s)
        var out = ""
        var capNext = true
        for (i, ch) in chars.enumerated() {
            if capNext, ch.isLetter {
                capNext = false
                // Leave code alone: userId, user_id, main.swift, iOS keep their case.
                let word = chars[i...].prefix { !$0.isWhitespace }
                let codeLike = word.contains("_") || word.dropFirst().contains(where: \.isUppercase)
                    || word.dropLast().contains(".") || ch.isUppercase
                if !codeLike { out += ch.uppercased(); continue }
            }
            if capNext, !ch.isWhitespace { capNext = false }
            if ch == "\n" { capNext = true }
            if ".!?".contains(ch) {
                let next = i + 1 < chars.count ? chars[i + 1] : " "
                let ellipsis = ch == "." && ((i > 0 && chars[i - 1] == ".") || next == ".")
                capNext = next.isWhitespace && !ellipsis
            }
            out.append(ch)
        }
        return out
    }
}

/// Twice the longest common subsequence over the total length: 1 for the same letters in order, 0 for none in common.
enum LetterSimilarity {
    static func ratio(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var prev = [Int](repeating: 0, count: y.count + 1)
        for i in 1...x.count {
            var cur = [Int](repeating: 0, count: y.count + 1)
            for j in 1...y.count { cur[j] = x[i - 1] == y[j - 1] ? prev[j - 1] + 1 : max(prev[j], cur[j - 1]) }
            prev = cur
        }
        return 2 * Double(prev[y.count]) / Double(x.count + y.count)
    }
}
