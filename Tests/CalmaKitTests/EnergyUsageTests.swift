import CalmaKit
import XCTest

final class EnergyUsageTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func interval(_ startOffset: TimeInterval, _ length: TimeInterval, _ energy: [String: Double]) -> EnergyInterval {
        EnergyInterval(start: t0.addingTimeInterval(startOffset), end: t0.addingTimeInterval(startOffset + length),
                       energyByApp: energy)
    }

    // MARK: Energy model

    func testModelMatchesActivityMonitorForPlainCPU() {
        // 0.199 s of default-QoS CPU and 10 wakeups in one second: Activity Monitor shows about 20.1.
        let usage = ProcessUsage(cpuTime: 0.199, qosDefault: 0.199, wakeups: 10)
        XCTAssertEqual(EnergyModel().energy(usage) * 100, 20.1, accuracy: 0.001)
    }

    func testModelWeightsQualityOfService() {
        let model = EnergyModel()
        let background = ProcessUsage(cpuTime: 1, qosBackground: 1)
        let utility = ProcessUsage(cpuTime: 1, qosUtility: 1)
        let maintenance = ProcessUsage(cpuTime: 1, qosMaintenance: 1)
        XCTAssertEqual(model.energy(background), 0.29, accuracy: 1e-9)
        XCTAssertEqual(model.energy(utility), 0.78, accuracy: 1e-9)
        XCTAssertEqual(model.energy(maintenance), 0.29, accuracy: 1e-9, "Maintenance is weighted like background")
        // CPU time not split by QoS counts at the default weight.
        XCTAssertEqual(model.energy(ProcessUsage(cpuTime: 1, qosBackground: 0.5)), 0.5 * 0.29 + 0.5, accuracy: 1e-9)
    }

    func testModelIncludesDiskReads() {
        let usage = ProcessUsage(diskBytesRead: 10_000_000, diskBytesWritten: 10_000_000)
        XCTAssertEqual(EnergyModel().energy(usage), 0.022, accuracy: 1e-9, "Default model weights reads only")
    }

    func testModelReadsPlistConstants() {
        let model = EnergyModel(constants: ["kcpu_time": 2, "kqos_background": 0.5, "kgpu_time": 4.3])
        XCTAssertEqual(model.cpuTime, 2)
        XCTAssertEqual(model.qosBackground, 0.5)
        XCTAssertEqual(model.qosUtility, 0.78, "Missing keys keep their defaults")
    }

    func testUsageDeltaNeverGoesNegative() {
        let later = ProcessUsage(cpuTime: 5, wakeups: 10)
        let earlier = ProcessUsage(cpuTime: 3, wakeups: 20)
        XCTAssertEqual(later.since(earlier), ProcessUsage(cpuTime: 2, wakeups: 0))
    }

    // MARK: Window

    func testNotReadyUntilAMinuteOfHistory() {
        var window = EnergyWindow()
        window.add(interval(0, 30, ["/Applications/Busy.app": 30]))
        XCTAssertFalse(window.isReady)
        XCTAssertEqual(window.significant(), [], "A launch spike isn't judged")
        window.add(interval(30, 30, ["/Applications/Busy.app": 30]))
        XCTAssertTrue(window.isReady)
        XCTAssertEqual(window.significant(), [AppEnergy(id: "/Applications/Busy.app", impact: 100)])
    }

    func testThresholdFollowsSensitivity() {
        var window = EnergyWindow()
        // Over 100 s: Heavy averages 70, Busy 40, Light 20, Idle 5.
        window.add(interval(0, 100, ["/Applications/Heavy.app": 70, "/Applications/Busy.app": 40,
                                     "/Applications/Light.app": 20, "/Applications/Idle.app": 5]))
        func names(_ sensitivity: EnergySensitivity) -> [String] {
            window.significant(threshold: sensitivity.threshold).map(\.id)
        }
        XCTAssertEqual(names(.low), ["/Applications/Heavy.app"])
        XCTAssertEqual(names(.medium), ["/Applications/Heavy.app", "/Applications/Busy.app"])
        XCTAssertEqual(names(.high), ["/Applications/Heavy.app", "/Applications/Busy.app", "/Applications/Light.app"])
        XCTAssertEqual(window.significant()[1].impact, 40, accuracy: 0.001)
    }

    func testShortBurstIsDilutedByTheWindow() {
        var window = EnergyWindow()
        // A 15-second build at Energy Impact 200, then quiet for the rest of five minutes: average 10.
        window.add(interval(0, 15, ["/Applications/Xcode.app": 30]))
        for start in stride(from: 15.0, to: 300, by: 15) { window.add(interval(start, 15, [:])) }
        XCTAssertEqual(window.averageImpact()["/Applications/Xcode.app"]!, 10, accuracy: 0.001)
        XCTAssertEqual(window.significant(), [])
    }

    func testOldSamplesAgeOut() {
        var window = EnergyWindow(duration: 300)
        window.add(interval(0, 60, ["/Applications/Was Busy.app": 60]))
        for start in stride(from: 60.0, through: 300, by: 60) { window.add(interval(start, 60, [:])) }
        XCTAssertEqual(window.span, 300, accuracy: 0.001)
        XCTAssertNil(window.averageImpact()["/Applications/Was Busy.app"], "Activity older than the window no longer counts")
    }

    func testLimitKeepsHeaviestApps() {
        var window = EnergyWindow()
        var energy: [String: Double] = [:]
        for index in 1...8 { energy["/Applications/App\(index).app"] = Double(index) * 60 }
        window.add(interval(0, 60, energy))
        XCTAssertEqual(window.significant(limit: 3).map(\.id),
                       ["/Applications/App8.app", "/Applications/App7.app", "/Applications/App6.app"])
    }

    func testAppBundlePathUsesOutermostApp() {
        let helper = "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/"
            + "Google Chrome Helper (Renderer).app/Contents/MacOS/Google Chrome Helper (Renderer)"
        XCTAssertEqual(EnergyWindow.appBundlePath(forExecutable: helper), "/Applications/Google Chrome.app")
        XCTAssertEqual(EnergyWindow.appBundlePath(forExecutable: "/System/Applications/Mail.app/Contents/MacOS/Mail"),
                       "/System/Applications/Mail.app")
        XCTAssertNil(EnergyWindow.appBundlePath(forExecutable: "/usr/libexec/trustd"))
    }
}
