#if os(iOS)
import SwiftUI

/// Ends delegated agents after an hour of inactivity: in the `/delegate` introduction and in
/// Settings. The helper on each machine does it, so it needs what installs the helper: notifications.
struct EndDelegatedToggle: View {
    @State private var on = Delivery.prefs.endDelegated

    static var available: Bool { PushRegistration.shared.enabled || debugFlag("bergr.demo") }

    static var note: String {
        available
            ? "Only finished ones, on every machine with Bergr's helper. Their conversations are kept."
            : "Needs notifications turned on in Settings: the helper on each machine does this."
    }

    var body: some View {
        Toggle("End delegated agents after an hour of inactivity", isOn: Binding(
            get: { on && Self.available },
            set: { value in
                on = value
                var prefs = Delivery.prefs
                prefs.endDelegated = value
                Delivery.prefs = prefs
            }))
            .disabled(!Self.available)
            .accessibilityIdentifier("end-delegated")
            .onAppear { on = Delivery.prefs.endDelegated }
    }
}
#endif
