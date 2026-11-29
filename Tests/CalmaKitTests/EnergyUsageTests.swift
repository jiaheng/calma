import CalmaKit
import XCTest

final class EnergyUsageTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func interval(_ startOffset: TimeInterval, _ length: TimeInterval, _ cpu: [String: Double]) -> EnergyInterval {
        EnergyInterval(start: t0.addingTimeInterval(startOffset), end: t0.addingTimeInterval(startOffset + length),
                       cpuSecondsByApp: cpu)
    }

    func testNotReadyUntilEnoughHistory() {
        var window = EnergyWindow()
        window.add(interval(0, 15, ["/Applications/Busy.app": 15]))
        XCTAssertFalse(window.isReady)
        XCTAssertEqual(window.significant(), [], "A single launch spike isn't judged")
        window.add(interval(15, 15, ["/Applications/Busy.app": 15]))
        XCTAssertTrue(window.isReady)
        XCTAssertEqual(window.significant(), [AppEnergy(id: "/Applications/Busy.app", cpuPercent: 100)])
    }

    func testAveragesOverWindowAndFiltersByThreshold() {
        var window = EnergyWindow()
        // Over 60 s: Chrome uses 30 s (50%), Mail 3 s (5%, below the 10% threshold), Xcode 120 s (200%).
        window.add(interval(0, 30, ["/Applications/Google Chrome.app": 15, "/System/Applications/Mail.app": 1.5,
                                    "/Applications/Xcode.app": 60]))
        window.add(interval(30, 30, ["/Applications/Google Chrome.app": 15, "/System/Applications/Mail.app": 1.5,
                                     "/Applications/Xcode.app": 60]))
        XCTAssertEqual(window.significant().map(\.id), ["/Applications/Xcode.app", "/Applications/Google Chrome.app"])
        XCTAssertEqual(window.significant()[1].cpuPercent, 50, accuracy: 0.001)
    }

    func testOldSamplesAgeOut() {
        var window = EnergyWindow(duration: 120)
        window.add(interval(0, 30, ["/Applications/Was Busy.app": 30]))
        for start in stride(from: 30.0, through: 150, by: 30) {
            window.add(interval(start, 30, [:]))
        }
        XCTAssertEqual(window.span, 120, accuracy: 0.001)
        XCTAssertEqual(window.significant(), [], "Activity older than the window no longer counts")
    }

    func testLimitKeepsHeaviestApps() {
        var window = EnergyWindow()
        var cpu: [String: Double] = [:]
        for index in 1...8 { cpu["/Applications/App\(index).app"] = Double(index) * 10 }
        window.add(interval(0, 60, cpu))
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
