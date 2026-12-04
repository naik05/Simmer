import Foundation

/// Smooths noisy single-sample battery current readings across polling ticks so target
/// time estimates stay stable during brief CPU spikes. Resets immediately whenever power
/// direction or connection state changes.
public struct CurrentSmoother: Sendable, Equatable {
    public private(set) var smoothedAmperage: Double?
    private var lastPluggedIn: Bool?
    private var lastCharging: Bool?
    private let alpha: Double

    public init(alpha: Double = 0.3) {
        self.alpha = min(max(alpha, 0.05), 1.0)
    }

    @discardableResult
    public mutating func update(from snapshot: BatterySnapshot) -> Double {
        let current = snapshot.amperage
        let stateChanged = lastPluggedIn != snapshot.isPluggedIn || lastCharging != snapshot.isCharging
        let signFlipped: Bool = {
            guard let previous = smoothedAmperage else { return false }
            return (previous > 0 && current <= 0)
                || (previous < 0 && current >= 0)
                || (previous == 0 && current != 0)
        }()

        if stateChanged || signFlipped || smoothedAmperage == nil {
            smoothedAmperage = current
        } else if let previous = smoothedAmperage {
            smoothedAmperage = alpha * current + (1 - alpha) * previous
        }
        lastPluggedIn = snapshot.isPluggedIn
        lastCharging = snapshot.isCharging
        return smoothedAmperage ?? current
    }

    public mutating func reset() {
        smoothedAmperage = nil
        lastPluggedIn = nil
        lastCharging = nil
    }
}

/// The remaining-time line shown beneath the status description.
public enum RemainingTimeEstimate: Sendable, Equatable {
    /// Time until the battery runs empty. `approximate` is `false` for macOS's own
    /// estimate and `true` when derived linearly from current draw.
    case untilEmpty(minutes: Int, approximate: Bool)
    /// Time until 100 %. `approximate` is `false` for macOS's own estimate (which accounts
    /// for CV taper) and `true` when falling back to linear calculation.
    case untilFull(minutes: Int, approximate: Bool)
    /// Estimated time to reach a charge, discharge, or sailing target percent.
    case untilTarget(minutes: Int, percent: Int)
    /// Remaining duration of calibration phase 3 (rest).
    case restRemaining(minutes: Int)

    /// Resolves the most accurate remaining-time estimate for the current battery reading
    /// and engine state, or `nil` when idle, transitioning, or no plausible estimate exists.
    public static func resolve(
        snapshot: BatterySnapshot,
        activity: ChargeActivity,
        engineState: EngineState,
        config: EngineConfig,
        capabilities: HardwareCapabilities,
        connectionIsUsable: Bool,
        pendingSystemTarget: Int?,
        smoothedAmperage: Double? = nil,
        now: Date = Date()
    ) -> RemainingTimeEstimate? {
        let current = smoothedAmperage ?? snapshot.amperage

        func emptyEstimate() -> RemainingTimeEstimate? {
            guard !snapshot.isCharging, !snapshot.isFullyCharged else { return nil }
            guard !snapshot.isPluggedIn || snapshot.amperage < 0 else { return nil }
            if let system = snapshot.timeToEmpty {
                return .untilEmpty(minutes: system, approximate: false)
            }
            guard snapshot.amperage < 0 else { return nil }
            return snapshot.minutes(toReach: 0, amperage: current).map {
                .untilEmpty(minutes: $0, approximate: true)
            }
        }

        func fullEstimate() -> RemainingTimeEstimate? {
            guard snapshot.isCharging, !snapshot.isFullyCharged, snapshot.amperage >= 0 else { return nil }
            if let system = snapshot.timeToFull {
                return .untilFull(minutes: system, approximate: false)
            }
            guard snapshot.amperage > 0 else { return nil }
            return snapshot.minutes(toReach: 100, amperage: current).map {
                .untilFull(minutes: $0, approximate: true)
            }
        }

        // When Simmer is not actively controlling charging (limiter off, helper missing,
        // or unsupported hardware), fall back to macOS's standard charging/discharging ETAs.
        if activity == .unmanaged || !connectionIsUsable || !capabilities.canLimitCharging {
            if snapshot.isCharging && snapshot.amperage >= 0 {
                return fullEstimate()
            }
            return emptyEstimate()
        }

        switch activity {
        case .charging:
            // macOS 27's PowerUIAgent may not have adopted the new target yet.
            if pendingSystemTarget != nil { return nil }
            // Never label a draining or idle battery as "until full" / "until X %".
            if !snapshot.isCharging || snapshot.amperage <= 0 {
                return snapshot.amperage <= -BatterySnapshot.minEstimateAmperage ? emptyEstimate() : nil
            }
            let target = chargeTarget(engineState: engineState, config: config)
            if target >= 100 { return fullEstimate() }
            return snapshot.minutes(toReach: target, amperage: current).map {
                .untilTarget(minutes: $0, percent: target)
            }

        case .discharging:
            guard !snapshot.isCharging, snapshot.amperage < 0 else { return nil }
            let target = dischargeTarget(engineState: engineState, config: config)
            return snapshot.minutes(toReach: target, amperage: current).map {
                .untilTarget(minutes: $0, percent: target)
            }

        case .onBattery:
            return emptyEstimate()

        case .resting:
            guard let started = engineState.restStartedAt else { return nil }
            let remaining = config.sanitized().calibrationRestDuration - now.timeIntervalSince(started)
            guard remaining > 0 else { return nil }
            return .restRemaining(minutes: max(1, Int((remaining / 60).rounded(.up))))

        case .holding:
            // Adapter-cycling Macs hold by running on battery down to the resume level.
            if capabilities.holdsByDischarging, !snapshot.isCharging, snapshot.amperage < 0 {
                let target = config.resumeLevel
                return snapshot.minutes(toReach: target, amperage: current).map {
                    .untilTarget(minutes: $0, percent: target)
                }
            }
            return nil

        case .heatPaused:
            return snapshot.amperage <= -BatterySnapshot.minEstimateAmperage ? emptyEstimate() : nil

        case .full, .unmanaged:
            return nil
        }
    }

    private static func chargeTarget(engineState: EngineState, config: EngineConfig) -> Int {
        switch engineState.mode {
        case .topUp, .calibration(.chargeToFull): 100
        default: config.effectiveLimit
        }
    }

    private static func dischargeTarget(engineState: EngineState, config: EngineConfig) -> Int {
        if case .calibration = engineState.mode { return config.calibrationLowPercent }
        return config.effectiveLimit
    }
}
