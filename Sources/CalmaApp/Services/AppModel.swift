import AppKit
import CalmaHardware
import CalmaKit
import Combine
import Foundation

/// Whether the privileged helper is reachable.
enum HelperState: Equatable {
    case checking
    case running
    case notInstalled
    case error(String)
}

/// Single source of truth for the UI. Talks to `calmad`, falls back to local battery reads.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var status: CalmaStatus?
    @Published private(set) var localBattery: BatterySnapshot?
    @Published private(set) var helperState: HelperState = .checking
    @Published var lastError: String?
    @Published var busy = false
    /// Local slider value while dragging, so the UI doesn't jump back between polls.
    @Published var pendingLimit: Int?

    let isPreview: Bool
    /// Apps using significant energy, for the popover.
    let energy: EnergyMonitor
    private var pollTimer: Timer?
    private var heartbeatTimer: Timer?
    private var powerObserver: PowerSourceObserver?
    private var fastPolling = false
    private let reader: BatteryReader?

    init() {
        isPreview = false
        reader = BatteryReader()
        let sensitivity = UserDefaults.standard.string(forKey: AppearanceKeys.significantEnergySensitivity)
            .flatMap(EnergySensitivity.init(rawValue:)) ?? .default
        energy = EnergyMonitor(sensitivity: sensitivity)
    }

    /// Fixed-data model for screenshots and previews. Never touches the daemon or hardware.
    init(preview status: CalmaStatus, energy: [AppEnergy] = []) {
        isPreview = true
        reader = nil
        self.energy = EnergyMonitor(preview: energy)
        self.status = status
        self.localBattery = status.battery
        self.helperState = .running
    }

    // MARK: Derived state

    var battery: BatterySnapshot? { status?.battery ?? localBattery }
    var settings: CalmaSettings { status?.settings ?? .defaults }
    var capabilities: Capabilities { status?.capabilities ?? .none }
    var runtime: RuntimeState { status?.runtime ?? RuntimeState() }

    var level: Int? {
        guard let battery else { return nil }
        return battery.effectivePercentage(useHardware: settings.useHardwarePercentage)
    }

    var chargeState: ChargeState {
        if let status { return status.state }
        guard let battery else { return .onBattery }
        if !battery.isPluggedIn { return .onBattery }
        return battery.isCharging ? .charging : .paused
    }

    var canControl: Bool { helperState == .running && capabilities.canInhibitCharging }
    var canDrain: Bool { helperState == .running && capabilities.canDrain && capabilities.canInhibitCharging }
    /// Charge control works, but this Mac has no adapter-disable key, so it can't run from battery while plugged in.
    var isDrainUnsupported: Bool { canControl && !capabilities.canDrain }
    /// The helper is running, but this firmware has no documented charge-control key (e.g. macOS 27).
    var isMonitoringOnly: Bool { helperState == .running && capabilities.backend == .unsupported }

    /// Commands the helper would refuse on this Mac. The UI disables them; this also stops
    /// stray senders (text fields, URL links) from surfacing the refusal as an error.
    private func isUnavailable(_ command: CalmaCommand) -> Bool {
        guard helperState == .running else { return false }
        switch command {
        case .setChargeLimit, .setChargingPaused, .startFullCharge:
            return !capabilities.canInhibitCharging
        case .startDrain, .startRecalibration:
            return !(capabilities.canDrain && capabilities.canInhibitCharging)
        default:
            return false
        }
    }

    /// The level charging stops at: Calma's limit, macOS's own limit in monitoring mode, or 100% without the helper.
    private var effectiveLimit: Int {
        guard status != nil else { return 100 }
        if isMonitoringOnly { return capabilities.nativeChargeLimit ?? 100 }
        return settings.chargeLimit
    }

    /// Time until empty, or until the battery reaches the level it's charging or draining to.
    var timeEstimate: TimeEstimate? {
        guard var battery else { return nil }
        // A helper from an older Calma doesn't send macOS's estimates; read them locally instead.
        if battery.timeToEmpty == nil { battery.timeToEmpty = localBattery?.timeToEmpty }
        if battery.timeToFull == nil { battery.timeToFull = localBattery?.timeToFull }
        return TimeEstimate.make(state: chargeState, level: level ?? battery.percentage, limit: effectiveLimit,
                                 mode: runtime.mode, battery: battery)
    }

    var summary: String {
        if let status { return status.summary }
        guard let battery else { return String(localized: "No battery found") }
        if !battery.isPluggedIn { return String(localized: "On battery") }
        return battery.isCharging ? String(localized: "Charging") : String(localized: "Plugged in")
    }

    // MARK: Lifecycle

    func start() {
        guard !isPreview, pollTimer == nil else { return }
        refresh()
        schedulePolling()
        let heartbeat = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sendQuietly(.appHeartbeat) }
        }
        // Lets macOS fire the timer together with other wakeups. The helper waits 90 s before giving up.
        heartbeat.tolerance = 2
        heartbeatTimer = heartbeat
        powerObserver = PowerSourceObserver { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        energy.setEnabled(UserDefaults.standard.object(forKey: AppearanceKeys.showSignificantEnergy) as? Bool ?? true)
    }

    /// A Calma window that shows live status.
    enum Surface {
        case popover
        case settings
    }

    private var visibleSurfaces: Set<Surface> = []

    /// Call when the popover or settings window comes on screen or leaves it.
    func surface(_ surface: Surface, visible: Bool) {
        if visible { visibleSurfaces.insert(surface) } else { visibleSurfaces.remove(surface) }
        setFastPolling(!visibleSurfaces.isEmpty)
    }

    /// Poll every 5 s while a Calma window is visible, every 30 s otherwise.
    private func setFastPolling(_ fast: Bool) {
        guard fast != fastPolling else { return }
        fastPolling = fast
        schedulePolling()
        if fast { refresh() }
    }

    private func schedulePolling() {
        guard !isPreview else { return }
        pollTimer?.invalidate()
        let interval: TimeInterval = fastPolling ? 5 : 30
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        // Lets macOS fire the timer together with other wakeups instead of waking the Mac just for Calma.
        timer.tolerance = interval / 10
        pollTimer = timer
    }

    func refresh() {
        guard !isPreview else { return }
        let reader = self.reader
        // The helper's status already carries the battery reading, so reading it again here only repeats the
        // work. The local reading is needed without a helper, and for the time estimates an older helper omits.
        let helperCoversBattery = helperState == .running && !helperOutdated
        Task.detached(priority: .utility) {
            let local = helperCoversBattery ? nil : reader?.read()
            do {
                let response = try CalmaClient.send(.status, timeout: 3)
                if let status = response.status {
                    await MainActor.run { self.apply(local: local, status: status, helperState: .running) }
                } else {
                    let fallback = local ?? reader?.read()
                    await MainActor.run {
                        self.apply(local: fallback, status: self.status,
                                   helperState: .error(response.error ?? "Unknown error"))
                    }
                }
            } catch CalmaIPCError.daemonNotRunning {
                // The helper has gone, so the reading skipped above is needed after all.
                let fallback = local ?? reader?.read()
                await MainActor.run { self.apply(local: fallback, status: nil, helperState: .notInstalled) }
            } catch {
                let fallback = local ?? reader?.read()
                await MainActor.run {
                    self.apply(local: fallback, status: nil, helperState: .error(String(describing: error)))
                }
            }
        }
    }

    /// Stores a poll result, publishing only what changed. Most polls change nothing, and an unconditional
    /// assignment would make every view redraw each time, including those in closed windows.
    private func apply(local: BatterySnapshot?, status: CalmaStatus?, helperState: HelperState) {
        if localBattery != local { localBattery = local }
        if self.status != status { self.status = status }
        if self.helperState != helperState { self.helperState = helperState }
    }

    func appWillQuit() {
        guard !isPreview else { return }
        _ = try? CalmaClient.send(.appWillQuit, timeout: 1)
    }

    // MARK: Commands

    /// Sends a command and refreshes status from the response.
    func send(_ command: CalmaCommand) {
        guard !isPreview else { return }
        guard !isUnavailable(command) else {
            pendingLimit = nil
            return
        }
        busy = true
        Task.detached(priority: .userInitiated) {
            let result: Result<CalmaResponse, Error> = Result { try CalmaClient.send(command) }
            await MainActor.run {
                self.busy = false
                switch result {
                case .success(let response):
                    if let status = response.status {
                        self.status = status
                        self.helperState = .running
                    } else {
                        self.refresh()
                    }
                    if !response.ok { self.lastError = response.error ?? String(localized: "Calma couldn't do that.") }
                    self.pendingLimit = nil
                case .failure(let error):
                    self.lastError = String(describing: error)
                    self.pendingLimit = nil
                    if case CalmaIPCError.daemonNotRunning = error { self.helperState = .notInstalled }
                    self.refresh()
                }
            }
        }
    }

    private func sendQuietly(_ command: CalmaCommand) {
        Task.detached(priority: .background) { _ = try? CalmaClient.send(command, timeout: 2) }
    }

    /// Edit a copy of the current settings and send it to the daemon.
    func updateSettings(_ change: (inout CalmaSettings) -> Void) {
        guard var current = status?.settings else { return }
        change(&current)
        current.sanitize()
        if var optimistic = status {
            optimistic.settings = current
            status = optimistic
        }
        send(.updateSettings(current))
    }

    func setChargeLimit(_ limit: Int) {
        pendingLimit = limit
        send(.setChargeLimit(limit))
    }

    // MARK: Helper management

    var bundleResources: String { Bundle.main.resourcePath ?? "" }

    func installHelper() {
        runPrivileged(script: "'\(escaped(bundleResources))/install-daemon.sh' '\(escaped(bundleResources))'",
                      success: String(localized: "Helper installed."))
    }

    /// True when the running helper was built from a different Calma version than this app,
    /// e.g. after the app was updated but the helper wasn't.
    var helperOutdated: Bool {
        guard helperState == .running, let version = status?.daemonVersion else { return false }
        return version != CalmaVersion.current
    }

    /// Replaces the installed helper with the copy bundled in this app. The install script
    /// stops the old helper first (restoring stock charging) and keeps the saved settings.
    func reinstallHelper() {
        let wasOutdated = helperOutdated
        runPrivileged(script: "'\(escaped(bundleResources))/install-daemon.sh' '\(escaped(bundleResources))'",
                      success: wasOutdated
                          ? String(localized: "Helper updated to \(CalmaVersion.current).")
                          : String(localized: "Helper reinstalled."))
    }

    func uninstallHelper() {
        runPrivileged(script: "'\(escaped(bundleResources))/uninstall-daemon.sh'",
                      success: String(localized: "Helper removed. Charging is back to normal."))
    }

    func installCommandLineTool() {
        runPrivileged(script: "mkdir -p /usr/local/bin && ln -sf '\(escaped(bundleResources))/calma' /usr/local/bin/calma",
                      success: String(localized: "Installed the calma command at /usr/local/bin/calma."))
    }

    @Published var infoMessage: String?

    private func escaped(_ path: String) -> String {
        path.replacingOccurrences(of: "'", with: "'\\''").replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func runPrivileged(script: String, success: String) {
        guard !isPreview else { return }
        busy = true
        let source = "do shell script \"\(script)\" with administrator privileges"
        DispatchQueue.global(qos: .userInitiated).async {
            var errorInfo: NSDictionary?
            let appleScript = NSAppleScript(source: source)
            appleScript?.executeAndReturnError(&errorInfo)
            let message = errorInfo?[NSAppleScript.errorMessage] as? String
            let cancelled = (errorInfo?[NSAppleScript.errorNumber] as? Int) == -128
            DispatchQueue.main.async {
                self.busy = false
                if let message, !cancelled {
                    self.lastError = message
                } else if errorInfo == nil {
                    self.infoMessage = success
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
            }
        }
    }
}
