import CalmaKit
import Darwin
import Foundation

/// Measures the CPU time each app used since the previous sample.
///
/// Work is credited to the app responsible for it, the way macOS groups energy use: Chrome's helpers count
/// towards Chrome, and Safari's web content processes towards Safari. Only processes this user may inspect
/// are counted, which covers every app they're running. Not thread-safe; call from one queue.
public final class AppCPUSampler {
    private struct ProcessKey: Hashable {
        var pid: pid_t
        /// Distinguishes a reused pid from the process that had it before.
        var started: UInt64
    }

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t

    private var previous: [ProcessKey: UInt64] = [:]
    /// Resolved app per process; `.some(nil)` caches "not inside an app".
    private var apps: [ProcessKey: String?] = [:]
    private var lastSample: Date?
    private let timebase: mach_timebase_info_data_t
    /// `responsibility_get_pid_responsible_for_pid`, looked up at runtime: it isn't in the public headers.
    private let responsiblePID: ResponsibleFunction?

    public init() {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        timebase = info.denom == 0 ? mach_timebase_info_data_t(numer: 1, denom: 1) : info
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        responsiblePID = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid")
            .map { unsafeBitCast($0, to: ResponsibleFunction.self) }
    }

    /// Forgets the baseline, for example after the Mac wakes, so the next sample starts afresh.
    public func reset() {
        previous.removeAll()
        apps.removeAll()
        lastSample = nil
    }

    /// CPU seconds per app since the previous call. The first call only records a baseline and returns `nil`.
    public func sample(now: Date = Date()) -> EnergyInterval? {
        var current: [ProcessKey: UInt64] = [:]
        var byApp: [String: Double] = [:]
        let hasBaseline = lastSample != nil

        for pid in Self.allPIDs() where pid > 0 {
            guard let usage = Self.usage(of: pid) else { continue }
            let key = ProcessKey(pid: pid, started: usage.ri_proc_start_abstime)
            let total = usage.ri_user_time &+ usage.ri_system_time
            current[key] = total
            guard hasBaseline else { continue }
            // A process missing from the baseline started since the last sample, so all its time is new.
            let before = previous[key] ?? 0
            guard total > before, let app = app(for: key) else { continue }
            byApp[app, default: 0] += seconds(total - before)
        }

        previous = current
        apps = apps.filter { current[$0.key] != nil }
        defer { lastSample = now }
        guard let start = lastSample else { return nil }
        return EnergyInterval(start: start, end: now, cpuSecondsByApp: byApp)
    }

    // MARK: Helpers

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

    /// `ri_user_time` and `ri_system_time` are in Mach time units, which aren't nanoseconds on Apple Silicon.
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

    static func usage(of pid: pid_t) -> rusage_info_v2? {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        return result == 0 ? info : nil
    }

    static func executablePath(of pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}
