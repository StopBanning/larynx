import Foundation

/// Turns the model's scores into cuts: the most likely legal run of labels, then only the cuts it is sure enough of.
/// Adapted from Hex (github.com/anomalyco/hex, MIT, © 2026 Christopher Langton; packaging/HEX-LICENSE.txt).
///
/// Labels: 0 keep, 1-2 opener, 3-6 filler, 7-10 restart (single, begin, inside, end), 11-12 what was said wrongly,
/// 13-14 the cue after it ("I mean").
struct RestartDecoder: Sendable {
    static let labels = ["KEEP", "B_OPENER", "I_OPENER", "S_FILLER", "B_FILLER", "I_FILLER", "E_FILLER", "S_RESTART",
                         "B_RESTART", "I_RESTART", "E_RESTART", "B_REPARANDUM", "I_REPARANDUM", "B_CUE", "I_CUE"]
    private static let count = labels.count
    private let start: [Double], end: [Double], step: [[Double]], floor: Double

    init(start: [Double], end: [Double], transitions: [[Double]], keepBias: Double, floor: Double) {
        let n = Self.count
        let never = -Double.infinity
        self.floor = floor
        self.start = (0..<n).map { Self.begins($0) ? start[$0] - ($0 == 0 ? 0 : keepBias) : never }
        self.end = (0..<n).map { [4, 5, 8, 9, 11, 12].contains($0) ? never : end[$0] }
        self.step = (0..<n).map { i in (0..<n).map { j in Self.allowed(i, j) ? transitions[i][j] - (i == 0 && j != 0 ? keepBias : 0) : never } }
    }

    private static func begins(_ j: Int) -> Bool { [0, 1, 3, 4, 7, 8, 11].contains(j) }
    private static func allowed(_ i: Int, _ j: Int) -> Bool {
        switch i {
        case 4, 5: return j == 5 || j == 6
        case 8, 9: return j == 9 || j == 10
        case 11, 12: return j == 12 || j == 13
        case 1, 2: return j == 2 || begins(j)
        case 13, 14: return j == 14 || begins(j)
        default: return begins(j)
        }
    }

    /// The runs of words to cut, one row of scores per word. Fillers are the rules' business: a run of nothing else is
    /// left alone, and a run that opens with them starts after them.
    func cuts(_ scores: [[Float]]) -> [Range<Int>] {
        guard !scores.isEmpty else { return [] }
        let n = Self.count
        // Openers ("So,", "Well,") are the speaker's to keep.
        let rows = scores.map { row in row.indices.map { $0 == 1 || $0 == 2 ? -Double.infinity : Double(row[$0]) } }

        var best = (0..<n).map { start[$0] + rows[0][$0] }
        var back: [[Int]] = [Array(repeating: 0, count: n)]
        for row in rows.dropFirst() {
            let from = (0..<n).map { j in Self.top((0..<n).map { best[$0] + step[$0][j] }) }
            best = (0..<n).map { best[from[$0]] + step[from[$0]][$0] + row[$0] }
            back.append(from)
        }
        var path = Array(repeating: 0, count: rows.count)
        path[rows.count - 1] = Self.top((0..<n).map { best[$0] + end[$0] })
        for t in stride(from: rows.count - 1, to: 0, by: -1) { path[t - 1] = back[t][path[t]] }
        guard path.contains(where: { $0 != 0 }) else { return [] }

        // How likely is it that every word of a cut goes, over all the ways to label the rest?
        func forward(_ row: [Double], _ previous: [Double]) -> [Double] {
            (0..<n).map { j in row[j] + Self.sum((0..<n).map { previous[$0] + step[$0][j] }) }
        }
        var ahead = [(0..<n).map { start[$0] + rows[0][$0] }]
        for row in rows.dropFirst() { ahead.append(forward(row, ahead[ahead.count - 1])) }
        var behind = Array(repeating: end, count: rows.count)
        for t in stride(from: rows.count - 2, through: 0, by: -1) {
            behind[t] = (0..<n).map { i in Self.sum((0..<n).map { step[i][$0] + rows[t + 1][$0] + behind[t + 1][$0] }) }
        }
        let all = Self.sum((0..<n).map { ahead[rows.count - 1][$0] + end[$0] })
        guard all.isFinite else { return [] }

        var found: [Range<Int>] = []
        var a = 0
        while a < path.count {
            guard path[a] != 0 else { a += 1; continue }
            let b = path[a...].firstIndex(of: 0) ?? path.count
            var inside = ahead[a]
            inside[0] = -.infinity
            for t in (a + 1)..<max(b, a + 1) { inside = forward(rows[t], inside); inside[0] = -.infinity }
            if exp(Self.sum((0..<n).map { inside[$0] + behind[b - 1][$0] }) - all) >= floor,
               let from = path[a..<b].firstIndex(where: { !(3...6).contains($0) }) { found.append(from..<b) }
            a = b
        }
        return found
    }

    private static func top(_ values: [Double]) -> Int {
        var best = 0
        for i in values.indices where values[i] > values[best] { best = i }
        return best
    }
    /// log(sum(exp(values)))
    private static func sum(_ values: [Double]) -> Double {
        let peak = values.max() ?? -.infinity
        return peak.isFinite ? peak + log(values.reduce(0) { $0 + exp($1 - peak) }) : -.infinity
    }
}
