import AppKit
import SwiftUI

/// The app's only window, for everything that has to be attached to it.
@MainActor
enum MainWindow {
    /// Kept while closed, so a click on the Dock icon can bring it back.
    static var window: NSWindow?

    static var hasSheet: Bool { window?.attachedSheet != nil }

    static func show() { window?.makeKeyAndOrderFront(nil) }

    /// Runs `change` and undoes any resizing it causes: macOS may adjust the
    /// window when toolbar buttons appear or go away.
    static func keepingFrame(_ change: () -> Void) {
        let frame = window?.frame
        change()
        guard let window, let frame else { return }
        DispatchQueue.main.async {
            if window.frame != frame, !window.styleMask.contains(.fullScreen) {
                window.setFrame(frame, display: true)
            }
        }
    }

    /// Shows an alert as a sheet. `then` gets true for the first button.
    static func present(_ alert: NSAlert, then: @escaping @MainActor (Bool) -> Void = { _ in }) {
        present(alert, response: { then($0 == .alertFirstButtonReturn) })
    }

    static func present(_ alert: NSAlert, response done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        guard let window else { return }
        if !window.isVisible { show() }
        alert.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated { done(response) }
        }
    }

    /// Folder picker as a sheet. `then` isn't called if the user cancels.
    static func pickFolders(message: String, prompt: String, several: Bool = false,
                            then: @escaping @MainActor ([String]) -> Void) {
        guard let window, !hasSheet else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = several
        panel.message = message
        panel.prompt = prompt
        panel.beginSheetModal(for: window) { response in
            MainActor.assumeIsolated {
                let paths = panel.urls.map(\.path)
                // Close it first, so the next screen doesn't start under a sheet.
                panel.orderOut(nil)
                if response == .OK, !paths.isEmpty { then(paths) }
            }
        }
    }
}

/// Hands the window a view is in to `MainWindow`.
struct WindowReader: NSViewRepresentable {
    final class Reader: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            MainWindow.window = window
        }
    }

    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ view: Reader, context: Context) {}
}

/// Full Disk Access can't be asked for or looked up; the only way to know is
/// to try opening a file that needs it. Nothing is read from the file.
enum FullDiskAccess {
    static func isMissing() -> Bool {
        let protected = [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
            NSHomeDirectory() + "/Library/Safari/Bookmarks.plist",
        ]
        var refused = false
        for path in protected {
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            if fd >= 0 { close(fd); return false }
            if errno == EPERM || errno == EACCES { refused = true }
        }
        return refused
    }
}
