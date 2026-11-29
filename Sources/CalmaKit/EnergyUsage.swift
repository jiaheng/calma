import Foundation

/// CPU time each app used between two samples, in seconds, keyed by the app's bundle path.
public struct EnergyInterval: Equatable, Sendable {
    public var start: Date
    public var end: Date
    public var cpuSecondsByApp: [String: Double]

    public init(start: Date, end: Date, cpuSecondsByApp: [String: Double]) {
        self.start = start
        self.end = end
        self.cpuSecondsByApp = cpuSecondsByApp
    }
}

/// One app's recent energy use.
public struct AppEnergy: Equatable, Identifiable, Sendable {
    /// The app's bundle path, such as `/Applications/Safari.app`.
    public var id: String
    /// Average CPU use over the window, as a percentage of one core (can exceed 100).
    public var cpuPercent: Double

    public init(id: String, cpuPercent: Double) {
        self.id = id
        self.cpuPercent = cpuPercent
    }
}

/// A rolling window of samples that decides which apps are "using significant energy".
///
/// macOS's own list comes from private interfaces. Calma approximates it with sustained CPU use, the
/// biggest driver of Activity Monitor's Energy Impact: an app counts when its helpers and itself together
/// average more than `threshold` percent of one core over the last couple of minutes.
public struct EnergyWindow: Equatable, Sendable {
    public static let defaultDuration: TimeInterval = 120
    /// Below this much history the average is too noisy (a launch spike) to show.
    public static let minimumSpan: TimeInterval = 30
    public static let defaultThreshold: Double = 10
    public static let defaultLimit = 5

    public var duration: TimeInterval
    public private(set) var intervals: [EnergyInterval] = []

    public init(duration: TimeInterval = EnergyWindow.defaultDuration) {
        self.duration = duration
    }

    public mutating func add(_ interval: EnergyInterval) {
        intervals.append(interval)
        let cutoff = interval.end.addingTimeInterval(-duration)
        intervals.removeAll { $0.end <= cutoff }
    }

    public mutating func reset() {
        intervals.removeAll()
    }

    /// Seconds of history the window covers.
    public var span: TimeInterval {
        guard let first = intervals.first, let last = intervals.last else { return 0 }
        return last.end.timeIntervalSince(first.start)
    }

    /// Whether there's enough history to judge.
    public var isReady: Bool { span >= Self.minimumSpan }

    /// Average CPU per app over the window, as a percentage of one core.
    public func averageCPU() -> [String: Double] {
        let span = self.span
        guard span > 0 else { return [:] }
        var totals: [String: Double] = [:]
        for interval in intervals {
            for (app, seconds) in interval.cpuSecondsByApp { totals[app, default: 0] += seconds }
        }
        return totals.mapValues { $0 / span * 100 }
    }

    /// Apps averaging at least `threshold` percent of one core, heaviest first.
    public func significant(threshold: Double = EnergyWindow.defaultThreshold,
                            limit: Int = EnergyWindow.defaultLimit) -> [AppEnergy] {
        guard isReady else { return [] }
        return averageCPU()
            .filter { $0.value >= threshold }
            .map { AppEnergy(id: $0.key, cpuPercent: $0.value) }
            .sorted { $0.cpuPercent != $1.cpuPercent ? $0.cpuPercent > $1.cpuPercent : $0.id < $1.id }
            .prefix(limit)
            .map { $0 }
    }

    /// The outermost app bundle containing an executable, or `nil` for processes outside any app.
    ///
    /// Helpers live inside their app (`Google Chrome.app/Contents/Frameworks/…/Google Chrome Helper.app/…`),
    /// so the first `.app` component is the app a person recognises.
    public static func appBundlePath(forExecutable path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }
}
