import CoreML
import Foundation

/// Finds restarts the rules leave ("it's really it was really good"), with the small tagger that Hex trained and
/// published (CleanupTaggerV3.1, Apache 2.0: github.com/anomalyco/hex/releases/tag/model-cleanup-tagger-3).
///
/// In shadow for now: Larynx never downloads the model, and with it in place it only records what it would cut. Its
/// folder holds the release's `runtime.json` and `tokenizer.json`, and `CleanupTaggerV3.mlmodelc` compiled from its
/// `.mlpackage` (`xcrun coremlcompiler compile`).
public actor RestartTagger {
    /// Beside the speech models; `LARYNX_DATA_DIR` moves it like the rest.
    public static let shared = RestartTagger(folder: Settings.defaultURL.deletingLastPathComponent().appendingPathComponent("models/restart-tagger", isDirectory: true))

    enum Failure: Error { case badModel(String) }

    private struct Runtime: Decodable {
        struct CRF: Decodable { let start: [Double]; let end: [Double]; let trans: [[Double]] }
        struct Decode: Decodable { let keep_bias: Double; let min_span_prob: Double }
        struct Schema: Decodable { let heads: [String: [String]] }
        let schema_version: Int
        let max_seq_len: Int
        let action_crf: CRF
        let decode: Decode
        let decode_by_asr: [String: Decode]?
        let schema: Schema
    }
    private struct Loaded { let model: MLModel; let tokenizer: RestartTokenizer; let decoder: RestartDecoder; let limit: Int; let prefix: [Int32] }

    private nonisolated let folder: URL
    private nonisolated var modelURL: URL { folder.appendingPathComponent("CleanupTaggerV3.mlmodelc", isDirectory: true) }
    private var loaded: Loaded?
    /// Why the model could not be used; it is not tried again until the next launch.
    public private(set) var failure: String?

    public init(folder: URL) { self.folder = folder }

    public nonisolated var isInstalled: Bool { FileManager.default.fileExists(atPath: modelURL.path) }

    /// `text` without its restarts, or nil when there are none (or no model). Loads the model on first use, about a second.
    public func proposal(_ text: String) -> String? {
        guard isInstalled, failure == nil else { return nil }
        do {
            let state = try loaded ?? load()
            loaded = state
            var changed = false
            let lines = try text.components(separatedBy: "\n").map { line -> String in
                let split = RestartText(line)
                guard split.words.count > 1, let shorter = split.cutting(state.decoder.cuts(try scores(split.modelWords, state))) else { return line }
                changed = true
                return shorter
            }
            return changed ? lines.joined(separator: "\n") : nil
        } catch {
            failure = "\(error)"
            loaded = nil
            return nil
        }
    }

    private func load() throws -> Loaded {
        let runtime = try JSONDecoder().decode(Runtime.self, from: Data(contentsOf: folder.appendingPathComponent("runtime.json")))
        let n = RestartDecoder.labels.count, crf = runtime.action_crf
        guard runtime.schema_version == 3, (5...512).contains(runtime.max_seq_len), runtime.schema.heads["action"] == RestartDecoder.labels,
              crf.start.count == n, crf.end.count == n, crf.trans.count == n, crf.trans.allSatisfy({ $0.count == n }) else { throw Failure.badModel("runtime.json") }
        let tokenizer = try RestartTokenizer(json: Data(contentsOf: folder.appendingPathComponent("tokenizer.json")))
        let settings = runtime.decode_by_asr?["parakeet"] ?? runtime.decode
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly  // its 8-bit weights give wrong answers on the GPU and Neural Engine (Hex's finding)
        return Loaded(model: try MLModel(contentsOf: modelURL, configuration: configuration), tokenizer: tokenizer,
                      decoder: RestartDecoder(start: crf.start, end: crf.end, transitions: crf.trans, keepBias: settings.keep_bias, floor: settings.min_span_prob),
                      limit: runtime.max_seq_len, prefix: [try tokenizer.special("<asr:parakeet>"), try tokenizer.special("<style:prose>")])
    }

    /// One row of label scores per word, each from the window where the word stands furthest from an edge.
    private func scores(_ words: [String], _ state: Loaded) throws -> [[Float]] {
        var rows = Array(repeating: [Float](), count: words.count)
        var margins = Array(repeating: 0, count: words.count)
        for window in state.tokenizer.windows(words, limit: state.limit, prefix: state.prefix) {
            let size = [1, NSNumber(value: window.ids.count)]
            let ids = try MLMultiArray(shape: size, dataType: .int32), mask = try MLMultiArray(shape: size, dataType: .int32)
            for (i, id) in window.ids.enumerated() { ids[i] = NSNumber(value: id); mask[i] = 1 }
            let output = try state.model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["input_ids": ids, "attention_mask": mask]))
            let labels = RestartDecoder.labels.count
            guard let head = output.featureValue(for: "action_logits")?.multiArrayValue,
                  head.shape.map(\.intValue) == [1, window.ids.count, labels] else { throw Failure.badModel("action_logits") }
            for (local, token) in window.first.enumerated() {
                let word = window.words.lowerBound + local, margin = min(local, window.first.count - 1 - local) + 1
                guard margin > margins[word] else { continue }
                margins[word] = margin
                rows[word] = (0..<labels).map { head[[0, NSNumber(value: token), NSNumber(value: $0)]].floatValue }
                guard rows[word].allSatisfy(\.isFinite) else { throw Failure.badModel("scores") }
            }
        }
        guard !margins.contains(0) else { throw Failure.badModel("a word without scores") }
        return rows
    }
}
