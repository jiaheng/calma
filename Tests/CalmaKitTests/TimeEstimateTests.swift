import CalmaKit
import XCTest

final class TimeEstimateTests: XCTestCase {
    private func battery(_ level: Int, plugged: Bool = true, charging: Bool = false, amperage: Int? = nil,
                         timeToEmpty: Int? = nil, timeToFull: Int? = nil) -> BatterySnapshot {
        BatterySnapshot(percentage: level, isPluggedIn: plugged, isCharging: charging, fullChargeCapacity: 5000,
                        amperage: amperage, timeToEmpty: timeToEmpty, timeToFull: timeToFull)
    }

    func testOnBatteryUsesMacOSEstimate() {
        let estimate = TimeEstimate.make(state: .onBattery, level: 64, limit: 80, mode: .normal,
                                         battery: battery(64, plugged: false, amperage: -900, timeToEmpty: 222))
        XCTAssertEqual(estimate, .untilEmpty(minutes: 222))
    }

    func testOnBatteryCalculatingUntilMacOSHasAnEstimate() {
        let estimate = TimeEstimate.make(state: .onBattery, level: 64, limit: 80, mode: .normal,
                                         battery: battery(64, plugged: false, amperage: -900))
        XCTAssertEqual(estimate, .calculating)
    }

    func testChargingToLimitIgnoresMacOSTimeToFull() {
        // 20% of 5000 mAh = 1000 mAh at 2000 mA = 30 minutes. macOS's figure is for 100%, so it's ignored.
        let estimate = TimeEstimate.make(state: .charging, level: 60, limit: 80, mode: .normal,
                                         battery: battery(60, charging: true, amperage: 2000, timeToFull: 95))
        XCTAssertEqual(estimate, .untilCharged(target: 80, minutes: 30))
    }

    func testChargingTo100UsesMacOSEstimate() {
        let estimate = TimeEstimate.make(state: .charging, level: 60, limit: 100, mode: .normal,
                                         battery: battery(60, charging: true, amperage: 2000, timeToFull: 95))
        XCTAssertEqual(estimate, .untilCharged(target: 100, minutes: 95))
    }

    func testFullChargeTargets100() {
        let estimate = TimeEstimate.make(state: .charging, level: 90, limit: 80, mode: .fullCharge,
                                         battery: battery(90, charging: true, amperage: 1000))
        XCTAssertEqual(estimate, .untilCharged(target: 100, minutes: 30))
    }

    func testChargingWithCurrentStillNegativeIsCalculating() {
        let estimate = TimeEstimate.make(state: .charging, level: 60, limit: 80, mode: .normal,
                                         battery: battery(60, charging: true, amperage: -300))
        XCTAssertEqual(estimate, .calculating)
    }

    func testTrickleChargeIsNotShown() {
        let estimate = TimeEstimate.make(state: .charging, level: 60, limit: 80, mode: .normal,
                                         battery: battery(60, charging: true, amperage: 10))
        XCTAssertNil(estimate)
    }

    func testDrainToTarget() {
        // 30% of 5000 mAh = 1500 mAh at 1500 mA = 60 minutes.
        let estimate = TimeEstimate.make(state: .draining, level: 80, limit: 80, mode: .drain(target: 50),
                                         battery: battery(80, amperage: -1500))
        XCTAssertEqual(estimate, .untilDrained(target: 50, minutes: 60))
    }

    func testAutoDrainTargetsLimit() {
        let estimate = TimeEstimate.make(state: .draining, level: 90, limit: 80, mode: .normal,
                                         battery: battery(90, amperage: -1000))
        XCTAssertEqual(estimate, .untilDrained(target: 80, minutes: 30))
    }

    func testRecalibrationDrainTargetsLowPoint() {
        let estimate = TimeEstimate.make(state: .draining, level: 60, limit: 80, mode: .recalibrate(.drainToLow),
                                         battery: battery(60, amperage: -2500))
        XCTAssertEqual(estimate, .untilDrained(target: CalmaLimits.recalibrationLowPoint, minutes: 60))
    }

    func testHoldingHasNoEstimate() {
        XCTAssertNil(TimeEstimate.make(state: .paused, level: 80, limit: 80, mode: .normal, battery: battery(80)))
        XCTAssertNil(TimeEstimate.make(state: .heatPaused, level: 70, limit: 80, mode: .normal, battery: battery(70)))
    }

    func testDecodesStatusFromOlderHelperWithoutEstimates() throws {
        let json = #"{"percentage":50,"isPluggedIn":false,"isCharging":false}"#
        let snapshot = try JSONDecoder().decode(BatterySnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.timeToEmpty)
        XCTAssertNil(snapshot.timeToFull)
    }
}
