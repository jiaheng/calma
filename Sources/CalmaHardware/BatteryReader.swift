import CalmaKit
import Foundation
import IOKit
import IOKit.ps

/// Reads battery and adapter telemetry. Needs no special privileges.
///
/// Sources, in order of preference:
/// 1. `AppleSmartBattery` in the IORegistry (percentages, capacities, cycle count, adapter, power telemetry)
/// 2. SMC read-only keys for temperature (macOS 27 no longer publishes `Temperature` in the registry)
///    and for adapter input power (Intel publishes no `PowerTelemetryData`)
public final class BatteryReader {
    private let smc: SMCAccess?

    public init(smc: SMCAccess? = try? SMCConnection()) {
        self.smc = smc
    }

    public func read() -> BatterySnapshot? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let props = unmanaged?.takeRetainedValue() as? [String: Any] else { return nil }
        let powerSource = Self.readPowerSource()
        return Self.snapshot(from: props, temperature: readTemperature(), macOSPercentage: powerSource?.percentage,
                             adapterInputPower: readAdapterInputPower(),
                             timeToEmpty: powerSource?.timeToEmpty, timeToFull: powerSource?.timeToFull)
    }

    /// What the power-source API reports for the internal battery: the values macOS itself shows.
    struct PowerSourceReading: Equatable {
        var percentage: Int?
        var timeToEmpty: Int?
        var timeToFull: Int?
    }

    /// Reads the internal battery from the power-source API.
    ///
    /// On Intel the registry's `CurrentCapacity / MaxCapacity` can sit a point or two below the percentage
    /// macOS displays, so Calma reads the same value macOS shows instead of recomputing it. The time
    /// estimates are the ones macOS uses for "time remaining".
    static func readPowerSource() -> PowerSourceReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType else { continue }
            return powerSource(from: description)
        }
        return nil
    }

    /// Parses one power-source description. Separated out so it can be tested with fixtures.
    static func powerSource(from description: [String: Any]) -> PowerSourceReading {
        func int(_ key: String) -> Int? { (description[key] as? NSNumber)?.intValue }
        var percentage: Int?
        if let current = int(kIOPSCurrentCapacityKey), let max = int(kIOPSMaxCapacityKey), max > 0 {
            percentage = max == 100 ? current : Int((Double(current) / Double(max) * 100).rounded())
        }
        // -1 means macOS is still calculating; 0 is published when the estimate doesn't apply.
        func minutes(_ key: String) -> Int? { int(key).flatMap { $0 > 0 ? $0 : nil } }
        return PowerSourceReading(percentage: percentage, timeToEmpty: minutes(kIOPSTimeToEmptyKey),
                                  timeToFull: minutes(kIOPSTimeToFullChargeKey))
    }

    /// Builds a snapshot from registry properties. Separated out so it can be tested with fixtures.
    /// - Parameters:
    ///   - macOSPercentage: the value macOS displays, when known; preferred over the registry ratio.
    ///   - adapterInputPower: adapter input in watts measured by the SMC; used when the registry has no
    ///     `PowerTelemetryData` (Intel).
    ///   - timeToEmpty, timeToFull: macOS's own estimates in minutes, from the power-source API.
    public static func snapshot(from props: [String: Any], temperature smcTemperature: Double?,
                                macOSPercentage: Int? = nil, adapterInputPower: Double? = nil,
                                timeToEmpty: Int? = nil, timeToFull: Int? = nil) -> BatterySnapshot? {
        let batteryData = props["BatteryData"] as? [String: Any] ?? [:]
        func int(_ key: String, _ dict: [String: Any]? = nil) -> Int? {
            let source = dict ?? props
            if let number = source[key] as? NSNumber { return number.intValue }
            return nil
        }
        func bool(_ key: String) -> Bool? {
            if let value = props[key] as? Bool { return value }
            if let number = props[key] as? NSNumber { return number.boolValue }
            return nil
        }

        guard let current = int("CurrentCapacity"), let max = int("MaxCapacity"), max > 0 else { return nil }
        // On Apple Silicon MaxCapacity is 100 and CurrentCapacity is already a percentage.
        let registryPercentage = max == 100 ? current : Int((Double(current) / Double(max) * 100).rounded())
        let percentage = macOSPercentage.map { Swift.min(100, Swift.max(0, $0)) } ?? registryPercentage

        // Raw percentage from the gas gauge: prefer AppleRaw*, fall back to BatteryData capacities.
        var hardware: Int?
        if let raw = int("AppleRawCurrentCapacity"), let rawMax = int("AppleRawMaxCapacity"), rawMax > 0 {
            hardware = Int((Double(raw) / Double(rawMax) * 100).rounded(.down))
        } else if let remaining = int("RemainingCapacity", batteryData), let full = int("FullChargeCapacity", batteryData), full > 0 {
            hardware = Int((Double(remaining) / Double(full) * 100).rounded(.down))
        }

        // The gas gauge's own state of charge. Intel's BCLM ceiling is enforced against this value.
        let firmware = int("StateOfCharge", batteryData)

        var temperature = smcTemperature
        if temperature == nil, let centi = int("Temperature") ?? int("VirtualTemperature") {
            temperature = Double(centi) / 100
        }

        let adapter = props["AdapterDetails"] as? [String: Any]
        let adapterWatts = (adapter?["Watts"] as? NSNumber)?.intValue
        // While `DisableInflow` is held, Intel Macs report `ExternalConnected = No` even though the charger
        // is still attached. The adapter itself stays visible, so fall back to that.
        let adapterAttached = bool("ExternalChargeCapable") == true && (adapterWatts ?? 0) > 0
        let telemetry = props["PowerTelemetryData"] as? [String: Any]
        let systemPowerIn = (telemetry?["SystemPowerIn"] as? NSNumber).map { $0.doubleValue / 1000 } ?? adapterInputPower
        let systemLoad = (telemetry?["SystemLoad"] as? NSNumber).map { $0.doubleValue / 1000 }

        // Amperage is published as an unsigned 64-bit value in some releases; reinterpret as signed.
        func signedCurrent(_ key: String) -> Int? {
            (props[key] as? NSNumber).map { Int(truncatingIfNeeded: Int64(bitPattern: $0.uint64Value)) }
        }
        let amperage = signedCurrent("Amperage")

        return BatterySnapshot(
            percentage: percentage,
            hardwarePercentage: hardware,
            firmwarePercentage: firmware,
            isPluggedIn: (bool("ExternalConnected") ?? false) || adapterAttached,
            isCharging: bool("IsCharging") ?? false,
            temperature: temperature,
            cycleCount: int("CycleCount"),
            designCapacity: int("DesignCapacity") ?? int("DesignCapacity", batteryData),
            fullChargeCapacity: int("AppleRawMaxCapacity") ?? int("FullChargeCapacity", batteryData) ?? int("NominalChargeCapacity"),
            voltage: int("Voltage"),
            amperage: amperage,
            instantAmperage: signedCurrent("InstantAmperage"),
            adapterWatts: adapterWatts,
            systemPowerIn: systemPowerIn,
            systemLoad: systemLoad,
            timeToEmpty: timeToEmpty,
            timeToFull: timeToFull
        )
    }

    private func readAdapterInputPower() -> Double? {
        guard let smc, let value = try? smc.read(SMCKey.adapterInputPower), value.type == "flt ",
              let watts = value.doubleValue, watts.isFinite, watts >= 0, watts < 500 else { return nil }
        return watts
    }

    private func readTemperature() -> Double? {
        guard let smc else { return nil }
        let readings = SMCKey.batteryTemperatureKeys.compactMap { try? smc.read($0).doubleValue }
            .filter { $0 > 0 && $0 < 100 }
        guard !readings.isEmpty else { return nil }
        return readings.max()
    }
}

/// Posts a callback whenever macOS reports a power source change (plug, unplug, percentage).
public final class PowerSourceObserver {
    private var runLoopSource: CFRunLoopSource?
    private let handler: () -> Void

    public init(handler: @escaping () -> Void) {
        self.handler = handler
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<PowerSourceObserver>.fromOpaque(context).takeUnretainedValue().handler()
        }, context)?.takeRetainedValue() {
            runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    deinit {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode) }
    }
}
