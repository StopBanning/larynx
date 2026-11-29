import Foundation
import NaturalLanguage
import LarynxText

/// Which language a transcript is in, so the English-only cleanup (fillers, stutters, spoken corrections, number
/// words) leaves other languages alone: German "um" means "at", and French "nous nous" is grammar, not a stutter.
public enum SpokenLanguage {
    /// The language code ("fr", "de") when the text is clearly not English; nil for English and whenever unsure.
    /// Unsure means fewer than 4 words or under 90% confidence: on 4,430 of the developer's English dictations this
    /// never fired, and it caught each of 8 made-up sentences in French, German, Spanish, Italian, Portuguese and
    /// Dutch at 100% (Nov 28).
    public static func nonEnglish(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
            .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }.filter { !$0.isEmpty }
        guard words.count >= 4 else { return nil }
        // Three words in four from Larynx's own English list: English, without asking macOS. Its language model
        // takes 10 ms after a minute idle and 74 ms the first time (2 ms warm), and on a busy Mac it made every
        // dictation's cleanup 20 ms slower. 20 of the developer's 4,341 dictations fall under the line (and are then
        // asked about as before); made-up French, German, Spanish, Italian, Portuguese and Dutch score 0 to 44% (Nov 29).
        let english = words.filter { BundledWordList.shared.contains($0) }.count
        if english * 4 >= words.count * 3 { return nil }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 2).max(by: { $0.value < $1.value }),
              language != .english, confidence >= 0.9 else { return nil }
        return language.rawValue
    }
}
