import CalmaKit
import Foundation

/// Wording for a `TimeEstimate`, such as "3h 42m remaining" or "80% in 35m".
enum TimeEstimateText {
    static func describe(_ estimate: TimeEstimate) -> String {
        switch estimate {
        case .untilEmpty(let minutes):
            return String(localized: "\(duration(minutes)) remaining")
        case .untilCharged(let target, let minutes) where target >= 100:
            return String(localized: "Full in \(duration(minutes))")
        case .untilCharged(let target, let minutes), .untilDrained(let target, let minutes):
            return String(localized: "\(target)% in \(duration(minutes))")
        case .calculating:
            return String(localized: "Estimating time…")
        }
    }

    static func duration(_ minutes: Int) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = minutes >= 60 ? [.hour, .minute] : [.minute]
        formatter.zeroFormattingBehavior = .dropAll
        return formatter.string(from: TimeInterval(minutes * 60)) ?? "\(minutes)m"
    }
}
