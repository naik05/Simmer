import SimmerCore
import SwiftUI

/// Gauge, status line and the master switch.
struct HeaderView: View {
    @Environment(SimmerModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 14) {
            ChargeGauge(
                percent: model.snapshot?.percent,
                limit: model.effectiveLimit,
                tint: gaugeTint,
                showsLimit: true,
                isLimiterEnabled: model.settings.isLimiterEnabled
            )

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("Simmer")
                        .font(.headline)
                    if model.connection == .dryRun {
                        DryRunBadge()
                    }
                    Spacer(minLength: 0)
                    Toggle("Charge limiter", isOn: $model.settings.isLimiterEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .help(model.settings.isLimiterEnabled
                            ? "Turn the charge limiter off and let macOS manage charging"
                            : "Turn the charge limiter on")
                }

                Label {
                    Text(StatusDescription.text(for: model))
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: statusSymbolName)
                        .foregroundStyle(gaugeTint)
                        .frame(width: 14)
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentTransition(.opacity)

                if let remaining = remainingText {
                    Text(remaining)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .animation(.smooth(duration: 0.3), value: model.activity)
        }
    }

    private var gaugeTint: Color {
        model.connection.isUsable ? model.activity.tint : Color.secondary
    }

    private var statusSymbolName: String {
        if model.connection.isUsable { return model.activity.symbolName }
        guard let snapshot = model.snapshot else { return "powerplug" }
        if snapshot.isCharging { return "bolt.fill" }
        return snapshot.isPluggedIn ? "powerplug" : "battery.50percent"
    }

    private var remainingText: String? {
        guard let estimate = model.remainingTime else { return nil }
        switch estimate {
        case .untilEmpty(let minutes, let approximate):
            return approximate
                ? "About \(Format.duration(minutes: minutes)) remaining"
                : "\(Format.duration(minutes: minutes)) remaining"
        case .untilFull(let minutes, let approximate):
            return approximate
                ? "About \(Format.duration(minutes: minutes)) until full"
                : "\(Format.duration(minutes: minutes)) until full"
        case .untilTarget(let minutes, let target):
            return "About \(Format.duration(minutes: minutes)) until \(Format.percent(target))"
        case .restRemaining(let minutes):
            return "\(Format.duration(minutes: minutes)) left in rest"
        }
    }
}

struct DryRunBadge: View {
    var body: some View {
        Text("Dry run")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.08), in: Capsule())
            .help("SMC writes are simulated. Nothing is changed on this Mac.")
    }
}
