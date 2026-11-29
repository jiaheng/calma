import CalmaKit
import Darwin
import Foundation
import IOKit

/// Measures the energy each app used since the previous sample, with the same model Activity Monitor uses
/// for Energy Impact.
///
/// Work is credited to the app responsible for it, the way macOS groups energy use: Chrome's helpers count
/// towards Chrome, and Safari's web content processes towards Safari. Only processes this user may inspect
/// are counted, which covers every app they're running. Not thread-safe; call from one queue.
public final class AppEnergySampler {
    private struct ProcessKey: Hashable {
        var pid: pid_t
        /// Distinguishes a reused pid from the process that had it before.
        var started: UInt64
    }

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t

    public let model: EnergyModel
    private var previous: [ProcessKey: ProcessUsage] = [:]
    /// Resolved app per process; `.some(nil)` caches "not inside an app".
    private var apps: [ProcessKey: String?] = [:]
    private var lastSample: Date?
    private let timebase: mach_timebase_info_data_t
    /// `responsibility_get_pid_responsible_for_pid`, looked up at runtime: it isn't in the public headers.
    private let responsiblePID: ResponsibleFunction?

    public init(model: EnergyModel = AppEnergySampler.loadEnergyModel()) {
        self.model = model
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebase = info.denom == 0 ? mach_timebase_info_data_t(numer: 1, denom: 1) : info
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        responsiblePID = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid")
            .map { unsafeBitCast($0, to: ResponsibleFunction.self) }
    }

    /// Forgets the baseline so the next sample starts afresh.
    public func reset() {
        previous.removeAll()
        apps.removeAll()
        lastSample = nil
    }

    /// Energy per app since the previous call. The first call only records a baseline and returns `nil`.
    public func sample(now: Date = Date()) -> EnergyInterval? {
        var current: [ProcessKey: ProcessUsage] = [:]
        var byApp: [String: Double] = [:]
        let hasBaseline = lastSample != nil

        for pid in Self.allPIDs() where pid > 0 {
            guard let info = Self.rusage(of: pid) else { continue }
            let key = ProcessKey(pid: pid, started: info.ri_proc_start_abstime)
            let usage = usage(from: info)
            current[key] = usage
            guard hasBaseline else { continue }
            // A process missing from the baseline started since the last sample, so all its use is new.
            let energy = model.energy(usage.since(previous[key] ?? ProcessUsage()))
            guard energy > 0, let app = app(for: key) else { continue }
            byApp[app, default: 0] += energy
        }

        previous = current
        apps = apps.filter { current[$0.key] != nil }
        defer { lastSample = now }
        guard let start = lastSample else { return nil }
        return EnergyInterval(start: start, end: now, energyByApp: byApp)
    }

    // MARK: Energy model

    /// This Mac's energy weights from `/usr/share/pmenergy`, falling back to `default.plist`, then to
    /// built-in defaults.
    public static func loadEnergyModel() -> EnergyModel {
        let directory = "/usr/share/pmenergy/"
        let candidates = [boardID().map { directory + $0 + ".plist" }, directory + "default.plist"].compactMap { $0 }
        for path in candidates {
            guard let data = FileManager.default.contents(atPath: path),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let constants = plist["energy_constants"] as? [String: Any] else { continue }
            let numbers = constants.compactMapValues { ($0 as? NSNumber)?.doubleValue }
            if !numbers.isEmpty { return EnergyModel(constants: numbers) }
        }
        return EnergyModel()
    }

    static func boardID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "board-id" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() else { return nil }
        let raw: String?
        if let data = value as? Data {
            raw = String(data: data, encoding: .utf8)
        } else {
            raw = value as? String
        }
        let trimmed = raw?.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
        guard let trimmed, !trimmed.isEmpty, !trimmed.contains("/") else { return nil }
        return trimmed
    }

    // MARK: Helpers

    private func usage(from info: rusage_info_v4) -> ProcessUsage {
        ProcessUsage(cpuTime: seconds(info.ri_user_time &+ info.ri_system_time),
                     qosDefault: seconds(info.ri_cpu_time_qos_default),
                     qosMaintenance: seconds(info.ri_cpu_time_qos_maintenance),
                     qosBackground: seconds(info.ri_cpu_time_qos_background),
                     qosUtility: seconds(info.ri_cpu_time_qos_utility),
                     qosLegacy: seconds(info.ri_cpu_time_qos_legacy),
                     qosUserInitiated: seconds(info.ri_cpu_time_qos_user_initiated),
                     qosUserInteractive: seconds(info.ri_cpu_time_qos_user_interactive),
                     wakeups: Double(info.ri_interrupt_wkups),
                     diskBytesRead: Double(info.ri_diskio_bytesread),
                     diskBytesWritten: Double(info.ri_diskio_byteswritten))
    }

    private func app(for key: ProcessKey) -> String? {
        if let cached = apps[key] { return cached }
        var resolved: String?
        if let responsiblePID {
            let owner = responsiblePID(key.pid)
            if owner > 0, let path = Self.executablePath(of: owner) {
                resolved = EnergyWindow.appBundlePath(forExecutable: path)
            }
        }
        if resolved == nil, let path = Self.executablePath(of: key.pid) {
            resolved = EnergyWindow.appBundlePath(forExecutable: path)
        }
        apps[key] = .some(resolved)
        return resolved
    }

    /// Processor times from `proc_pid_rusage` are in Mach time units, which aren't nanoseconds on Apple Silicon.
    private func seconds(_ machTime: UInt64) -> Double {
        Double(machTime) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }

    static func allPIDs() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 64)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        return Array(pids.prefix(Int(count)))
    }

    static func rusage(of pid: pid_t) -> rusage_info_v4? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? info : nil
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
