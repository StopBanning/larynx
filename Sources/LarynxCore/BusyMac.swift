import Foundation

/// What Larynx does differently when the rest of the Mac is busy.
public enum BusyMac {
    /// The live words in the pill while you talk. On a busy Mac they cost the final words: a preview still running at
    /// key-up made the paste 3 to 4 times more likely to take over a second (30 days to Dec 7: 15-22% against 4-6%
    /// at a load of 8 or more on 12 cores; p90 1.3-1.9 s against 0.5-0.7 s). So a busy Mac gets no preview, only a
    /// warm-up now and then to keep the speech model awake (without one, long dictations waited on it: Dec 10).
    /// Busy means a 1-minute load of two thirds of the cores or more. An unknown load counts as calm.
    public static func allowsPreview(load: Double?, cores: Int = ProcessInfo.processInfo.activeProcessorCount) -> Bool {
        guard let load, cores > 0 else { return true }
        return load < Double(cores) * 2 / 3
    }
}
