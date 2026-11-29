import AppKit
import CalmaHardware
import CalmaKit
import Foundation

/// Keeps a rolling list of apps using significant energy, like the macOS battery menu.
///
/// Samples every 15 seconds on a background queue, all the time, so the list is ready the moment the
/// popover opens. One sample reads a few hundred process records and takes a few milliseconds.
@MainActor
final class EnergyMonitor: ObservableObject {
    @Published private(set) var apps: [AppEnergy] = []
    /// False until there's enough history to judge (about half a minute after starting).
    @Published private(set) var isReady = false
    @Published private(set) var isRunning = false

    static let interval: TimeInterval = 15
    private let isPreview: Bool
    private var timer: DispatchSourceTimer?
    private let worker = Worker()

    init() {
        isPreview = false
    }

    /// Fixed data for screenshots. Never samples.
    init(preview apps: [AppEnergy]) {
        isPreview = true
        self.apps = apps
        isReady = true
        isRunning = true
    }

    func setEnabled(_ enabled: Bool) {
        if enabled { start() } else { stop() }
    }

    func start() {
        guard !isPreview, timer == nil else { return }
        isRunning = true
        let timer = DispatchSource.makeTimerSource(queue: worker.queue)
        timer.schedule(deadline: .now(), repeating: Self.interval, leeway: .seconds(5))
        let worker = self.worker
        timer.setEventHandler { [weak self] in
            let (apps, ready) = worker.tick()
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                if self.apps != apps { self.apps = apps }
                if self.isReady != ready { self.isReady = ready }
            }
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        guard !isPreview else { return }
        timer?.cancel()
        timer = nil
        isRunning = false
        apps = []
        isReady = false
        worker.queue.async { [worker] in worker.reset() }
    }

    /// Display name for an app bundle path, such as "Google Chrome".
    static func name(of app: AppEnergy) -> String {
        FileManager.default.displayName(atPath: app.id)
    }

    static func icon(of app: AppEnergy) -> NSImage {
        NSWorkspace.shared.icon(forFile: app.id)
    }

    /// Brings the app to the front.
    static func activate(_ app: AppEnergy) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: app.id), configuration: configuration)
    }

    /// Owns the sampler and window. Only touched on `queue`.
    private final class Worker: @unchecked Sendable {
        let queue = DispatchQueue(label: "com.calma.energy", qos: .utility)
        private let sampler = AppCPUSampler()
        private var window = EnergyWindow()

        func tick() -> ([AppEnergy], Bool) {
            if let interval = sampler.sample() { window.add(interval) }
            return (window.significant(), window.isReady)
        }

        func reset() {
            sampler.reset()
            window.reset()
        }
    }
}
