import Foundation
import NaturalLanguage

/// Which language a transcript is in, so the English-only cleanup (fillers, stutters, spoken corrections, number
/// words) leaves other languages alone: German "um" means "at", and French "nous nous" is grammar, not a stutter.
public enum SpokenLanguage {
    /// The language code ("fr", "de") when the text is clearly not English; nil for English and whenever unsure.
    /// Unsure means fewer than 4 words or under 90% confidence: on 4,430 of the developer's English dictations this
    /// never fired, and it caught each of 8 made-up sentences in French, German, Spanish, Italian, Portuguese and
    /// Dutch at 100% (Nov 28).
    public static func nonEnglish(_ text: String) -> String? {
        guard text.split(whereSeparator: \.isWhitespace).count >= 4 else { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 2).max(by: { $0.value < $1.value }),
              language != .english, confidence >= 0.9 else { return nil }
        return language.rawValue
    }
}
