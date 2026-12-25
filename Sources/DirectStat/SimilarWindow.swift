import AppKit
import DirectStatCore
import QuickLookThumbnailing
import SwiftUI

@MainActor
final class SimilarModel: ObservableObject {
    static let windowID = "similar"

    enum Phase { case setup, searching, results }

    @Published private(set) var phase: Phase = .setup
    @Published var folders: [String] = []
    @Published var kind = MediaKind.photos
    @Published var hardDisk = false
    @Published private(set) var progress: (stage: SimilarFinder.Stage, done: Int, total: Int) = (.scanning, 0, 0)
    @Published private(set) var report = SimilarReport()
    @Published private(set) var review = SimilarReview()
    /// What the shown results are about; `kind` may be changed for the next search.
    @Published private(set) var searchedKind = MediaKind.photos
    @Published private(set) var isTrashing = false

    private var finder: SimilarFinder?
    private var timer: Timer?

    // MARK: Search

    func addFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders or drives to compare"
        guard panel.runModal() == .OK else { return }
        for path in panel.urls.map(\.path) where !folders.contains(path) { folders.append(path) }
    }

    func search() {
        guard !folders.isEmpty, phase != .searching else { return }
        var options = SimilarOptions()
        options.kind = kind
        if hardDisk { options.threads = 2 }
        let f = SimilarFinder(options: options)
        finder = f
        searchedKind = kind
        progress = f.progress
        phase = .searching
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let f = self.finder else { return }
                self.progress = f.progress
            }
        }
        let folders = folders
        // Its own thread: the search blocks until it is done.
        let thread = Thread {
            let report = f.run(folders: folders)
            DispatchQueue.main.async { self.finish(f, report) }
        }
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func finish(_ f: SimilarFinder, _ report: SimilarReport?) {
        guard finder === f, let report else { return }
        stopTimer()
        self.report = report
        review = SimilarReview(groups: report.groups)
        phase = .results
    }

    func cancel() {
        finder?.cancel()
        stopTimer()
        phase = .setup
    }

    func newSearch() {
        guard !isTrashing else { return }
        phase = .setup
        review = SimilarReview()
        report = SimilarReport()
    }

    private func stopTimer() {
        finder = nil
        timer?.invalidate()
        timer = nil
    }

    // MARK: Review

    func setTicked(_ on: Bool, _ item: SimilarReview.Item, in group: SimilarReview.Group) {
        guard !isTrashing else { return }
        review.setTicked(on, item, in: group)
    }

    func tickIdentical() { review.tickIdentical() }
    func tickSimilar() { review.tickSimilar() }
    func untickAll() { review.untickAll() }

    func open(_ file: MediaFile) { NSWorkspace.shared.open(URL(fileURLWithPath: file.path)) }

    func reveal(_ file: MediaFile) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
    }

    func copyPath(_ file: MediaFile) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Paths.withoutDataVolume(file.path), forType: .string)
    }

    /// Asks for confirmation, then moves the ticked files to the Trash.
    func trashTicked() {
        let jobs = review.trashJobs
        guard !jobs.isEmpty, !isTrashing else { return }
        let files = jobs.flatMap(\.files)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = files.count == 1 ? "Move 1 file to the Trash?" : "Move \(files.count) files to the Trash?"
        let unlike = review.tickedWithoutIdentical
        let warning = unlike == 0 ? "" : "\(unlike) of \(files.count) only look similar to the file that stays. "
            + "Make sure they aren't different shots.\n\n"
        let shown = 8
        var list = files.prefix(shown).map { Paths.display($0.path) }
        if files.count > shown { list.append("…and \(files.count - shown) more") }
        alert.informativeText = "\(Fmt.bytes(review.tickedBytes)). The space is freed when you empty the Trash. "
            + "At least one file of every group stays.\n\n" + warning + list.joined(separator: "\n")
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        isTrashing = true
        Task.detached(priority: .userInitiated) {
            var trashed: Set<String> = [], failures: [SkippedFile] = []
            for job in jobs {
                let r = job.run { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
                trashed.formUnion(r.trashed)
                failures += r.failures
            }
            let gone = trashed, failed = failures
            await MainActor.run {
                self.isTrashing = false
                self.review.remove(gone)
                guard !failed.isEmpty else { return }
                let a = NSAlert()
                a.messageText = failed.count == 1 ? "Couldn't move 1 file to the Trash"
                                                  : "Couldn't move \(failed.count) files to the Trash"
                a.informativeText = failed.prefix(8)
                    .map { "\(Paths.display($0.path)): \($0.reason)" }.joined(separator: "\n\n")
                a.runModal()
            }
        }
    }
}

// MARK: - Window

/// Opens the window. A view of its own because `openWindow` needs one.
struct FindSimilarButton: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("Find Similar Photos & Videos…") { openWindow(id: SimilarModel.windowID) }
    }
}

struct SimilarView: View {
    @EnvironmentObject var model: SimilarModel
    @EnvironmentObject var app: AppModel

    var body: some View {
        Group {
            switch model.phase {
            case .setup: SimilarSetup()
            case .searching: SimilarProgress()
            case .results: SimilarResults()
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        .background(WindowReader { app.similarWindow = $0 })
    }
}

/// Reports the window a view is in.
private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    final class Reader: NSView {
        var onWindow: ((NSWindow) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { onWindow?(window) }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let v = Reader()
        v.onWindow = onWindow
        return v
    }

    func updateNSView(_ view: Reader, context: Context) {}
}

private struct SimilarSetup: View {
    @EnvironmentObject var model: SimilarModel

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 6) {
                Text("Find Similar Photos & Videos").font(.title.bold())
                Text("Finds copies that look the same, even in another size, quality or format.")
                    .foregroundStyle(.secondary)
            }
            Picker("Look for", selection: $model.kind) {
                Text("Photos").tag(MediaKind.photos)
                Text("Videos").tag(MediaKind.videos)
            }
            .pickerStyle(.segmented)
            .frame(width: 260)

            VStack(alignment: .leading, spacing: 0) {
                if model.folders.isEmpty {
                    Text("Add the folders or drives to compare. Everything inside them is searched.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(model.folders, id: \.self) { path in
                        HStack {
                            Image(systemName: "folder").foregroundStyle(.tint)
                            Text(Paths.display(path)).lineLimit(1).truncationMode(.middle).help(path)
                            Spacer()
                            Button { model.folders.removeAll { $0 == path } } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Don't search this folder")
                            .accessibilityLabel("Remove \(path)")
                        }
                    }
                }
            }
            .frame(width: 520, height: 170)
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(.separator))

            Toggle("A folder is on a hard disk (reads 2 files at once)", isOn: $model.hardDisk)
            HStack(spacing: 12) {
                Button("Add Folders…") { model.addFolders() }
                Button("Search") { model.search() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.folders.isEmpty)
            }
            .controlSize(.large)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct SimilarProgress: View {
    @EnvironmentObject var model: SimilarModel

    var body: some View {
        let p = model.progress
        VStack(spacing: 14) {
            Text(p.stage.rawValue).font(.title3)
            if p.total > 0 {
                ProgressView(value: Double(min(p.done, p.total)), total: Double(p.total)).frame(width: 360)
                Text("\(Fmt.count(min(p.done, p.total))) of \(Fmt.count(p.total))")
                    .monospacedDigit().foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.large)
            }
            Button("Cancel") { model.cancel() }
                .keyboardShortcut(.cancelAction)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

// MARK: - Results

private struct SimilarResults: View {
    @EnvironmentObject var model: SimilarModel
    @State private var showSkipped = false

    var body: some View {
        VStack(spacing: 0) {
            header.padding(10)
            Divider()
            if model.review.groups.isEmpty {
                Text(model.report.groups.isEmpty ? "No similar \(noun) found." : "No more groups to review.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(model.review.groups) { GroupRow(group: $0) }
                    }
                    .padding(14)
                }
            }
            Divider()
            footer.padding(10).background(.bar)
        }
        .disabled(model.isTrashing)
        .overlay {
            if model.isTrashing {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Moving to the Trash…")
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var noun: String { model.searchedKind == .photos ? "photos" : "videos" }

    private var header: some View {
        HStack(spacing: 14) {
            let groups = model.review.groups
            let extra = groups.reduce(0) { $0 + $1.items.count - 1 }
            Text("\(Fmt.count(groups.count)) groups · \(Fmt.count(extra)) extra copies · \(Fmt.bytes(groups.reduce(0) { $0 + $1.extraBytes }))")
                .bold()
            Text("\(Fmt.count(model.report.compared)) \(noun) compared").foregroundStyle(.secondary)
            if skippedCount > 0 {
                Button("\(Fmt.count(skippedCount)) skipped") { showSkipped = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showSkipped) { SkippedList(report: model.report) }
            }
            Spacer()
            Button("New Search") { model.newSearch() }
        }
        .lineLimit(1)
    }

    private var skippedCount: Int {
        let r = model.report
        return r.unreadable.count + r.unsupported.count + r.notDownloaded + r.tooSmall + r.blank
            + r.unreadableFolders + r.visionFailures
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Button("Tick Identical Copies") { model.tickIdentical() }
                .help("Ticks only files that are the same byte for byte as one that stays")
                .disabled(model.review.groups.isEmpty)
            Button("Tick Similar Copies") { model.tickSimilar() }
                .help("Ticks files that only look like the best one. Check them: burst shots can match too")
                .disabled(model.review.groups.isEmpty)
            Button("Untick All") { model.untickAll() }
                .disabled(model.review.ticked.isEmpty)
            Spacer()
            if !model.review.ticked.isEmpty {
                Text("\(Fmt.count(model.review.ticked.count)) ticked (\(Fmt.bytes(model.review.tickedBytes)))")
                    .monospacedDigit()
            }
            Button("Move to Trash…") { model.trashTicked() }
                .buttonStyle(.borderedProminent)
                .disabled(model.review.ticked.isEmpty)
        }
    }
}

private struct SkippedList: View {
    let report: SimilarReport

    var body: some View {
        let files = (report.unreadable + report.unsupported).sorted { $0.path < $1.path }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(counts, id: \.self) { Text($0) }
            if !files.isEmpty {
                Divider()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(files.enumerated()), id: \.offset) { _, f in
                            VStack(alignment: .leading, spacing: 1) {
                                Text(Paths.display(f.path)).lineLimit(1).truncationMode(.middle).help(f.path)
                                Text(f.reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .frame(height: 260)
            }
        }
        .padding(14)
        .frame(width: 520, alignment: .leading)
    }

    private var counts: [String] {
        [
            (report.unreadable.count, "unreadable files"),
            (report.unsupported.count, "files in a format macOS can't read"),
            (report.notDownloaded, "files only in iCloud"),
            (report.tooSmall, "files with a very small picture"),
            (report.blank, "almost blank files"),
            (report.unreadableFolders, "folders without access (grant Full Disk Access)"),
            (report.visionFailures, "photos checked only for identical copies"),
        ].filter { $0.0 > 0 }.map { "\(Fmt.count($0.0)) \($0.1)" }
    }
}

private struct GroupRow: View {
    let group: SimilarReview.Group

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(group.items.count) files · \(Fmt.bytes(group.extraBytes)) in extra copies").font(.headline)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(group.items) { FileCard(group: group, item: $0) }
                }
                .padding(.bottom, 8)
            }
            .frame(height: 300)
        }
    }
}

private struct FileCard: View {
    @EnvironmentObject var model: SimilarModel
    let group: SimilarReview.Group
    let item: SimilarReview.Item

    var body: some View {
        let file = item.file
        let ticked = model.review.isTicked(item)
        VStack(alignment: .leading, spacing: 5) {
            Thumbnail(path: file.path)
                .frame(width: 240, height: 180)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ticked ? Color.red : .clear, lineWidth: 2))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.open(file) }
                .help("Double-click to open")
            HStack(spacing: 6) {
                badge
                Spacer()
                if file.inPhotosLibrary {
                    Text("In Photos library").font(.caption).foregroundStyle(.secondary)
                        .help("Delete it in the Photos app. Removing it here would damage the library.")
                } else {
                    Toggle("Trash", isOn: Binding(
                        get: { model.review.isTicked(item) },
                        set: { model.setTicked($0, item, in: group) }))
                        .toggleStyle(.checkbox)
                        .disabled(!ticked && !model.review.canTick(item, in: group))
                        .help(!ticked && !model.review.canTick(item, in: group)
                              ? "At least one file of the group has to stay" : "Tick to move this file to the Trash")
                }
            }
            Text((file.path as NSString).lastPathComponent)
                .lineLimit(1).truncationMode(.middle).help(Paths.withoutDataVolume(file.path))
            Text(details).font(.caption).monospacedDigit()
            Text(Paths.display((file.path as NSString).deletingLastPathComponent))
                .font(.caption).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(Paths.withoutDataVolume(file.path))
        }
        .frame(width: 240)
        .contextMenu {
            Button("Open") { model.open(file) }
            Button("Reveal in Finder") { model.reveal(file) }
            Button("Copy Path") { model.copyPath(file) }
        }
    }

    private var details: String {
        let f = item.file
        var parts = ["\(f.width) × \(f.height)", Fmt.bytes(f.bytes)]
        if f.duration > 0 {
            parts.append(Duration.seconds(f.duration).formatted(.time(pattern: f.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
        }
        return parts.joined(separator: " · ")
    }

    private var badge: some View {
        let (text, color): (String, Color) =
            item.id == group.items.first?.id ? ("Best", .blue)
            : group.isIdenticalToBest(item) ? ("Identical", .green) : ("Similar", .orange)
        return Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct Thumbnail: View {
    let path: String
    @Environment(\.displayScale) private var scale
    @State private var image: NSImage?
    @State private var failed = false

    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 400
        return c
    }()

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo").font(.largeTitle).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: path) {
            if let cached = Self.cache.object(forKey: path as NSString) { image = cached; return }
            let request = QLThumbnailGenerator.Request(
                fileAt: URL(fileURLWithPath: path), size: CGSize(width: 240, height: 180),
                scale: scale, representationTypes: .thumbnail)
            do {
                let made = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
                Self.cache.setObject(made, forKey: path as NSString)
                image = made
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
