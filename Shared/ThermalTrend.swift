import Foundation

/// Which way this Mac's temperature has been going over the last few minutes.
enum ThermalTrend: String, Codable, Equatable, CaseIterable {
    case cooling, steady, rising
}

/// The last three minutes of thermal readings, and the direction they show.
///
/// A value type with no clock of its own, like `SafetyEngine`, which owns the
/// one instance and adds a reading every tick.
struct ThermalHistory: Equatable {
    static let window: TimeInterval = 180

    private struct Reading: Equatable {
        let level: ThermalLevel
        let at: Date
    }

    /// Oldest first.
    private var readings: [Reading] = []

    mutating func record(_ level: ThermalLevel, at now: Date) {
        // Readings from the future go too: the clock has been set back, and
        // they would otherwise outlive the window by however far it moved.
        readings.removeAll { now.timeIntervalSince($0.at) > Self.window || $0.at > now }
        readings.append(Reading(level: level, at: now))
    }

    /// The level at the start of the window, and the latest one.
    var earliest: ThermalLevel? { readings.first?.level }
    var latest: ThermalLevel? { readings.last?.level }

    /// Rising or cooling only if the readings went one way throughout. A Mac
    /// hovering between two levels is steady, whichever one it was last seen at.
    var trend: ThermalTrend {
        guard let earliest, let latest, earliest != latest else { return .steady }
        let steps = zip(readings, readings.dropFirst())
        if latest > earliest {
            return steps.allSatisfy { $0.level <= $1.level } ? .rising : .steady
        }
        return steps.allSatisfy { $0.level >= $1.level } ? .cooling : .steady
    }
}
