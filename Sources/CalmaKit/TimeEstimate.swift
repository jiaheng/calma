import Foundation

/// How long until the battery reaches the level it's heading for.
///
/// macOS's own "time to full" always means 100%, which is wrong whenever Calma holds a lower limit, so
/// for charging and draining Calma works out the time to its own target from capacity and current.
public enum TimeEstimate: Equatable, Sendable {
    /// On battery: minutes until empty, as macOS estimates it.
    case untilEmpty(minutes: Int)
    /// Charging up to `target` (the charge limit, or 100%).
    case untilCharged(target: Int, minutes: Int)
    /// Running from the battery while plugged in, down to `target`.
    case untilDrained(target: Int, minutes: Int)
    /// Heading somewhere, but there's no steady reading yet (for example just after plugging in).
    case calculating

    /// Estimates longer than this come from a trickle current and aren't worth showing.
    static let longestShown = 24 * 60

    /// - Parameters:
    ///   - state: the state shown to the user.
    ///   - level: the percentage shown to the user (macOS or true percentage).
    ///   - limit: the level charging stops at in normal operation. Pass 100 when nothing limits charging.
    /// - Returns: `nil` when the battery isn't heading anywhere (holding, paused, or already at its target).
    public static func make(state: ChargeState, level: Int, limit: Int, mode: ActiveMode,
                            battery: BatterySnapshot) -> TimeEstimate? {
        switch state {
        case .onBattery:
            return battery.timeToEmpty.map { .untilEmpty(minutes: $0) } ?? .calculating

        case .charging:
            let target = chargeTarget(mode: mode, limit: limit)
            guard level < target else { return nil }
            if target >= 100, let full = battery.timeToFull {
                return .untilCharged(target: 100, minutes: full)
            }
            guard let minutes = linearMinutes(from: level, to: target, battery: battery, charging: true) else {
                return .calculating
            }
            return minutes <= longestShown ? .untilCharged(target: target, minutes: minutes) : nil

        case .draining:
            let target = drainTarget(mode: mode, limit: limit)
            guard level > target else { return nil }
            guard let minutes = linearMinutes(from: level, to: target, battery: battery, charging: false) else {
                return .calculating
            }
            return minutes <= longestShown ? .untilDrained(target: target, minutes: minutes) : nil

        case .paused, .heatPaused:
            return nil
        }
    }

    static func chargeTarget(mode: ActiveMode, limit: Int) -> Int {
        switch mode {
        case .fullCharge, .recalibrate: return 100
        case .normal, .drain: return min(100, limit)
        }
    }

    static func drainTarget(mode: ActiveMode, limit: Int) -> Int {
        switch mode {
        case .drain(let target): return target
        case .recalibrate: return CalmaLimits.recalibrationLowPoint
        case .normal, .fullCharge: return limit
        }
    }

    /// Minutes to move `level` to `target` at the battery's current average rate.
    ///
    /// Charging slows near 100%, but below typical limits it runs at a near-constant current, so a
    /// straight line is close enough. Returns `nil` when the current is missing or flowing the wrong way.
    static func linearMinutes(from level: Int, to target: Int, battery: BatterySnapshot, charging: Bool) -> Int? {
        guard let capacity = battery.fullChargeCapacity, capacity > 0, let amperage = battery.amperage else { return nil }
        let rate = Double(charging ? amperage : -amperage)
        guard rate > 0 else { return nil }
        let milliampHours = Double(abs(target - level)) / 100 * Double(capacity)
        return max(1, Int((milliampHours / rate * 60).rounded(.up)))
    }
}
