import Foundation

/// A microphone that stopped sending anything. Dec 11: a test app reset the webcam, and the next presses each got
/// 0.00 s of audio from a held key until Larynx was restarted; the device check didn't notice. A muted mic still
/// sends (silent) audio, so no audio at all means the connection, and restarting Larynx is the proven cure.
public struct DeadMic {
    /// Presses in a row with the key held a second or more and almost no audio at all.
    public private(set) var inARow = 0
    public init() {}

    /// Records one press. Returns true when Larynx should restart: the second dead press in a row, and no restart
    /// for this reason in the last 10 minutes (an unplugged mic must not restart it over and over).
    public mutating func press(heldSeconds: Double, audioSeconds: Double, lastRestart: Date?, now: Date = Date()) -> Bool {
        if audioSeconds >= 0.3 { inARow = 0; return false }
        guard heldSeconds >= 1.0, audioSeconds < 0.05 else { return false }
        inARow += 1
        guard inARow >= 2 else { return false }
        if let lastRestart, now.timeIntervalSince(lastRestart) < 600 { return false }
        inARow = 0
        return true
    }
}
