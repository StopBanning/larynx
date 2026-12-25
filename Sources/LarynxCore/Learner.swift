import LarynxText
import AppKit
import ApplicationServices

/// Learns words from your fixes: shortly after a paste, it reads the text field again. If you changed a word or two
/// to something that sounds like what was heard ("Gavy" -> "Govee"), the new word goes into your vocabulary (and,
/// when the heard word isn't real English, into the dictionary too), so it comes out right next time.
public enum Learner {
    /// The text field that has focus in `app`, to read again later. Nil for password fields and non-text elements.
    public static func focusedTextElement(in app: NSRunningApplication?) -> AXUIElement? {
        guard Inserter.isTrusted, let app else { return nil }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        // These reads run on the main thread, where the talk key is heard: a slow app must not hold it (the default
        // wait is 6 s). The same limit as every other screen read in the app.
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)  // the app's own limit doesn't carry over to its elements
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        if (role as? String) == "AXSecureTextField" || (subrole as? String) == "AXSecureTextField" { return nil }
        return text(of: element) == nil ? nil : element
    }

    /// The field's text. Tries the plain value first, then asks for the text by character range (Messages and
    /// other SwiftUI/WebKit fields answer only that way), then for the attributed string.
    public static func text(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, 0.25)
        var value: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success {
            if let s = value as? String { return s }
            if let a = value as? NSAttributedString { return a.string }
        }
        var count: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success,
              let n = (count as? NSNumber)?.intValue, n >= 0 else { return nil }
        if n == 0 { return "" }
        var range = CFRange(location: 0, length: n)
        guard let axRange = AXValueCreate(.cfRange, &range) else { return nil }
        var out: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString, axRange, &out) == .success,
           let s = out as? String { return s }
        if AXUIElementCopyParameterizedAttributeValue(element, kAXAttributedStringForRangeParameterizedAttribute as CFString, axRange, &out) == .success,
           let a = out as? NSAttributedString { return a.string }
        return nil
    }

    static func tokens(_ s: String) -> [String] {
        s.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: .punctuationCharacters) }.filter { !$0.isEmpty }
    }

    /// True when most (60%) of the pasted words are still in the field: the user is editing it, not done with it.
    public static func stillHolds(_ pasted: String, in now: String) -> Bool {
        let p = tokens(pasted).map { $0.lowercased() }
        guard !p.isEmpty else { return false }
        let present = Set(tokens(now).map { $0.lowercased() })
        return Double(p.filter(present.contains).count) / Double(p.count) >= 0.6
    }

    /// `pasted` with each fix applied once, as whole words ("Send the Compaq" + Compaq->compact -> "Send the compact").
    public static func applying(_ fixes: [(heard: String, fixed: String)], to pasted: String) -> String {
        var out = pasted
        for fix in fixes {
            let pattern = "(?<![\\w'])" + NSRegularExpression.escapedPattern(for: fix.heard) + "(?![\\w'])"
            if let range = out.range(of: pattern, options: .regularExpression) { out.replaceSubrange(range, with: fix.fixed) }
        }
        return out
    }

    /// Words the user changed in what was pasted: (heard, fixed) pairs that sound alike. Empty when the text was left
    /// alone, rewritten heavily, or can't be found.
    public static func fixes(pasted: String, now: String) -> [(heard: String, fixed: String)] {
        let p = tokens(pasted), v = tokens(now)
        guard p.count >= 3, v.count >= p.count else { return [] }
        var best: (start: Int, misses: Int) = (0, .max)
        for start in 0...(v.count - p.count) {
            var misses = 0
            for k in 0..<p.count where p[k] != v[start + k] {
                misses += 1
                if misses >= best.misses { break }
            }
            if misses < best.misses { best = (start, misses) }
            if misses == 0 { return [] }  // found unchanged
        }
        guard best.misses >= 1, best.misses <= 2, best.misses * 3 <= p.count else { return [] }
        var out: [(String, String)] = []
        for k in 0..<p.count {
            let heard = p[k], fixed = v[best.start + k]
            guard heard != fixed, fixed.count >= 3, fixed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { continue }
            if heard.lowercased() == fixed.lowercased() {
                // A capital-letter fix only teaches a name or term ("prisma" -> "Prisma"), never an ordinary word
                // ("You" -> "you" is just tidying the sentence).
                guard !Vocabulary.isEnglish(fixed) else { continue }
            } else if !Transcriber.soundsAlike(heard, fixed) { continue }
            out.append((heard, fixed))
        }
        return out
    }

    /// Whether "heard -> written" may go into the dictionary, which rewrites every later dictation. Not when:
    /// - the heard word is one you use on purpose (your word list, or what another entry writes): one "Google Claude"
    ///   fixed to "Google Cloud" taught "Claude -> Cloud" for every dictation after it (Nov 29, 14 dictations);
    /// - the opposite entry is there already ("gavy -> Govee" beside "govee -> Gavy"): they would undo each other;
    /// - the fix is the start of the heard word ("Henderson -> Hend"): an edit read while still being typed.
    public static func mayLearn(heard: String, written: String, dictionary: [String: String],
                                terms: Set<String>) -> Bool {
        let h = heard.lowercased(), w = written.lowercased()
        guard h != w, !w.isEmpty else { return false }
        if terms.contains(h) || dictionary.values.contains(where: { $0.lowercased() == h }) { return false }
        if dictionary[w]?.lowercased() == h { return false }
        return !h.hasPrefix(w)
    }

    /// Saves what was learned. Returns the words that were new.
    @discardableResult
    public static func learn(_ fixes: [(heard: String, fixed: String)]) -> [String] {
        Vocabulary.ensureExists()
        var file = (try? String(contentsOf: Vocabulary.url, encoding: .utf8)) ?? ""
        let known = Set(file.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        var added: [String] = []
        let dictionary = Dictionary.load(), terms = Vocabulary.personalTerms()
        for (heard, fixed) in fixes {
            // The word list is for names and terms the speech model doesn't know; an ordinary word fixed in place
            // (common words were learned this way) only skews it.
            let truncated = heard.lowercased() != fixed.lowercased() && heard.lowercased().hasPrefix(fixed.lowercased())
            if !known.contains(fixed.lowercased()), !added.contains(fixed), !Vocabulary.isEnglish(fixed), !truncated {
                if !file.hasSuffix("\n"), !file.isEmpty { file += "\n" }
                file += fixed + "\n"
                added.append(fixed)
            }
            // A made-up word the speech model produced ("Gavy") can safely always become the fix.
            if heard.lowercased() != fixed.lowercased(), !Vocabulary.isEnglish(heard),
               mayLearn(heard: heard, written: fixed, dictionary: dictionary, terms: terms) {
                try? Dictionary.add(heard: heard, written: fixed)
            }
        }
        if !added.isEmpty { try? file.write(to: Vocabulary.url, atomically: true, encoding: .utf8) }
        return added
    }
}
