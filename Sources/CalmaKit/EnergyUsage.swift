import Foundation

/// Resources one process used over some period. Times are in seconds.
public struct ProcessUsage: Equatable, Sendable {
    /// Total processor time.
    public var cpuTime: Double
    /// Processor time split by quality of service. Together these can fall short of `cpuTime`.
    public var qosDefault: Double
    public var qosMaintenance: Double
    public var qosBackground: Double
    public var qosUtility: Double
    public var qosLegacy: Double
    public var qosUserInitiated: Double
    public var qosUserInteractive: Double
    /// Times the process woke the processor.
    public var wakeups: Double
    public var diskBytesRead: Double
    public var diskBytesWritten: Double

    public init(cpuTime: Double = 0, qosDefault: Double = 0, qosMaintenance: Double = 0, qosBackground: Double = 0,
                qosUtility: Double = 0, qosLegacy: Double = 0, qosUserInitiated: Double = 0,
                qosUserInteractive: Double = 0, wakeups: Double = 0, diskBytesRead: Double = 0,
                diskBytesWritten: Double = 0) {
        self.cpuTime = cpuTime
        self.qosDefault = qosDefault
        self.qosMaintenance = qosMaintenance
        self.qosBackground = qosBackground
        self.qosUtility = qosUtility
        self.qosLegacy = qosLegacy
        self.qosUserInitiated = qosUserInitiated
        self.qosUserInteractive = qosUserInteractive
        self.wakeups = wakeups
        self.diskBytesRead = diskBytesRead
        self.diskBytesWritten = diskBytesWritten
    }

    /// Usage between two cumulative readings of the same process. Counters never go backwards; if one
    /// appears to, it's treated as zero.
    public func since(_ earlier: ProcessUsage) -> ProcessUsage {
        func delta(_ path: KeyPath<ProcessUsage, Double>) -> Double { max(0, self[keyPath: path] - earlier[keyPath: path]) }
        return ProcessUsage(cpuTime: delta(\.cpuTime), qosDefault: delta(\.qosDefault),
                            qosMaintenance: delta(\.qosMaintenance), qosBackground: delta(\.qosBackground),
                            qosUtility: delta(\.qosUtility), qosLegacy: delta(\.qosLegacy),
                            qosUserInitiated: delta(\.qosUserInitiated), qosUserInteractive: delta(\.qosUserInteractive),
                            wakeups: delta(\.wakeups), diskBytesRead: delta(\.diskBytesRead),
                            diskBytesWritten: delta(\.diskBytesWritten))
    }
}

/// Apple's energy model, the one behind Activity Monitor's Energy Impact column.
///
/// macOS ships the weights for each Mac in `/usr/share/pmenergy/<board-id>.plist` under `energy_constants`.
/// Calma covers the processor, wakeup and disk terms. Graphics and network use per process aren't
/// available through public interfaces, so those terms are left out.
public struct EnergyModel: Equatable, Sendable {
    public var cpuTime = 1.0
    public var cpuWakeups = 0.0002
    public var diskBytesRead = 2.2e-9
    public var diskBytesWritten = 0.0
    public var qosDefault = 1.0
    public var qosBackground = 0.29
    public var qosUtility = 0.78
    public var qosLegacy = 1.0
    public var qosUserInitiated = 1.0
    public var qosUserInteractive = 1.0

    /// The weights in `default.plist`, used when a Mac's own file can't be read.
    public init() {}

    /// Reads the `energy_constants` dictionary of a pmenergy plist. Missing keys keep their defaults.
    public init(constants: [String: Double]) {
        self.init()
        cpuTime = constants["kcpu_time"] ?? cpuTime
        cpuWakeups = constants["kcpu_wakeups"] ?? cpuWakeups
        diskBytesRead = constants["kdiskio_bytesread"] ?? diskBytesRead
        diskBytesWritten = constants["kdiskio_byteswritten"] ?? diskBytesWritten
        qosDefault = constants["kqos_default"] ?? qosDefault
        qosBackground = constants["kqos_background"] ?? qosBackground
        qosUtility = constants["kqos_utility"] ?? qosUtility
        qosLegacy = constants["kqos_legacy"] ?? qosLegacy
        qosUserInitiated = constants["kqos_user_initiated"] ?? qosUserInitiated
        qosUserInteractive = constants["kqos_user_interactive"] ?? qosUserInteractive
    }

    /// Energy used, in Energy Impact × seconds ÷ 100. Divide by the interval and multiply by 100 to get
    /// the Energy Impact figure Activity Monitor shows.
    public func energy(_ usage: ProcessUsage) -> Double {
        let classified = usage.qosDefault + usage.qosMaintenance + usage.qosBackground + usage.qosUtility
            + usage.qosLegacy + usage.qosUserInitiated + usage.qosUserInteractive
        // Maintenance has no weight of its own in the model; it's the lowest band, like background.
        let weightedCPU = usage.qosDefault * qosDefault + usage.qosMaintenance * qosBackground
            + usage.qosBackground * qosBackground + usage.qosUtility * qosUtility + usage.qosLegacy * qosLegacy
            + usage.qosUserInitiated * qosUserInitiated + usage.qosUserInteractive * qosUserInteractive
            + max(0, usage.cpuTime - classified) * qosDefault
        return weightedCPU * cpuTime + usage.wakeups * cpuWakeups
            + usage.diskBytesRead * diskBytesRead + usage.diskBytesWritten * diskBytesWritten
    }
}

/// Energy each app used between two samples (see `EnergyModel.energy`), keyed by the app's bundle path.
public struct EnergyInterval: Equatable, Sendable {
    public var start: Date
    public var end: Date
    public var energyByApp: [String: Double]

    public init(start: Date, end: Date, energyByApp: [String: Double]) {
        self.start = start
        self.end = end
        self.energyByApp = energyByApp
    }
}

/// One app's recent energy use.
public struct AppEnergy: Equatable, Identifiable, Sendable {
    /// The app's bundle path, such as `/Applications/Safari.app`.
    public var id: String
    /// Average Energy Impact over the window, on Activity Monitor's scale.
    public var impact: Double

    public init(id: String, impact: Double) {
        self.id = id
        self.impact = impact
    }
}

/// How readily an app counts as "using significant energy".
public enum EnergySensitivity: String, CaseIterable, Sendable {
    /// Only very heavy apps.
    case low
    case medium
    /// Anything noticeably busy.
    case high

    public static let `default` = EnergySensitivity.medium

    /// The average Energy Impact an app must reach over the window.
    public var threshold: Double {
        switch self {
        case .low: return 60
        case .medium: return 30
        case .high: return 15
        }
    }
}

/// A rolling window of samples that decides which apps are "using significant energy".
///
/// macOS's own list comes from private interfaces with an unpublished rule. Calma approximates it: an app
/// counts when it and its helpers together average more than a threshold Energy Impact over the last five
/// minutes, so short bursts such as a page load don't count.
public struct EnergyWindow: Equatable, Sendable {
    public static let defaultDuration: TimeInterval = 300
    /// Below this much history the average is too noisy (a launch spike) to show.
    public static let minimumSpan: TimeInterval = 60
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

    /// Average Energy Impact per app over the window.
    public func averageImpact() -> [String: Double] {
        let span = self.span
        guard span > 0 else { return [:] }
        var totals: [String: Double] = [:]
        for interval in intervals {
            for (app, energy) in interval.energyByApp { totals[app, default: 0] += energy }
        }
        return totals.mapValues { $0 / span * 100 }
    }

    /// Apps averaging at least `threshold` Energy Impact, heaviest first.
    public func significant(threshold: Double = EnergySensitivity.default.threshold,
                            limit: Int = EnergyWindow.defaultLimit) -> [AppEnergy] {
        guard isReady else { return [] }
        return averageImpact()
            .filter { $0.value >= threshold }
            .map { AppEnergy(id: $0.key, impact: $0.value) }
            .sorted { $0.impact != $1.impact ? $0.impact > $1.impact : $0.id < $1.id }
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
