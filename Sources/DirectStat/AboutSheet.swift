import AppKit

/// About DirectStat, as a sheet on the main window.
@MainActor
enum AboutSheet {
    private static let website = URL(string: "https://scannou.github.io/directstat-mac/")!
    private static let support = URL(string: "https://ko-fi.com/scannou")!

    static func show() {
        guard !MainWindow.hasSheet else { return }
        let alert = NSAlert()
        alert.icon = NSApp.applicationIconImage
        alert.messageText = "DirectStat"
        alert.informativeText = "\(version)\n\nCopyright © 2026 Scannou. MIT License."
        alert.accessoryView = link(to: website)
        alert.addButton(withTitle: "OK")
        // Only opens the browser: the app itself never goes online.
        alert.addButton(withTitle: "Support on Ko-fi")
        MainWindow.present(alert, response: {
            if $0 == .alertSecondButtonReturn { NSWorkspace.shared.open(support) }
        })
    }

    /// "Version 0.4.0" and, below it, "Built 2026-12-26 10:15".
    private static var version: String {
        let number = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let version = number.map { "Version \($0)" } ?? "Development version"
        // When the program was linked, or signed after that.
        guard let file = Bundle.main.executableURL,
              let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        else { return version }
        let f = DateFormatter()
        // The same everywhere, so it can be quoted in a bug report.
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return "\(version)\nBuilt \(f.string(from: date))"
    }

    private static func link(to url: URL) -> NSTextField {
        // Like the alert's own text, which is no longer centered since macOS 26.
        let style = NSMutableParagraphStyle()
        if #available(macOS 26, *) {
            style.alignment = .left
            style.firstLineHeadIndent = 4
        } else {
            style.alignment = .center
        }
        let shown = (url.host() ?? "") + url.path()
        let label = NSTextField(labelWithAttributedString: NSAttributedString(
            string: shown.hasSuffix("/") ? String(shown.dropLast()) : shown,
            attributes: [.link: url, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .paragraphStyle: style]))
        // Links in a label only react when it is selectable with attributes.
        label.isSelectable = true
        label.allowsEditingTextAttributes = true
        label.frame = NSRect(x: 0, y: 0, width: 230, height: 18)
        return label
    }
}
