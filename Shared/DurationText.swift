import Foundation

/// "2h 15m", "45m", "2m 40s", "30s". Two units at most and none that are zero,
/// so a caller that does not want seconds passes a whole number of minutes.
func compactDurationText(_ interval: TimeInterval) -> String {
    let seconds = Int(max(0, interval))
    let units = seconds >= 3_600
        ? [(seconds / 3_600, "h"), (seconds % 3_600 / 60, "m")]
        : [(seconds / 60, "m"), (seconds % 60, "s")]
    let shown = units.filter { $0.0 > 0 }.map { "\($0.0)\($0.1)" }
    return shown.isEmpty ? "0s" : shown.joined(separator: " ")
}
