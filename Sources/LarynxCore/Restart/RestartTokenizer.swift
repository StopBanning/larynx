import Foundation

/// The model's tokenizer: byte-level BPE, one word at a time, packed into overlapping windows of whole words.
/// Adapted from Hex (github.com/anomalyco/hex, MIT, © 2026 Christopher Langton; packaging/HEX-LICENSE.txt).
struct RestartTokenizer: Sendable {
    enum Failure: Error { case unsupported, missing(String) }
    struct Window { let words: Range<Int>; let ids: [Int32]; let first: [Int] }

    private struct File: Decodable {
        struct Added: Decodable { let id: UInt32; let content: String }
        struct Model: Decodable { let type: String; let vocab: [String: UInt32]; let merges: [Merge] }
        let added_tokens: [Added]
        let model: Model
    }
    private struct Merge: Decodable {
        let left: String, right: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            let pair = try (try? c.decode([String].self)) ?? c.decode(String.self).split(separator: " ", maxSplits: 1).map(String.init)
            guard pair.count == 2 else { throw Failure.unsupported }
            (left, right) = (pair[0], pair[1])
        }
    }

    /// The printable stand-in for each byte, as GPT-2 maps them.
    static let byteScalars: [String] = {
        var next: UInt32 = 256
        return (0..<256).map { byte in
            if (0x21...0x7E).contains(byte) || (0xA1...0xAC).contains(byte) || (0xAE...0xFF).contains(byte) { return String(Unicode.Scalar(byte)!) }
            defer { next += 1 }
            return String(Unicode.Scalar(next)!)
        }
    }()
    private static let pieces = try! NSRegularExpression(pattern: "'s|'t|'re|'ve|'m|'ll|'d| ?\\p{L}+| ?\\p{N}+| ?[^\\s\\p{L}\\p{N}]+|\\s+")

    private let bytes: [UInt32?]
    private let merges: [UInt64: (rank: Int, id: UInt32)]
    private let added: [String: UInt32]
    private let start: Int32, end: Int32

    init(json: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: json)
        guard file.model.type == "BPE" else { throw Failure.unsupported }
        let vocab = file.model.vocab
        bytes = Self.byteScalars.map { vocab[$0] }
        var table: [UInt64: (rank: Int, id: UInt32)] = [:]
        table.reserveCapacity(file.model.merges.count)
        for (rank, m) in file.model.merges.enumerated() {
            if let l = vocab[m.left], let r = vocab[m.right], let id = vocab[m.left + m.right], table[Self.key(l, r)] == nil { table[Self.key(l, r)] = (rank, id) }
        }
        merges = table
        added = Swift.Dictionary(file.added_tokens.map { ($0.content, $0.id) }, uniquingKeysWith: { a, _ in a })
        func special(_ name: String) throws -> Int32 {
            guard let id = file.added_tokens.first(where: { $0.content == name })?.id else { throw Failure.missing(name) }
            return Int32(id)
        }
        (start, end) = (try special("[CLS]"), try special("[SEP]"))
    }

    func special(_ name: String) throws -> Int32 {
        guard let id = added[name] else { throw Failure.missing(name) }
        return Int32(id)
    }

    func encode(_ word: String) -> [UInt32] {
        let text = word.precomposedStringWithCanonicalMapping
        var ids: [UInt32] = []
        for match in Self.pieces.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            var symbols = text[range].utf8.compactMap { bytes[Int($0)] }
            while symbols.count > 1 {
                var best: (rank: Int, id: UInt32)?, at = 0
                for i in 0..<(symbols.count - 1) {
                    if let m = merges[Self.key(symbols[i], symbols[i + 1])], m.rank < best?.rank ?? .max { best = m; at = i }
                }
                guard let best else { break }
                symbols[at] = best.id
                symbols.remove(at: at + 1)
            }
            ids += symbols
        }
        return ids
    }

    /// `first` is where each word's first token stands in `ids`.
    func windows(_ words: [String], limit: Int, prefix: [Int32], overlap: Int = 16) -> [Window] {
        let room = max(1, limit - 2 - prefix.count)
        let encoded = words.map { Array(encode($0).prefix(room)) }
        var windows: [Window] = []
        var from = 0
        while from < words.count {
            var ids = [start] + prefix, first: [Int] = [], to = from
            while to < words.count, ids.count - 1 - prefix.count + encoded[to].count <= room {
                first.append(ids.count)
                ids += encoded[to].map { Int32($0) }
                to += 1
            }
            windows.append(Window(words: from..<to, ids: ids + [end], first: first))
            if to == words.count { break }
            from = max(from + 1, to - min(overlap, to - from - 1))
        }
        return windows
    }

    private static func key(_ l: UInt32, _ r: UInt32) -> UInt64 { UInt64(l) << 32 | UInt64(r) }
}
