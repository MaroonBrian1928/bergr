import Foundation
import TerminalCore

/// Addresses of pages on the agent's machine (`localhost:3000`) in chat text, made links that open
/// the preview (see `LocalPreviewSheet`).
enum LocalLinks {
    /// Links each local address in `text`, leaving ranges that already link elsewhere.
    static func link(_ text: inout AttributedString) {
        let plain = String(text.characters)
        for match in LocalWebAddress.matches(in: plain) {
            let lo = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: match.range.lowerBound))
            let hi = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: match.range.upperBound))
            if text[lo..<hi].runs.contains(where: { $0.link != nil }) { continue }
            text[lo..<hi].link = match.address.url
        }
    }
}

/// Bare web addresses in chat text (`https://example.com/x`), made links that open in the browser.
enum WebLinks {
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Links each http(s) address in `text`, leaving ranges that already link elsewhere.
    static func link(_ text: inout AttributedString) {
        let plain = String(text.characters)
        guard let detector, plain.contains("://") else { return }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let range = Range(match.range, in: plain) else { continue }
            let lo = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: range.lowerBound))
            let hi = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: range.upperBound))
            if text[lo..<hi].runs.contains(where: { $0.link != nil }) { continue }
            text[lo..<hi].link = url
        }
    }

    /// The address when a whole code span is one (`` `https://example.com` ``), else nil.
    static func whole(_ text: String) -> URL? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("http://") || t.hasPrefix("https://"), !t.contains(" "),
              let url = URL(string: t), url.host != nil else { return nil }
        return url
    }
}

/// A preview to show, for `.sheet(item:)`.
struct PreviewItem: Identifiable {
    let id = UUID()
    let address: LocalWebAddress
}

extension Notification.Name {
    /// A terminal asks its screen to preview a local page. The object is the terminal's model,
    /// `userInfo["address"]` the `LocalWebAddress`.
    static let openLocalPreview = Notification.Name("bergr.openLocalPreview")
}
