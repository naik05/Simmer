import XCTest
@testable import SimmerCore

final class RemainingTimeTests: XCTestCase {
    private let fullCaps = HardwareCapabilities(
        architecture: .appleSilicon, charging: .chte, adapter: .chie, hardwareLimit: .chwa, hasMagSafeLED: true
    )
    private let cyclingCaps = HardwareCapabilities(
        architecture: .appleSilicon, charging: .adapterCycling, adapter: .chie, hardwareLimit: .none, hasMagSafeLED: false
    )

    // MARK: Apple Silicon UI-% vs raw-mAh scale mismatch

    func testAppleSiliconScaleOffsetDoesNotOverstateChargingNearLimit() {
        // Real Mac17,9 reading: 79 % UI vs ~75.45 % raw (4760 / 6309 mAh).
        // Charging 79 % → 80 % is ~63 mAh (~4 min at 1 A), not 287 mAh (18 min).
        let snap = BatterySnapshot(
            percent: 79, isPluggedIn: true, isCharging: true,
            amperage: 1.0, maxCapacity: 6309, currentCapacity: 4760
        )
        XCTAssertEqual(snap.minutes(toReach: 80), 4)
    }

    func testAppleSiliconScaleOffsetDoesNotHideDischargeNearLimit() {
        // Real Mac17,9 offset: 82 % UI vs ~78.46 % raw (4950 / 6309 mAh).
        // Discharging 82 % → 80 % must still report ~6 min at -1.5 A instead of nil.
        let snap = BatterySnapshot(
            percent: 82, isPluggedIn: true, isCharging: false,
            amperage: -1.5, maxCapacity: 6309, currentCapacity: 4950
        )
        XCTAssertEqual(snap.minutes(toReach: 80), 6)
    }

    func testAtTargetPercentAlwaysReturnsNil() {
        let snap = BatterySnapshot(
            percent: 80, isPluggedIn: true, isCharging: true,
            amperage: 1.0, maxCapacity: 6309, currentCapacity: 4823
        )
        XCTAssertNil(snap.minutes(toReach: 80))
    }

    func testTinyCurrentFloorAndUpperPlausibilityCap() {
        let trickle = BatterySnapshot(percent: 50, isPluggedIn: true, isCharging: true, amperage: 0.14, maxCapacity: 6000)
        XCTAssertNil(trickle.minutes(toReach: 80), "below 0.15 A deadband")

        let hugeDuration = BatterySnapshot(percent: 0, isPluggedIn: true, isCharging: true, amperage: 0.15, maxCapacity: 10_000)
        XCTAssertNil(hugeDuration.minutes(toReach: 100), "exceeds 48 h cap")

        let clamped = BatterySnapshot(percent: 90, isPluggedIn: true, isCharging: true, amperage: 1.0, maxCapacity: 6000)
        XCTAssertEqual(clamped.minutes(toReach: 150), clamped.minutes(toReach: 100))
    }

    // MARK: CurrentSmoother

    func testCurrentSmootherDampensSpikesAndResetsOnDirectionOrPlugChange() {
        var smoother = CurrentSmoother(alpha: 0.3)

        let first = BatterySnapshot(percent: 60, isPluggedIn: true, isCharging: true, amperage: 2.0)
        XCTAssertEqual(smoother.update(from: first), 2.0, accuracy: 1e-9)

        // Brief dip to 1.0 A is smoothed to 0.3 * 1.0 + 0.7 * 2.0 = 1.7 A.
        let dip = BatterySnapshot(percent: 60, isPluggedIn: true, isCharging: true, amperage: 1.0)
        XCTAssertEqual(smoother.update(from: dip), 1.7, accuracy: 1e-9)

        // Sign flip resets immediately without blending positive and negative current.
        let drain = BatterySnapshot(percent: 60, isPluggedIn: true, isCharging: false, amperage: -1.5)
        XCTAssertEqual(smoother.update(from: drain), -1.5, accuracy: 1e-9)

        // Unplugging resets immediately.
        let unplugged = BatterySnapshot(percent: 60, isPluggedIn: false, isCharging: false, amperage: -0.8)
        XCTAssertEqual(smoother.update(from: unplugged), -0.8, accuracy: 1e-9)
    }

    // MARK: RemainingTimeEstimate.resolve

    func testChargingNeverMislabeledWhenPendingSystemTargetOrNotActuallyCharging() {
        var config = EngineConfig()
        config.limit = 100
        var topUpState = EngineState()
        topUpState.mode = .topUp

        // Waiting on macOS 27 PowerUIAgent: suppress ETA even if stale timeRemaining is set.
        let waiting = BatterySnapshot(
            percent: 80, isPluggedIn: true, isCharging: false, amperage: 0,
            maxCapacity: 6000, timeToEmpty: 300
        )
        XCTAssertNil(RemainingTimeEstimate.resolve(
            snapshot: waiting, activity: .charging, engineState: topUpState,
            config: config, capabilities: fullCaps, connectionIsUsable: true,
            pendingSystemTarget: 100
        ))

        // Weak charger: activity is .charging, yet battery is actually draining.
        let draining = BatterySnapshot(
            percent: 80, isPluggedIn: true, isCharging: false, amperage: -1.2,
            maxCapacity: 6000, timeToEmpty: 240
        )
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: draining, activity: .charging, engineState: topUpState,
                config: config, capabilities: fullCaps, connectionIsUsable: true,
                pendingSystemTarget: nil
            ),
            .untilEmpty(minutes: 240, approximate: false)
        )
    }

    func testChargingToFullPrefersSystemTimeAndFallsBackToLinear() {
        var config = EngineConfig()
        config.limit = 80
        var topUpState = EngineState()
        topUpState.mode = .topUp

        let withSystem = BatterySnapshot(
            percent: 70, isPluggedIn: true, isCharging: true, amperage: 3.0,
            maxCapacity: 6000, timeToFull: 52
        )
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: withSystem, activity: .charging, engineState: topUpState,
                config: config, capabilities: fullCaps, connectionIsUsable: true,
                pendingSystemTarget: nil
            ),
            .untilFull(minutes: 52, approximate: false)
        )

        let calculating = BatterySnapshot(
            percent: 70, isPluggedIn: true, isCharging: true, amperage: 3.0,
            maxCapacity: 6000, timeToFull: nil
        )
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: calculating, activity: .charging, engineState: topUpState,
                config: config, capabilities: fullCaps, connectionIsUsable: true,
                pendingSystemTarget: nil
            ),
            .untilFull(minutes: 36, approximate: true)
        )
    }

    func testUnmanagedAndUnavailableHelperStillShowSystemTimes() {
        var config = EngineConfig()
        config.limit = 80
        let onBattery = BatterySnapshot(
            percent: 60, isPluggedIn: false, isCharging: false, amperage: -1.0,
            maxCapacity: 6000, timeToEmpty: 210
        )
        let charging = BatterySnapshot(
            percent: 60, isPluggedIn: true, isCharging: true, amperage: 2.0,
            maxCapacity: 6000, timeToFull: 75
        )

        // Limiter switched off (.unmanaged)
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: onBattery, activity: .unmanaged, engineState: EngineState(),
                config: config, capabilities: fullCaps, connectionIsUsable: true,
                pendingSystemTarget: nil
            ),
            .untilEmpty(minutes: 210, approximate: false)
        )
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: charging, activity: .unmanaged, engineState: EngineState(),
                config: config, capabilities: fullCaps, connectionIsUsable: true,
                pendingSystemTarget: nil
            ),
            .untilFull(minutes: 75, approximate: false)
        )

        // Helper unavailable while charging
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: charging, activity: .charging, engineState: EngineState(),
                config: config, capabilities: .unsupported, connectionIsUsable: false,
                pendingSystemTarget: nil
            ),
            .untilFull(minutes: 75, approximate: false)
        )
    }

    func testCalibrationRestCountdownAndAdapterCyclingHold() {
        var config = EngineConfig()
        config.limit = 80
        config.sailingBuffer = 5
        config.calibrationRestDuration = 3600
        let start = referenceDate
        var restState = EngineState()
        restState.mode = .calibration(.rest)
        restState.restStartedAt = start

        let restingSnap = BatterySnapshot(percent: 15, isPluggedIn: true, isCharging: false, amperage: 0, maxCapacity: 6000)
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: restingSnap, activity: .resting, engineState: restState,
                config: config, capabilities: fullCaps, connectionIsUsable: true,
                pendingSystemTarget: nil, now: start.addingTimeInterval(25 * 60)
            ),
            .restRemaining(minutes: 35)
        )

        // Adapter-cycling Mac holding at 78 % (draining down to resumeLevel 75 %)
        let cyclingSnap = BatterySnapshot(
            percent: 78, isPluggedIn: true, isCharging: false, amperage: -1.8, maxCapacity: 6000
        )
        XCTAssertEqual(
            RemainingTimeEstimate.resolve(
                snapshot: cyclingSnap, activity: .holding, engineState: EngineState(),
                config: config, capabilities: cyclingCaps, connectionIsUsable: true,
                pendingSystemTarget: nil
            ),
            .untilTarget(minutes: 6, percent: 75)
        )

        // Normal AC-bypass holding reports nil.
        XCTAssertNil(RemainingTimeEstimate.resolve(
            snapshot: cyclingSnap, activity: .holding, engineState: EngineState(),
            config: config, capabilities: fullCaps, connectionIsUsable: true,
            pendingSystemTarget: nil
        ))
    }

    @MainActor
    func testSimmerModelSmoothsCurrentAndResolvesRemainingTime() async throws {
        let store = SettingsStore(defaults: try makeThrowawayDefaults())
        let battery = BatteryStub(BatterySnapshot(
            percent: 50, isPluggedIn: true, isCharging: true, amperage: 2.0, maxCapacity: 6000
        ))
        let model = SimmerModel(
            store: store, tickInterval: .seconds(3600),
            readSnapshot: { battery.snapshot },
            makeController: { _, _ in RecordingController() }
        )

        await model.tick(now: referenceDate)
        XCTAssertEqual(model.smoothedAmperage ?? 0, 2.0, accuracy: 1e-9)
        // 50 % → 80 % = 1800 mAh at 2 A = 54 min.
        XCTAssertEqual(model.remainingTime, .untilTarget(minutes: 54, percent: 80))

        // Sudden 4 A spike is smoothed to 0.3 * 4 + 0.7 * 2 = 2.6 A → ceil(1800 / 2600 * 60) = 42 min.
        battery.snapshot = BatterySnapshot(
            percent: 50, isPluggedIn: true, isCharging: true, amperage: 4.0, maxCapacity: 6000
        )
        await model.tick(now: referenceDate + 5)
        XCTAssertEqual(model.smoothedAmperage ?? 0, 2.6, accuracy: 1e-9)
        XCTAssertEqual(model.remainingTime, .untilTarget(minutes: 42, percent: 80))
    }
}
