import SwiftUI
import UIKit

/// A toolbar button whose menu is built once, as it opens, and then left alone. SwiftUI's `Menu`
/// replaces an open menu's rows whenever anything in the toolbar changes (iOS 27.0: new rows fade in
/// over the old ones and the touch is lost), which in a working chat is about every second.
struct StableMenuButton: UIViewRepresentable {
    let title: String
    let systemImage: String
    /// The menu's groups, read when it opens; gets the button, to present from.
    let sections: (UIView) -> [[UIMenuElement]]

    static func action(_ title: String, _ systemImage: String, disabled: Bool = false, destructive: Bool = false,
                       _ run: @escaping () -> Void) -> UIAction {
        var attributes: UIMenuElement.Attributes = []
        if disabled { attributes.insert(.disabled) }
        if destructive { attributes.insert(.destructive) }
        return UIAction(title: title, image: UIImage(systemName: systemImage), attributes: attributes) { _ in run() }
    }

    /// The system share sheet, from the button.
    static func share(_ text: String, from view: UIView) {
        var top = view.window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = view
        sheet.popoverPresentationController?.sourceRect = view.bounds
        top?.present(sheet, animated: true)
    }

    final class Coordinator {
        var sections: (UIView) -> [[UIMenuElement]] = { _ in [] }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        button.setImage(UIImage(systemName: systemImage), for: .normal)
        button.setPreferredSymbolConfiguration(UIImage.SymbolConfiguration(textStyle: .body, scale: .large), forImageIn: .normal)
        button.tintColor = .label
        button.accessibilityLabel = title
        button.showsMenuAsPrimaryAction = true
        button.showsLargeContentViewer = true
        button.largeContentTitle = title
        let coordinator = context.coordinator
        button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak button, weak coordinator] show in
            guard let button, let coordinator else { return show([]) }
            show(coordinator.sections(button).filter { !$0.isEmpty }.map { UIMenu(options: .displayInline, children: $0) })
        }])
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.sections = sections
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIButton, context: Context) -> CGSize? {
        CGSize(width: 44, height: 44)
    }
}
