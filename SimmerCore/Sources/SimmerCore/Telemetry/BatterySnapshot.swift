import Foundation

/// One reading of everything Simmer knows about the battery.
public struct BatterySnapshot: Sendable, Equatable, Codable {
    /// State of charge as macOS reports it (0…100).
    public var percent: Int
    /// A power adapter is physically attached (even if Simmer disconnected it electrically).
    public var isPluggedIn: Bool
    public var isCharging: Bool
    public var isFullyCharged: Bool
    /// Battery temperature in °C, `nil` when no sensor is readable.
    public var temperatureC: Double?
    public var voltage: Double
    /// Amps; positive while charging, negative while discharging.
    public var amperage: Double
    /// Rated adapter power in watts, `nil` when unknown or unplugged.
    public var adapterWatts: Double?
    /// Power currently drawn from the adapter in watts, when the system reports it.
    public var systemPowerIn: Double?
    public var cycleCount: Int
    public var designCapacity: Int
    public var maxCapacity: Int
    /// Charge currently in the battery in mAh, `0` when unknown.
    public var currentCapacity: Int
    /// Minutes until full/empty as estimated by the system, when available.
    public var timeRemaining: Int?
    /// Minutes until empty as estimated by the system (`IOKit.ps` / `AvgTimeToEmpty`),
    /// `nil` when charging, full, or unknown.
    public var timeToEmpty: Int?
    /// Minutes until 100 % as estimated by the system (`IOKit.ps` / `AvgTimeToFull`),
    /// `nil` when not charging, full, or unknown.
    public var timeToFull: Int?

    public init(
        percent: Int, isPluggedIn: Bool, isCharging: Bool = false, isFullyCharged: Bool = false,
        temperatureC: Double? = 30, voltage: Double = 12, amperage: Double = 0,
        adapterWatts: Double? = nil, systemPowerIn: Double? = nil, cycleCount: Int = 0,
        designCapacity: Int = 0, maxCapacity: Int = 0,
        timeRemaining: Int? = nil, timeToEmpty: Int? = nil, timeToFull: Int? = nil,
        currentCapacity: Int = 0
    ) {
        self.currentCapacity = currentCapacity
        self.percent = percent
        self.isPluggedIn = isPluggedIn
        self.isCharging = isCharging
        self.isFullyCharged = isFullyCharged
        self.temperatureC = temperatureC
        self.voltage = voltage
        self.amperage = amperage
        self.adapterWatts = adapterWatts
        self.systemPowerIn = systemPowerIn
        self.cycleCount = cycleCount
        self.designCapacity = designCapacity
        self.maxCapacity = maxCapacity
        let resolvedEmpty = timeToEmpty ?? (!isCharging && !isFullyCharged ? timeRemaining : nil)
        let resolvedFull = timeToFull ?? (isCharging && !isFullyCharged ? timeRemaining : nil)
        self.timeToEmpty = resolvedEmpty
        self.timeToFull = resolvedFull
        self.timeRemaining = timeRemaining ?? (isCharging ? resolvedFull : resolvedEmpty)
    }

    /// Battery power in watts; positive = flowing into the battery.
    public var batteryWatts: Double { voltage * amperage }

    /// Maximum capacity relative to design capacity, capped at 100 like System Settings.
    public var healthPercent: Int? {
        guard designCapacity > 0, maxCapacity > 0 else { return nil }
        return min(100, Int((Double(maxCapacity) / Double(designCapacity) * 100).rounded()))
    }

    /// Minimum current (A) required before computing a linear time estimate; below this,
    /// trickle currents and measurement noise produce wildly inflated durations.
    public static let minEstimateAmperage = 0.15
    /// Upper plausibility bound for estimated durations (48 hours).
    public static let maxEstimateMinutes = 48 * 60
    /// Maximum drift (in percentage points) between raw capacity percentage and macOS's
    /// reported UI percentage before `currentCapacity` is considered on a different scale
    /// (e.g. Apple Silicon reserve/UI SoC mapping).
    private static let maxRawPercentDrift = 1.0

    /// Estimated minutes until the battery reaches `target` percent at the given (or present)
    /// current, or `nil` when it is not moving towards the target. The system's own estimate
    /// only knows "until full" and "until empty", not a charge limit. Linear, so it runs
    /// short near 100 % where charging tapers off.
    public func minutes(toReach target: Int, amperage overrideAmperage: Double? = nil) -> Int? {
        let current = overrideAmperage ?? amperage
        guard maxCapacity > 0, abs(current) >= Self.minEstimateAmperage else { return nil }
        let clampedTarget = min(max(target, 0), 100)
        let deltaPercent = clampedTarget - percent
        // Charging must head up towards the target, discharging down towards it.
        guard deltaPercent != 0, Double(deltaPercent) * current > 0 else { return nil }

        let targetCapacity = Double(clampedTarget) / 100 * Double(maxCapacity)
        let uiCapacity = Double(percent) / 100 * Double(maxCapacity)

        let present: Double
        if currentCapacity > 0 {
            let rawPercent = Double(currentCapacity) / Double(maxCapacity) * 100
            let rawMissing = targetCapacity - Double(currentCapacity)
            if abs(rawPercent - Double(percent)) <= Self.maxRawPercentDrift, rawMissing * current > 0 {
                present = Double(currentCapacity)
            } else {
                present = uiCapacity
            }
        } else {
            present = uiCapacity
        }

        let missing = targetCapacity - present
        guard missing * current > 0 else { return nil }
        let minutes = Int((missing / (current * 1000) * 60).rounded(.up))
        guard minutes <= Self.maxEstimateMinutes else { return nil }
        return max(1, minutes)
    }

    public var temperatureF: Double? { temperatureC.map { $0 * 9 / 5 + 32 } }

    public var debugSummary: String {
        func format(_ value: Double?, _ unit: String) -> String {
            value.map { String(format: "%.2f %@", $0, unit) } ?? "n/a"
        }
        let remainingDescription: String = {
            if let timeToFull { return "\(timeToFull) min until full" }
            if let timeToEmpty { return "\(timeToEmpty) min remaining" }
            return "n/a"
        }()
        let rawCurrent = currentCapacity > 0 ? ", current \(currentCapacity) mAh" : ""
        return """
        charge:        \(percent) %  (plugged in: \(isPluggedIn), charging: \(isCharging), full: \(isFullyCharged))
        temperature:   \(format(temperatureC, "°C"))
        voltage:       \(format(voltage, "V"))
        amperage:      \(format(amperage, "A"))
        battery power: \(format(batteryWatts, "W"))
        adapter:       \(format(adapterWatts, "W rated")), \(format(systemPowerIn, "W in"))
        cycles:        \(cycleCount)
        capacity:      \(maxCapacity) / \(designCapacity) mAh  (health \(healthPercent.map { "\($0) %" } ?? "n/a")\(rawCurrent))
        time:          \(remainingDescription)
        """
    }
}
