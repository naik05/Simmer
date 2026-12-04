import Foundation
import IOKit
import IOKit.ps

/// Reads battery telemetry from the `AppleSmartBattery` registry entry, with SMC sensors
/// as the preferred temperature source and `IOKit.ps` (`powerd`) for smoothed remaining
/// time estimates. Needs no privileges.
public final class BatteryReader: Sendable {
    /// Directional system time estimates (in minutes) from `IOKit.ps` (`IOPSCopyPowerSourcesInfo`).
    struct SystemTimeEstimate: Sendable, Equatable {
        var timeToEmpty: Int?
        var timeToFull: Int?
    }

    static let maxTimeToEmptyMinutes = 48 * 60
    static let maxTimeToFullMinutes = 24 * 60

    private let smc: (any SMCInterface)?

    public init(smc: (any SMCInterface)?) {
        self.smc = smc
    }

    public func read() -> BatterySnapshot? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var unmanaged: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &unmanaged, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let properties = unmanaged?.takeRetainedValue() as? [String: Any]
        else { return nil }
        return Self.snapshot(
            from: properties,
            smcTemperature: smcTemperature(),
            systemTime: Self.readPowerSourceTimeEstimate()
        )
    }

    /// Reads `powerd`'s smoothed time-to-empty and time-to-full estimates via `IOKit.ps`
    /// (the same source `pmset -g batt` and the macOS battery menu use).
    private static func readPowerSourceTimeEstimate() -> SystemTimeEstimate {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return SystemTimeEstimate() }

        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
            else { continue }
            if let type = description[kIOPSTypeKey as String] as? String,
               type != kIOPSInternalBatteryType as String {
                continue
            }
            let empty = (description[kIOPSTimeToEmptyKey as String] as? NSNumber)?.intValue
            let full = (description[kIOPSTimeToFullChargeKey as String] as? NSNumber)?.intValue
            return SystemTimeEstimate(
                timeToEmpty: sanitizeMinutes(empty, max: maxTimeToEmptyMinutes),
                timeToFull: sanitizeMinutes(full, max: maxTimeToFullMinutes)
            )
        }
        return SystemTimeEstimate()
    }

    /// Filters out sentinel (`-1`, `-2`, `0`, `65535`) and implausibly large minute values.
    static func sanitizeMinutes(_ value: Int?, max maxMinutes: Int) -> Int? {
        guard let value, value > 0, value < 65_535, value <= maxMinutes else { return nil }
        return value
    }

    /// Hottest of the SMC battery sensors, ignoring implausible readings.
    func smcTemperature() -> Double? {
        guard let smc else { return nil }
        return SMCKeys.temperatureKeys
            .compactMap { smc.readIfPresent($0)?.doubleValue }
            .filter { $0 > -20 && $0 < 120 }
            .max()
    }

    /// Pure mapping from registry properties to a snapshot (unit-testable).
    static func snapshot(
        from properties: [String: Any],
        smcTemperature: Double?,
        systemTime: SystemTimeEstimate = SystemTimeEstimate()
    ) -> BatterySnapshot? {
        func int(_ key: String, in dictionary: [String: Any] = properties) -> Int? {
            (dictionary[key] as? NSNumber)?.intValue
        }
        func bool(_ key: String) -> Bool { (properties[key] as? NSNumber)?.boolValue ?? false }

        guard let current = int("CurrentCapacity") else { return nil }
        let batteryData = properties["BatteryData"] as? [String: Any] ?? [:]
        let reportedMax = int("MaxCapacity") ?? 100
        // Apple Silicon reports percent directly (MaxCapacity == 100); Intel reports mAh.
        let percent = reportedMax == 100 || reportedMax <= 0
            ? current
            : Int((Double(current) / Double(reportedMax) * 100).rounded())

        let design = int("DesignCapacity") ?? int("DesignCapacity", in: batteryData) ?? 0
        let rawMax = int("AppleRawMaxCapacity") ?? int("AppleRawMaxCapacity", in: batteryData)
            ?? (reportedMax > 100 ? reportedMax : 0)

        var temperature = smcTemperature
        if temperature == nil,
           let centi = int("Temperature")
            ?? int("VirtualTemperature")
            ?? int("Temperature", in: batteryData)
            ?? int("VirtualTemperature", in: batteryData) {
            let celsius = Double(centi) / 100
            if celsius > -20, celsius < 120, centi != 0 {
                temperature = celsius
            }
        }

        let adapter = properties["AdapterDetails"] as? [String: Any] ?? [:]
        let telemetry = properties["PowerTelemetryData"] as? [String: Any] ?? [:]
        let plugged = bool("ExternalConnected")
        let isCharging = bool("IsCharging")
        let isFullyCharged = bool("FullyCharged")
        let amperage = Double(int("Amperage") ?? 0) / 1000

        let rawTimeRemaining = int("TimeRemaining")
        let avgEmpty = int("AvgTimeToEmpty") ?? int("AvgTimeToEmpty", in: batteryData)
        let avgFull = int("AvgTimeToFull") ?? int("AvgTimeToFull", in: batteryData)

        let timeToEmpty: Int? = if !isCharging, !isFullyCharged, !plugged || amperage < 0 {
            sanitizeMinutes(systemTime.timeToEmpty, max: maxTimeToEmptyMinutes)
                ?? sanitizeMinutes(avgEmpty, max: maxTimeToEmptyMinutes)
                ?? sanitizeMinutes(rawTimeRemaining, max: maxTimeToEmptyMinutes)
        } else {
            nil
        }

        let timeToFull: Int? = if isCharging, !isFullyCharged, amperage >= 0 {
            sanitizeMinutes(systemTime.timeToFull, max: maxTimeToFullMinutes)
                ?? sanitizeMinutes(avgFull, max: maxTimeToFullMinutes)
                ?? sanitizeMinutes(rawTimeRemaining, max: maxTimeToFullMinutes)
        } else {
            nil
        }

        let remaining = isCharging ? timeToFull : timeToEmpty

        return BatterySnapshot(
            percent: min(max(percent, 0), 100),
            isPluggedIn: plugged,
            isCharging: isCharging,
            isFullyCharged: isFullyCharged,
            temperatureC: temperature,
            voltage: Double(int("Voltage") ?? 0) / 1000,
            amperage: amperage,
            adapterWatts: plugged ? int("Watts", in: adapter).map(Double.init) : nil,
            systemPowerIn: plugged ? int("SystemPowerIn", in: telemetry).map { Double($0) / 1000 } : nil,
            cycleCount: int("CycleCount") ?? 0,
            designCapacity: design,
            maxCapacity: rawMax,
            timeRemaining: remaining,
            timeToEmpty: timeToEmpty,
            timeToFull: timeToFull,
            currentCapacity: int("AppleRawCurrentCapacity") ?? int("AppleRawCurrentCapacity", in: batteryData)
                ?? (reportedMax > 100 ? current : 0)
        )
    }
}
