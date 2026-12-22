#if os(iOS)
import SwiftUI

/// Ends delegated agents after an hour of inactivity: in the `/delegate` introduction and in
/// Settings, with what it does under it, then which machines took the change. The helper on each
/// machine does the ending, so it needs what installs the helper: notifications.
struct EndDelegatedToggle: View {
    /// In the helper pop-up: false until the helpers there are updated, then the machines are asked.
    var helpersReady = true
    @State private var on = Delivery.prefs.endDelegated
    @State private var result: String?
    @State private var sending = 0

    private var available: Bool { PushRegistration.shared.canEndDelegated || debugFlag("bergr.demo") }

    private var note: String {
        if !available { return "Needs notifications turned on in Settings: the helper on each machine does this." }
        if sending > 0 { return "Telling your machines…" }
        if !helpersReady, on { return "Starts once the helpers are updated." }
        return result ?? "Only finished ones, on every machine with Bergr's helper. Their conversations are kept."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("End delegated agents after an hour of inactivity", isOn: Binding(
                get: { on && available },
                set: { send($0) }))
                .disabled(!available)
                .accessibilityIdentifier("end-delegated")
            Text(note)
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("end-delegated-note")
        }
        .onAppear { on = Delivery.prefs.endDelegated }
        .onChange(of: helpersReady) { _, ready in if ready, on { send(true) } }
    }

    private func send(_ value: Bool) {
        on = value
        sending += 1
        Task {
            let said = await PushRegistration.shared.setEndDelegated(value)
            sending -= 1
            if on == value { result = said }
        }
    }
}
#endif
