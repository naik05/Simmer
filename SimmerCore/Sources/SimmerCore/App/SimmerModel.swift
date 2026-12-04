import AppKit
import Observation

public enum HelperConnection: Sendable, Equatable {
    case connecting
    case connected(version: String)
    /// SMC writes are simulated in-process.
    case dryRun
    case unavailable(String)

    public var isUsable: Bool {
        switch self {
        case .connected, .dryRun: true
        case .connecting, .unavailable: false
        }
    }
}

/// The app's single source of truth: owns settings, polls telemetry, runs the charge
/// engine and schedules, and pushes the resulting commands to the helper.
///
/// UI code reads the observable properties and calls the action methods; it never talks
/// to the helper or the SMC directly.
@MainActor
@Observable
public final class SimmerModel {
    public static let shared = SimmerModel(
        history: HistoryStore(directory: HistoryStore.defaultDirectory),
        health: HealthStore(directory: HistoryStore.defaultDirectory)
    )

    // MARK: Observable state

    public var settings: SimmerSettings {
        didSet {
            guard settings != oldValue else { return }
            store.save(settings)
            settingsChanged(from: oldValue)
        }
    }

    public private(set) var snapshot: BatterySnapshot?
    /// Exponentially smoothed battery current (A) used for stable target time estimates.
    public private(set) var smoothedAmperage: Double?
    public private(set) var engineState: EngineState
    public private(set) var activity = ChargeActivity.unmanaged
    public private(set) var connection = HelperConnection.connecting
    public private(set) var capabilities = HardwareCapabilities.unsupported
    /// Most recent failure talking to the helper, for display.
    public private(set) var lastError: String?
    /// 0…1 while a calibration runs, otherwise `nil`.
    public private(set) var calibrationProgress: Double?
    /// The command most recently accepted by the helper.
    public private(set) var appliedCommand: ChargeCommand?
    /// The charge limit macOS has registered, on Macs where macOS enforces the limit.
    /// `.some(nil)` means "read, and no limit is active"; `nil` means "not read yet".
    public private(set) var systemLimit: Int??

    /// The target macOS has been asked for but has not registered yet (it can take a few
    /// minutes while charging). `nil` when nothing is pending or macOS does not enforce
    /// the limit on this Mac. `100` stands for "limit off".
    public var pendingSystemTarget: Int? {
        guard capabilities.limitEnforcedBySystem, let applied = appliedCommand,
              let percent = snapshot?.percent, let registered = systemLimit
        else { return nil }
        let expected = ChargeHardware.nativeTarget(
            chargingAllowed: applied.chargingAllowed, hold: applied.hold, percent: percent
        )
        return expected == registered ? nil : expected ?? 100
    }

    /// Adapter and displays as last observed.
    public private(set) var situation = Situation()

    /// The situation rule that currently overrides the normal limit, if any.
    public var activeSituationRule: SituationRule? {
        settings.situationRules.active(in: situation)
    }

    /// The charge limit actually in effect: a matching situation rule's, else the normal one.
    public var effectiveLimit: Int {
        activeSituationRule?.effectiveLimit ?? settings.engine.effectiveLimit
    }

    /// The engine configuration actually in effect. Where macOS enforces the limit it
    /// holds the battery right at it, so the sailing buffer does not apply.
    public var effectiveEngineConfig: EngineConfig {
        var config = settings.engine
        config.limit = effectiveLimit
        if capabilities.limitEnforcedBySystem { config.sailingBuffer = 0 }
        return config
    }

    /// Remaining time estimate for the current battery state and active control mode.
    public var remainingTime: RemainingTimeEstimate? {
        guard let snapshot else { return nil }
        return RemainingTimeEstimate.resolve(
            snapshot: snapshot,
            activity: activity,
            engineState: engineState,
            config: effectiveEngineConfig,
            capabilities: capabilities,
            connectionIsUsable: connection.isUsable,
            pendingSystemTarget: pendingSystemTarget,
            smoothedAmperage: smoothedAmperage,
            now: lastTickAt ?? Date()
        )
    }

    /// `true` when the installed helper is a different version than this app expects.
    public var helperNeedsUpdate: Bool {
        if case .connected(let version) = connection { return version != HelperCore.version }
        return false
    }

    /// Human-readable record of simulated SMC writes (dry-run mode), newest last.
    public private(set) var dryRunLog: [String] = []

    /// Battery history for the charts. In memory only unless created with a directory.
    @ObservationIgnored public let history: HistoryStore
    /// Bumped whenever a history sample was added, so charts know to reload.
    public private(set) var historyRevision = 0

    /// Daily battery health records. In memory only unless created with a directory.
    @ObservationIgnored public let health: HealthStore
    /// Bumped whenever a health record was added or changed.
    public private(set) var healthRevision = 0

    /// Called on the main actor for every engine event (limit reached, top-up finished, …).
    @ObservationIgnored public var onEvent: ((EngineEvent) -> Void)?

    // MARK: Dependencies

    public typealias ControllerFactory = @MainActor (_ dryRun: Bool, _ onWrite: @escaping @Sendable (DryRunSMC.Write) -> Void)
        -> any ChargeControlling

    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private let readSnapshot: @MainActor () -> BatterySnapshot?
    @ObservationIgnored private let makeController: ControllerFactory
    @ObservationIgnored private let tickInterval: Duration
    @ObservationIgnored private let readSystemLimit: @Sendable () -> Int?
    @ObservationIgnored private let countExternalDisplays: @MainActor () -> Int
    @ObservationIgnored private var controller: (any ChargeControlling)?
    @ObservationIgnored private var engine: ChargeEngine
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var isTicking = false
    @ObservationIgnored private var needsTick = false
    @ObservationIgnored private var isSleeping = false
    @ObservationIgnored private var lastSentAt = Date.distantPast
    @ObservationIgnored private var lastConnectAttempt = Date.distantPast
    @ObservationIgnored private var lastConfiguredPolicy: FailSafePolicy?
    @ObservationIgnored private var lastSystemLimitRead = Date.distantPast
    @ObservationIgnored private var lastScheduleCheck = Date()
    @ObservationIgnored private var lastTickAt: Date?
    @ObservationIgnored private var currentSmoother = CurrentSmoother()
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    public init(
        store: SettingsStore = SettingsStore(),
        tickInterval: Duration = .seconds(5),
        readSnapshot: (@MainActor () -> BatterySnapshot?)? = nil,
        makeController: ControllerFactory? = nil,
        readSystemLimit: @escaping @Sendable () -> Int? = { SystemChargeLimit.registered() },
        history: HistoryStore = HistoryStore(directory: nil),
        health: HealthStore = HealthStore(directory: nil),
        countExternalDisplays: (@MainActor () -> Int)? = nil
    ) {
        self.store = store
        self.countExternalDisplays = countExternalDisplays ?? {
            NSScreen.screens.count { screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                else { return false }
                return CGDisplayIsBuiltin(number.uint32Value) == 0
            }
        }
        self.history = history
        self.health = health
        self.readSystemLimit = readSystemLimit
        self.tickInterval = tickInterval
        settings = store.loadSettings()
        let state = store.loadEngineState()
        engine = ChargeEngine(state: state)
        engineState = state

        if let readSnapshot {
            self.readSnapshot = readSnapshot
        } else {
            let reader = BatteryReader(smc: try? AppleSMC())
            self.readSnapshot = { reader.read() }
        }
        self.makeController = makeController ?? { dryRun, onWrite in
            if dryRun { DryRunChargeController(onWrite: onWrite) } else { XPCChargeController() }
        }
    }

    // MARK: Lifecycle

    /// Starts polling. Safe to call more than once.
    public func start() {
        guard loopTask == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemWillSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemDidWake() }
        })
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tick()
                try? await Task.sleep(for: self.tickInterval)
            }
        }
    }

    /// Call from `applicationWillTerminate`. Dropping the connection lets the helper apply
    /// the fail-safe policy (reset to stock unless the user chose to keep the state).
    public func prepareForTermination() {
        loopTask?.cancel()
        loopTask = nil
        history.flush()
        controller?.disconnect()
        controller = nil
    }

    /// Re-establishes the helper connection, e.g. right after installing the helper.
    public func reconnect() async {
        controller?.disconnect()
        controller = nil
        connection = .connecting
        appliedCommand = nil
        await connect()
        await tick()
    }

    // MARK: Actions

    public func setLimit(_ percent: Int) {
        settings.engine.limit = min(max(percent, EngineConfig.limitRange.lowerBound), EngineConfig.limitRange.upperBound)
    }

    /// Drains the battery down to the limit while staying plugged in.
    public func startDischarge() {
        guard capabilities.canDischarge else { return }
        mutateEngine { $0.startDischarge() }
    }

    /// Charges to 100 % once, then returns to the configured limit.
    public func startTopUp() {
        mutateEngine { $0.startTopUp() }
    }

    public func startCalibration() {
        guard capabilities.canDischarge, let percent = snapshot?.percent else { return }
        mutateEngine { $0.startCalibration(currentPercent: percent) }
    }

    /// Cancels discharge, top-up or calibration.
    public func returnToNormal() {
        mutateEngine { $0.returnToNormal() }
    }

    public func perform(_ action: ScheduleAction) {
        switch action {
        case .topUp: startTopUp()
        case .setLimit(let percent): setLimit(percent)
        case .startDischarge: startDischarge()
        case .returnToNormal: returnToNormal()
        case .startCalibration: startCalibration()
        }
    }

    public func clearDryRunLog() {
        dryRunLog.removeAll()
    }

    /// Runs one control cycle now instead of waiting for the next poll.
    public func refresh() {
        Task { await tick() }
    }

    // MARK: Control loop

    func tick(now: Date = Date()) async {
        guard !isTicking else {
            needsTick = true
            return
        }
        isTicking = true
        defer {
            isTicking = false
            if needsTick {
                needsTick = false
                refresh()
            }
        }

        if !connection.isUsable, now.timeIntervalSince(lastConnectAttempt) >= 10 {
            await connect(now: now)
        }

        snapshot = readSnapshot()
        // While Simmer itself disconnected the adapter, the system reports "unplugged".
        // Keep treating the Mac as plugged in, or the engine would flap.
        if adapterIsDisconnectedBySimmer, snapshot?.isPluggedIn == false {
            snapshot?.isPluggedIn = true
        }
        guard let snapshot else {
            activity = .unmanaged
            currentSmoother.reset()
            smoothedAmperage = nil
            return
        }

        lastTickAt = now
        smoothedAmperage = currentSmoother.update(from: snapshot)
        updateSituation(from: snapshot)
        runSchedules(now: now)
        let limitInEffect = settings.isLimiterEnabled ? effectiveLimit : nil
        if history.record(snapshot, limit: limitInEffect, at: now) {
            historyRevision += 1
            // Health changes slowly; checking once per history sample is plenty.
            if health.record(snapshot, at: now) { healthRevision += 1 }
        }

        var command = ChargeCommand.stock
        if settings.isLimiterEnabled {
            let output = engine.tick(snapshot: snapshot, config: effectiveEngineConfig, now: now)
            activity = output.activity
            command = isSleeping ? sleepCommand(from: output.command) : output.command
            output.events.forEach { onEvent?($0) }
        } else {
            activity = .unmanaged
        }
        publishEngineState()
        calibrationProgress = engine.calibrationProgress(snapshot: snapshot, config: effectiveEngineConfig, now: now)
        // A situation rule can change the limit that should be kept when Simmer quits.
        if connection.isUsable, let controller, failSafePolicy != lastConfiguredPolicy {
            let policy = failSafePolicy
            lastConfiguredPolicy = policy
            try? await controller.configure(policy)
        }
        await send(command, now: now)
        await refreshSystemLimit()
    }

    private func connect(now: Date = Date()) async {
        lastConnectAttempt = now
        let controller = controller ?? makeController(settings.dryRun) { [weak self] write in
            Task { @MainActor in self?.recordDryRunWrite(write) }
        }
        self.controller = controller
        do {
            let handshake = try await controller.handshake()
            lastConfiguredPolicy = failSafePolicy
            try await controller.configure(failSafePolicy)
            capabilities = handshake.capabilities
            connection = handshake.isDryRun ? .dryRun : .connected(version: handshake.version)
            lastError = nil
        } catch {
            connection = .unavailable(String(describing: error))
        }
    }

    private func send(_ command: ChargeCommand, now: Date) async {
        guard connection.isUsable, let controller else { return }
        // Resend unchanged commands periodically: they double as the helper's heartbeat.
        guard command != appliedCommand || now.timeIntervalSince(lastSentAt) >= 30 else { return }
        do {
            try await controller.apply(command)
            appliedCommand = command
            lastSentAt = now
            lastError = nil
        } catch let error as HelperError {
            lastError = error.description
            if case .connection = error {
                connection = .unavailable(error.description)
                appliedCommand = nil
            }
        } catch {
            lastError = String(describing: error)
        }
    }

    private func refreshSystemLimit() async {
        guard capabilities.limitEnforcedBySystem, connection.isUsable else {
            systemLimit = nil
            return
        }
        // Reading spawns `pmset`; every few ticks is plenty.
        let now = Date()
        guard systemLimit == nil || now.timeIntervalSince(lastSystemLimitRead) >= 12 else { return }
        lastSystemLimitRead = now
        let read = readSystemLimit
        let value = await Task.detached { read() }.value
        if systemLimit != .some(value) { systemLimit = .some(value) }
    }

    private func updateSituation(from snapshot: BatterySnapshot) {
        var observed = Situation(
            adapterWatts: snapshot.adapterWatts.map { Int($0.rounded()) },
            externalDisplayCount: countExternalDisplays()
        )
        // While Simmer has the adapter disconnected its wattage is not reported; keep the
        // last one, or an adapter rule would switch itself off mid-discharge.
        if observed.adapterWatts == nil, adapterIsDisconnectedBySimmer {
            observed.adapterWatts = situation.adapterWatts
        }
        if observed != situation { situation = observed }
    }

    private func runSchedules(now: Date) {
        let due = Scheduler.dueRules(settings.schedules, after: lastScheduleCheck, upTo: now)
        lastScheduleCheck = now
        for rule in due { perform(rule.action) }
    }

    private func mutateEngine(_ body: (inout ChargeEngine) -> Void) {
        let previousMode = engine.state.mode
        body(&engine)
        if engine.state.mode != previousMode {
            currentSmoother.reset()
            smoothedAmperage = snapshot?.amperage
        }
        publishEngineState()
        refresh()
    }

    private func publishEngineState() {
        guard engine.state != engineState else { return }
        engineState = engine.state
        store.save(engine.state)
    }

    private func settingsChanged(from old: SimmerSettings) {
        if settings.dryRun != old.dryRun {
            Task { await reconnect() }
            return
        }
        if failSafePolicy != lastConfiguredPolicy, connection.isUsable, let controller {
            let policy = failSafePolicy
            lastConfiguredPolicy = policy
            Task { try? await controller.configure(policy) }
        }
        refresh()
    }

    private func recordDryRunWrite(_ write: DryRunSMC.Write) {
        let time = Date().formatted(date: .omitted, time: .standard)
        dryRunLog.append("\(time)  \(write.key) ← \(write.hex)")
        if dryRunLog.count > 200 { dryRunLog.removeFirst(dryRunLog.count - 200) }
    }

    /// What the helper should leave behind; a kept limit is the one in effect right now.
    private var failSafePolicy: FailSafePolicy {
        var policy = settings.failSafePolicy
        if policy.persistentBand != nil { policy.persistentBand = effectiveEngineConfig.holdBand }
        return policy
    }

    private var adapterIsDisconnectedBySimmer: Bool {
        guard let applied = appliedCommand else { return false }
        return !applied.adapterConnected || (capabilities.holdsByDischarging && !applied.chargingAllowed)
    }

    // MARK: Sleep

    /// While asleep nobody watches the battery, so never sleep in a forced discharge, and
    /// (if enabled) hand the limit to the firmware / inhibit charging in limiter mode.
    private func sleepCommand(from command: ChargeCommand) -> ChargeCommand {
        var command = command
        command.adapterConnected = true
        // Holding by running from the battery must not continue unattended during sleep.
        if capabilities.holdsByDischarging {
            command.chargingAllowed = true
            return command
        }
        // macOS keeps enforcing its own limit while asleep; nothing to change.
        if capabilities.limitEnforcedBySystem { return command }
        if settings.stopChargingBeforeSleep, engine.state.mode == .normal {
            command.chargingAllowed = false
            command.hold = effectiveEngineConfig.holdBand
        }
        return command
    }

    private func systemWillSleep() {
        isSleeping = true
        refresh()
    }

    private func systemDidWake() {
        isSleeping = false
        appliedCommand = nil
        currentSmoother.reset()
        smoothedAmperage = nil
        lastScheduleCheck = max(lastScheduleCheck, Date().addingTimeInterval(-15 * 60))
        refresh()
    }
}
