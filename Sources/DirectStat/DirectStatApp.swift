import AppKit
import SwiftUI

@main
struct DirectStatApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @AppStorage(Notifier.key) private var notifies = true

    var body: some Scene {
        Window("DirectStat", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.similar)
        }
        .defaultSize(width: 1280, height: 820)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About DirectStat") { AboutSheet.show() }
            }
            // Where Settings… would be: this is the only setting.
            CommandGroup(replacing: .appSettings) {
                Toggle("Notify When a Scan Finishes", isOn: $notifies)
            }
            CommandGroup(replacing: .newItem) {
                Button("Scan Whole Disk") { model.scan(.disk) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                    .disabled(model.isScanning)
                Button("Scan Home Folder") { model.scan(.home) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                    .disabled(model.isScanning)
                Button("Choose Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o")
                    .disabled(model.isScanning)
                Button("Find Duplicate and Similar Files…") { model.openSimilarSetup() }
                    .disabled(model.isScanning)
                Divider()
                Button("Scan Again") { model.scanAgain() }
                    .keyboardShortcut("r")
                    .disabled(!model.isShowingResults)
                Button("Back") { model.goBack() }
                    .keyboardShortcut("[")
                    .disabled(model.screen == .start)
            }
            CommandMenu("Item") {
                Button("Reveal in Finder") { model.reveal(model.selectedItems) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.selectedItems.isEmpty)
                Button(model.selectedItems.count > 1 ? "Copy Paths" : "Copy Path") {
                    model.copyPaths(model.selectedItems)
                }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(model.selectedItems.isEmpty)
                Button("Select Parent Folder") { model.selectParent() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(model.selection?.parentDir == nil)
                Divider()
                Button("Zoom In") { model.zoomIn() }
                    .keyboardShortcut("+")
                    .disabled(!model.canZoomIn)
                Button("Zoom Out") { model.zoomOut() }
                    .keyboardShortcut("-")
                    .disabled(model.zoomRoot == nil)
                Divider()
                Button(model.deleteTitle(model.selectedItems, permanently: false)) {
                    model.delete(model.selectedItems, permanently: false)
                }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(!model.canDelete(model.selectedItems))
                Button(model.deleteTitle(model.selectedItems, permanently: true)) {
                    model.delete(model.selectedItems, permanently: true)
                }
                    .keyboardShortcut(.delete, modifiers: [.command, .option])
                    .disabled(!model.canDelete(model.selectedItems))
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // Before launching ends, or a click on a notification that opens the app is lost.
        Notifier.shared.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare binary (swift run) instead of an .app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        #if DEBUG
        scheduleSnapshotIfRequested()
        #endif
    }

    #if DEBUG
    /// Dev aid: `--snapshot out.png [--snapshot-after secs]` saves the window
    /// as a PNG after a delay, then quits. Debug builds only, like `--scan`.
    private func scheduleSnapshotIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--snapshot"), i + 1 < args.count else { return }
        let out = args[i + 1]
        var delay = 8.0
        if let j = args.firstIndex(of: "--snapshot-after"), j + 1 < args.count, let d = Double(args[j + 1]) {
            delay = d
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let view = NSApp.windows.first(where: { $0.isVisible })?.contentView?.superview,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
            NSApp.terminate(nil)
        }
    }
    #endif

    // Results live in memory, so closing the window keeps the app running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A click on the Dock icon brings the closed window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if hasVisibleWindows || MainWindow.window == nil { return true }
        MainWindow.show()
        return false
    }
}
