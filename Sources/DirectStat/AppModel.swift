import AppKit
import DirectStatCore
import SwiftUI

/// What a scan covers.
enum Target: Equatable {
    case disk, home, similar
    case folder(String)

    /// Results are kept per slot: a scan of another folder replaces the last one.
    enum Slot { case disk, home, folder }

    var slot: Slot? {
        switch self {
        case .disk: return .disk
        case .home: return .home
        case .folder: return .folder
        case .similar: return nil
        }
    }
}

enum Screen: Equatable {
    case start
    case scanning(Target)
    case results(Target)
    case similarSetup
}

/// A finished scan of a folder tree, kept until the app quits.
struct ScanSession {
    let target: Target
    let result: ScanResult
    let finishedAt: Date
    var hogs: [Hog]
    var largestFiles: [ItemRef]
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var screen: Screen = .start
    @Published private(set) var progress = ScanProgress()
    @Published private var sessions: [Target.Slot: ScanSession] = [:]
    /// The startup disk, for the start screen.
    @Published private(set) var disk: VolumeInfo?
    /// The disk that holds the shown results.
    @Published private(set) var volume: VolumeInfo?
    @Published private(set) var accessMissing = false
    /// The user went to System Settings to turn on Full Disk Access.
    @Published private(set) var accessRequested = false
    /// Bumped whenever the tree changes (an item was deleted).
    @Published private(set) var revision = 0
    /// Folders whose contents changed in the last deletion.
    private(set) var changedDirs: [DirNode] = []
    @Published private(set) var busyMessage: String?
    /// The main selected item: the one the treemap, zoom and Open act on.
    /// Setting it to an item outside `selectedItems` selects only that item.
    @Published var selection: ItemRef? {
        didSet {
            if let s = selection {
                if !selectedItems.contains(s) { selectedItems = [s] }
            } else if !selectedItems.isEmpty {
                selectedItems = []
            }
        }
    }
    /// Every selected row of the folder tree. Contains `selection` when it is set.
    @Published private(set) var selectedItems: [ItemRef] = []
    /// Folder the treemap is zoomed into. Nil means the scan root.
    @Published var zoomRoot: DirNode?

    let similar = SimilarModel()
    private var scanner: DiskScanner?
    private var timer: Timer?
    private var keyMonitor: Any?

    init() {
        refreshSystemState()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let key = event.keyCode, flags = event.modifierFlags
            let handled = MainActor.assumeIsolated { self?.handleKey(key, flags) ?? false }
            return handled ? nil : event
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshSystemState()
                Notifier.shared.refresh()
            }
        }
        #if DEBUG
        // Dev aid: `DirectStat --scan <path>` starts scanning right away.
        // Debug builds only: the installed app has Full Disk Access, and any
        // local process could launch it with arguments.
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--scan"), i + 1 < args.count {
            let path = args[i + 1]
            DispatchQueue.main.async { self.scan(path == "/" ? .disk : .folder(path)) }
        }
        #endif
    }

    // MARK: Shown results

    func session(_ slot: Target.Slot) -> ScanSession? { sessions[slot] }

    /// The results on screen, if they are a folder tree.
    private var shown: ScanSession? {
        guard case .results(let target) = screen, let slot = target.slot else { return nil }
        return sessions[slot]
    }

    var result: ScanResult? { shown?.result }
    var hogs: [Hog] { shown?.hogs ?? [] }
    var largestFiles: [ItemRef] { shown?.largestFiles ?? [] }
    var treemapRoot: DirNode? { zoomRoot ?? result?.root }

    var diskName: String { disk?.name ?? "Macintosh HD" }

    func name(of target: Target) -> String {
        switch target {
        case .disk: return diskName
        case .home: return "Home folder"
        case .similar:
            switch screen {
            case .scanning: return similar.searching.title
            case .results: return similar.searched.title
            default: return "Duplicate and similar files"
            }
        case .folder(let path): return FileManager.default.displayName(atPath: path)
        }
    }

    var title: String {
        switch screen {
        case .start: return "DirectStat"
        case .similarSetup: return name(of: .similar)
        case .results(.similar):
            if similar.showsFolders { return "Similar folders" }
            guard let i = similar.comparedIndex else { return name(of: .similar) }
            return "Compare group \(Fmt.count(i + 1)) of \(Fmt.count(similar.review.shown.count))"
        case .scanning(let t), .results(let t): return name(of: t)
        }
    }

    var subtitle: String {
        switch screen {
        case .start, .similarSetup: return ""
        case .scanning: return "Scanning…"
        case .results(.similar):
            if similar.showsFolders {
                return similar.folders.count == 1 ? "1 pair" : "\(Fmt.count(similar.folders.count)) pairs"
            }
            if let g = similar.comparedGroup { return "\(Fmt.count(g.items.count)) files, \(g.extraText)" }
            let r = similar.report
            let of = r.stopped ? " of \(Fmt.count(r.compared + r.notCompared))" : ""
            return "\(similar.finishedText ?? ""), \(Fmt.count(r.compared))\(of) \(similar.searched.media.name()) compared"
        case .results:
            return shown.map { "\(Fmt.bytes($0.result.root.size)), scanned at \(Fmt.time($0.finishedAt))" } ?? ""
        }
    }

    // MARK: Screens

    var isScanning: Bool { if case .scanning = screen { return true } else { return false } }
    var isComparing: Bool { screen == .results(.similar) && similar.comparing != nil }
    var isShowingResults: Bool { if case .results = screen { return true } else { return false } }

    /// One scan at a time, and none while files are being deleted.
    private var canStartScan: Bool {
        !isScanning && busyMessage == nil && !similar.isBusy
    }

    private func go(_ next: Screen) {
        // Menu commands act on the selection, so it must not outlive its screen.
        selection = nil
        zoomRoot = nil
        similar.selected = nil
        MainWindow.keepingFrame {
            similar.stopComparing()
            similar.hideFolders()
            screen = next
        }
    }

    /// Leads to the start screen, or from a comparison to its list. Stops a running scan and drops what it
    /// found so far; earlier finished results are kept.
    func goBack() {
        guard screen != .start, !MainWindow.hasSheet, similar.merging == nil else { return }
        if screen == .results(.similar), similar.showsFolders { similar.hideFolders(); return }
        if isComparing { similar.stopComparing(); return }
        stopScan()
        refreshSystemState()
        go(.start)
    }

    func showResults(_ target: Target) {
        guard !isScanning, similar.merging == nil, !MainWindow.hasSheet else { return }
        if let slot = target.slot {
            guard let session = sessions[slot] else { return }
            selection = nil
            zoomRoot = nil
            volume = VolumeInfo.forPath(session.result.rootPath)
        } else if similar.finishedAt == nil {
            return
        }
        go(.results(target))
    }

    func openSimilarSetup() {
        guard !isScanning, similar.merging == nil, !MainWindow.hasSheet else { return }
        go(.similarSetup)
    }

    // MARK: Scanning

    /// Asks for a folder. What happens with it depends on the screen.
    func chooseFolder() {
        if screen == .similarSetup {
            similar.addFolders()
        } else if canStartScan {
            MainWindow.pickFolders(message: "Choose a folder to scan", prompt: "Scan") { [weak self] in
                // Not `scan`: the picker's sheet may still be closing.
                self?.startScan(.folder($0[0]))
            }
        }
    }

    func scanAgain() {
        guard case .results(let target) = screen else { return }
        if target == .similar { findSimilar(similar.searched, in: similar.searchedFolders) } else { scan(target) }
    }

    func findSimilar(_ query: SimilarModel.Query, in folders: [String]) {
        guard canStartScan, !MainWindow.hasSheet, !folders.isEmpty else { return }
        go(.scanning(.similar))
        similar.search(folders, for: query) { [weak self] in
            guard let self else { return }
            self.go(.results(.similar))
            Notifier.shared.scanFinished("Search finished", self.similar.summary)
        }
    }

    func scan(_ target: Target) {
        if !MainWindow.hasSheet { startScan(target) }
    }

    private func startScan(_ target: Target) {
        let path: String
        switch target {
        case .disk: path = "/"
        case .home: path = NSHomeDirectory()
        case .folder(let p): path = p
        case .similar: return
        }
        guard canStartScan else { return }
        disk = VolumeInfo.forPath("/")
        let s = DiskScanner(path: path)
        scanner = s
        progress = ScanProgress()
        go(.scanning(target))
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let s = self.scanner else { return }
                self.progress = s.progress
            }
        }
        Task.detached(priority: .userInitiated) {
            guard let r = s.run() else { return }
            let hogs = HogFinder.find(in: r)
            let files = Queries.largestFiles(in: r.root, limit: 300)
            await MainActor.run {
                // Cancelled in the meantime.
                guard self.scanner === s, let slot = target.slot else { return }
                self.stopScan()
                self.sessions[slot] = ScanSession(target: target, result: r, finishedAt: Date(),
                                                  hogs: hogs, largestFiles: files)
                self.selection = nil
                self.zoomRoot = nil
                self.volume = VolumeInfo.forPath(r.rootPath)
                self.go(.results(target))
                Notifier.shared.scanFinished("Scan finished", "\(self.name(of: target)): \(Fmt.bytes(r.root.size))")
            }
        }
    }

    private func stopScan() {
        scanner?.cancel()
        scanner = nil
        timer?.invalidate()
        timer = nil
        similar.cancel()
    }

    // MARK: System state

    private func refreshSystemState() {
        disk = VolumeInfo.forPath("/")
        checkAccess()
    }

    func checkAccess() {
        accessMissing = FullDiskAccess.isMissing()
        if !accessMissing { accessRequested = false }
    }

    func openFullDiskAccessSettings() {
        accessRequested = true
        let url = "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles"
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    // MARK: Navigation

    func select(_ ref: ItemRef?) { selection = ref }

    /// Called by the folder tree with all its selected rows.
    func setSelection(_ items: [ItemRef], primary: ItemRef?) {
        selectedItems = items
        selection = primary ?? items.last
    }

    /// Keys without modifiers. The rest is left to the menu shortcuts.
    private func handleKey(_ key: UInt16, _ flags: NSEvent.ModifierFlags) -> Bool {
        // Only in the main window, not in an alert, panel or sheet.
        guard flags.intersection([.command, .option, .control, .shift]).isEmpty,
              NSApp.modalWindow == nil,
              let window = NSApp.keyWindow, window === MainWindow.window, window.attachedSheet == nil,
              !(window.firstResponder is NSText) else { return false }
        if screen == .results(.similar) { return similar.handleKey(key) }
        // The Delete key (or forward delete) moves the selection to the Trash.
        let deleteKeys: Set<UInt16> = [51, 117]
        guard deleteKeys.contains(key), canDelete(selectedItems) else { return false }
        delete(selectedItems, permanently: false)
        return true
    }

    func selectParent() {
        guard let sel = selection, let p = sel.parentDir else { return }
        selection = .dir(p)
    }

    var canZoomIn: Bool { selection != nil && zoomTarget(selection!) !== treemapRoot }

    func zoomIn() {
        guard let sel = selection else { return }
        zoomRoot = zoomTarget(sel)
        if zoomRoot === result?.root { zoomRoot = nil }
    }

    func zoomOut() {
        guard let z = zoomRoot else { return }
        zoomRoot = (z.parent === result?.root) ? nil : z.parent
    }

    private func zoomTarget(_ ref: ItemRef) -> DirNode {
        switch ref {
        case .dir(let d): return d.isEmpty ? (d.parent ?? d) : d
        case .file(let d, _): return d
        }
    }

    // MARK: Actions

    func reveal(_ ref: ItemRef) { reveal([ref]) }

    func reveal(_ refs: [ItemRef]) {
        let urls = refs.filter(\.hasExactPath).map { URL(fileURLWithPath: $0.path) }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func open(_ ref: ItemRef) {
        guard ref.hasExactPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: ref.path))
    }

    func copyPath(_ ref: ItemRef) { copyPaths([ref]) }

    /// One path per line.
    func copyPaths(_ refs: [ItemRef]) {
        let paths = refs.filter(\.hasExactPath).map { Paths.withoutDataVolume($0.path) }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    func canDelete(_ ref: ItemRef?) -> Bool {
        guard let ref, let result, busyMessage == nil else { return false }
        return ref != .dir(result.root) && ref.hasExactPath
    }

    func canDelete(_ refs: [ItemRef]) -> Bool {
        !refs.isEmpty && refs.allSatisfy { canDelete($0) }
    }

    /// Menu title for deleting `refs`, e.g. "Move 3 Items to Trash…".
    func deleteTitle(_ refs: [ItemRef], permanently: Bool) -> String {
        let n = ItemRef.outermost(refs).count
        if n <= 1 { return permanently ? "Delete Permanently…" : "Move to Trash…" }
        return permanently ? "Delete \(n) Items Permanently…" : "Move \(n) Items to Trash…"
    }

    func delete(_ ref: ItemRef, permanently: Bool) { delete([ref], permanently: permanently) }

    /// Asks for confirmation, then moves the items to the Trash or deletes them.
    /// Items inside another selected folder go with that folder.
    func delete(_ refs: [ItemRef], permanently: Bool) {
        let items = ItemRef.outermost(refs)
        guard !MainWindow.hasSheet, canDelete(items), let result else { return }
        let trash = NSHomeDirectory() + "/.Trash/"
        // Items already in the Trash can only be deleted for good.
        let permanent = permanently || items.contains { Paths.withoutDataVolume($0.path).hasPrefix(trash) }
        let size = Fmt.bytes(items.reduce(0) { $0 + $1.size })
        let freed = permanent
            ? "\(size) will be freed. This can't be undone."
            : "\(size). The space is freed when you empty the Trash."

        let alert = NSAlert()
        alert.alertStyle = .warning
        if items.count == 1, let only = items.first {
            alert.messageText = permanent
                ? "Delete “\(only.name)” permanently?"
                : "Move “\(only.name)” to the Trash?"
            alert.informativeText = "\(freed)\n\n\(Paths.withoutDataVolume(only.path))"
        } else {
            alert.messageText = permanent
                ? "Delete \(items.count) items permanently?"
                : "Move \(items.count) items to the Trash?"
            let shown = 8
            var list = items.prefix(shown).map { Paths.withoutDataVolume($0.path) }
            if items.count > shown { list.append("…and \(items.count - shown) more") }
            alert.informativeText = "\(freed)\n\n" + list.joined(separator: "\n")
        }
        alert.addButton(withTitle: permanent ? "Delete" : "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        if permanent { alert.buttons[0].hasDestructiveAction = true }
        MainWindow.present(alert) { [weak self] confirmed in
            guard confirmed, let self, self.result === result else { return }
            self.startDeleting(items, permanent: permanent, in: result)
        }
    }

    private func startDeleting(_ items: [ItemRef], permanent: Bool, in result: ScanResult) {
        let what = items.count == 1 ? items[0].name : "\(items.count) items"
        busyMessage = permanent ? "Deleting \(what)…" : "Moving \(what) to the Trash…"
        let jobs = items.map { DeleteJob(ref: $0, name: $0.name, path: $0.path, isDirectory: $0.isDirectory) }
        Task.detached(priority: .userInitiated) {
            var deleted: [ItemRef] = []
            var failures: [(name: String, reason: String)] = []
            for job in jobs {
                do {
                    if let problem = DeleteCheck.problem(path: job.path, isDirectory: job.isDirectory) {
                        failures.append((job.name, problem))
                        continue
                    }
                    let url = URL(fileURLWithPath: job.path)
                    if permanent {
                        try FileManager.default.removeItem(at: url)
                    } else {
                        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    }
                    deleted.append(job.ref)
                } catch {
                    failures.append((job.name, error.localizedDescription))
                }
            }
            let done = deleted, failed = failures
            await MainActor.run {
                self.busyMessage = nil
                self.applyRemoval(done, in: result)
                guard !failed.isEmpty else { return }
                let a = NSAlert()
                if failed.count == 1, let f = failed.first {
                    a.messageText = "Couldn't delete “\(f.name)”"
                    a.informativeText = f.reason
                } else {
                    a.messageText = "Couldn't delete \(failed.count) items"
                    a.informativeText = failed.prefix(8).map { "\($0.name): \($0.reason)" }.joined(separator: "\n\n")
                }
                MainWindow.present(a)
            }
        }
    }

    private func applyRemoval(_ refs: [ItemRef], in result: ScanResult) {
        // The user may have left the results, or scanned again.
        guard !refs.isEmpty, let slot = sessions.first(where: { $0.value.result === result })?.key,
              var session = sessions[slot] else { return }
        let isShown = result === self.result
        let removedDirs = refs.compactMap { ref -> DirNode? in
            if case .dir(let d) = ref { return d }
            return nil
        }
        func underRemovedDir(_ d: DirNode) -> Bool {
            removedDirs.contains { $0 === d || $0.isAncestor(of: d) }
        }
        if isShown {
            if let z = zoomRoot, underRemovedDir(z) { zoomRoot = nil }
            selection = nil
        }
        changedDirs = refs.compactMap(\.parentDir)
        // File rows in a changed folder shift index; drop them until the
        // list is rebuilt below so no row points at the wrong file.
        let changed = Set(changedDirs.map(ObjectIdentifier.init))
        session.largestFiles.removeAll { r in
            let d = r.containingDir
            return changed.contains(ObjectIdentifier(d)) || underRemovedDir(d)
        }
        for d in removedDirs {
            session.hogs = session.hogs.compactMap { $0.removing(under: d) }
        }
        sessions[slot] = session
        result.remove(refs)
        revision += 1
        if isShown { volume = VolumeInfo.forPath(result.rootPath) }
        Task.detached(priority: .utility) {
            let hogs = HogFinder.find(in: result)
            let files = Queries.largestFiles(in: result.root, limit: 300)
            await MainActor.run {
                guard self.sessions[slot]?.result === result else { return }
                self.sessions[slot]?.hogs = hogs
                self.sessions[slot]?.largestFiles = files
            }
        }
    }
}

private struct DeleteJob: Sendable {
    let ref: ItemRef
    let name: String
    let path: String
    let isDirectory: Bool
}

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func count(_ n: Int) -> String {
        n.formatted(.number)
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        f.doesRelativeDateFormatting = true
        return f
    }()

    /// "Today", "12 Mar 2024"
    static func day(_ d: Date) -> String { dayFormatter.string(from: d) }

    /// "Today at 14:05", "12 Mar 2024 at 09:30"; empty if unknown.
    static func date(_ d: Date?) -> String {
        d.map { dateFormatter.string(from: $0) } ?? ""
    }

    /// "12:31", with the date if it wasn't today.
    static func time(_ d: Date) -> String {
        d.formatted(date: Calendar.current.isDateInToday(d) ? .omitted : .abbreviated, time: .shortened)
    }

    static func percent(_ part: Int64, of whole: Int64) -> String {
        guard whole > 0 else { return "–" }
        return String(format: "%.1f%%", Double(part) / Double(whole) * 100)
    }
}
