import SwiftUI

/// Shows, once, that `/delegate` exists: nothing on screen gives it away.
enum DelegateAnnouncement {
    static let key = "delegate.announced"

    /// `-bergr.announceDelegate YES` shows it anyway, to check its design.
    static var forced: Bool { debugFlag("bergr.announceDelegate") }

    static var announced: Bool {
        UserDefaults.standard.bool(forKey: key) || SharedSettings.defaults.bool(forKey: key)
    }

    /// In both places and at once, like `LookAnnouncement.markAnnounced`.
    static func markAnnounced() {
        for d in [UserDefaults.standard, SharedSettings.defaults] {
            d.set(true, forKey: key)
            d.synchronize()
        }
    }

    /// Without machines there is nobody to delegate to yet: it waits for a later launch. One
    /// announcement per launch: the themes one goes first.
    static func shouldShow(announced: Bool, hasMachines: Bool, themesPending: Bool) -> Bool {
        !announced && hasMachines && !themesPending
    }
}

struct DelegateAnnouncer: ViewModifier {
    @Environment(HostStore.self) private var hosts
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .task {
                if !DelegateAnnouncement.forced {
                    guard !LookAnnouncement.suppressed else { return }
                    let themesPending = !LookAnnouncement.announced && !LookAnnouncement.inUse(LookAnnouncement.look)
                    guard DelegateAnnouncement.shouldShow(announced: DelegateAnnouncement.announced,
                                                          hasMachines: hosts.hosts.contains { !$0.isDemo },
                                                          themesPending: themesPending) else { return }
                }
                // After the main screen has settled, not over the launch.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                showing = true
            }
            .sheet(isPresented: $showing) {
                DelegateIntroSheet { showing = false }
                    // Marked once it is really on screen; closing it any way counts.
                    .onAppear { DelegateAnnouncement.markAnnounced() }
            }
    }
}

private struct DelegateIntroSheet: View {
    let done: () -> Void
    @Environment(\.colorScheme) private var scheme
    @ActiveLook private var look

    var body: some View {
        let palette = ChatPalette.of(scheme, look: look)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text("Hand off a task with /delegate").font(.title2.bold())
                example(palette)
                Text("In any chat, type /delegate and a task. A second agent starts on it in the same folder, and shows up under that chat while it works.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("The agents you can pick are the herdr-core templates on that machine.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(action: done) {
                    Text("Got It").frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .foregroundStyle(palette.onAccent)
                .accessibilityIdentifier("delegate-intro-done")
            }
            .padding(24)
        }
        .scrollBounceBehavior(.basedOnSize)
        #if os(iOS)
        // Large as well: with big text it needs the room.
        .presentationDetents([.medium, .large])
        #else
        .frame(width: 440, height: 380)
        #endif
    }

    /// The reply bar as it looks with the command typed.
    private func example(_ palette: ChatPalette) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("reviewer").foregroundStyle(palette.onAccent)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(palette.accent, in: Capsule())
                Text("worker").foregroundStyle(palette.text)
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(palette.bubble, in: Capsule())
            }
            .font(.footnote.weight(.semibold))
            HStack(spacing: 8) {
                (Text("/delegate").fontWeight(.semibold).foregroundStyle(palette.accent)
                    + Text(" check my last commit").foregroundStyle(palette.text))
                    .lineLimit(2)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up").font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.onAccent)
                    .frame(width: 30, height: 30)
                    .background(palette.accent, in: Circle())
            }
            .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 8)
            .background(palette.background, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(palette.border))
        }
        .accessibilityElement()
        .accessibilityLabel("Example: /delegate check my last commit")
    }
}
