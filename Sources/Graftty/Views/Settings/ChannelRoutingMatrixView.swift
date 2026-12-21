import SwiftUI
import GrafttyKit

/// 8×4 routing matrix UI (TEAM-1.8, TEAM-1.17). Each recipient cell binds to
/// one bit of the corresponding `RecipientSet` field on
/// `TeamEventRoutingPreferences`, and the trailing Delivery column selects
/// Wake vs. Quiet delivery (disabled when no recipients are checked).
struct ChannelRoutingMatrixView: View {
    struct RowDescriptor {
        let label: String
        let event: RoutableEvent
        let keyPath: WritableKeyPath<TeamEventRoutingPreferences, RecipientSet>
    }

    static let rows: [RowDescriptor] = [
        RowDescriptor(label: "PR/MR state changed",   event: .prStateChanged,         keyPath: \.prStateChanged),
        RowDescriptor(label: "PR/MR merged",          event: .prMerged,               keyPath: \.prMerged),
        RowDescriptor(label: "CI conclusion changed", event: .ciConclusionChanged,    keyPath: \.ciConclusionChanged),
        RowDescriptor(label: "Mergability changed",   event: .mergabilityChanged,     keyPath: \.mergabilityChanged),
        RowDescriptor(label: "Auto-track failed",     event: .autoTrackFailed,        keyPath: \.autoTrackFailed),
        RowDescriptor(label: "Ask unanswered (5m)",   event: .worktreeAskPending,     keyPath: \.worktreeAskPending),
        RowDescriptor(label: "Blocker changed",       event: .worktreeBlockerChanged, keyPath: \.worktreeBlockerChanged),
        RowDescriptor(label: "Agent finished / exited", event: .agentLifecycle,       keyPath: \.agentLifecycle),
    ]

    static func isDeliveryDisabled(for row: RowDescriptor, in prefs: TeamEventRoutingPreferences) -> Bool {
        prefs[keyPath: row.keyPath].isEmpty
    }

    @Binding var prefs: TeamEventRoutingPreferences

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
            // Header
            GridRow {
                Text("Event")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("Root agent")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.center)
                Text("Worktree agent")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.center)
                Text("Other worktree agents")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.center)
                Text("Delivery")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .gridColumnAlignment(.center)
            }
            Divider().gridCellColumns(5)

            ForEach(Self.rows, id: \.event) { descriptor in
                row(descriptor)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func row(_ descriptor: RowDescriptor) -> some View {
        GridRow {
            Text(descriptor.label)
                .font(.callout)
            cellToggle(keyPath: descriptor.keyPath, recipient: .root, accessibilityLabel: "\(descriptor.label) — Root agent")
            cellToggle(keyPath: descriptor.keyPath, recipient: .worktree, accessibilityLabel: "\(descriptor.label) — Worktree agent")
            cellToggle(keyPath: descriptor.keyPath, recipient: .otherWorktrees, accessibilityLabel: "\(descriptor.label) — Other worktree agents")
            deliveryPicker(for: descriptor)
        }
    }

    private func cellToggle(
        keyPath: WritableKeyPath<TeamEventRoutingPreferences, RecipientSet>,
        recipient: RecipientSet,
        accessibilityLabel: String
    ) -> some View {
        Toggle(accessibilityLabel, isOn: Binding<Bool>(
            get: { prefs[keyPath: keyPath].contains(recipient) },
            set: { newValue in
                if newValue { prefs[keyPath: keyPath].insert(recipient) }
                else        { prefs[keyPath: keyPath].remove(recipient) }
            }
        ))
        .toggleStyle(.checkbox)
        .labelsHidden()
        .gridColumnAlignment(.center)
    }

    private func deliveryPicker(for descriptor: RowDescriptor) -> some View {
        Picker(
            "\(descriptor.label) — Delivery mode",
            selection: Binding<TeamInboxDeliveryMode>(
                get: { prefs.deliveryMode(for: descriptor.event) },
                set: { prefs.setDeliveryMode($0, for: descriptor.event) }
            )
        ) {
            Text("Wake").tag(TeamInboxDeliveryMode.wake)
            Text("Quiet").tag(TeamInboxDeliveryMode.quiet)
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 78)
        .disabled(Self.isDeliveryDisabled(for: descriptor, in: prefs))
        .gridColumnAlignment(.center)
    }
}
