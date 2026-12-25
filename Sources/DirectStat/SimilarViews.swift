import AppKit
import DirectStatCore
import QuickLookThumbnailing
import SwiftUI

@MainActor
final class SimilarModel: ObservableObject {
    enum Place { case pictures, home, other }

    enum Media {
        case both, photos, videos

        var kinds: [MediaKind] {
            switch self {
            case .both: return [.photos, .videos]
            case .photos: return [.photos]
            case .videos: return [.videos]
            }
        }

        /// For use in a sentence: "Comparing photos and videos".
        func name(or: Bool = false) -> String {
            switch self {
            case .both: return or ? "photos or videos" : "photos and videos"
            case .photos: return "photos"
            case .videos: return "videos"
            }
        }
    }

    /// What a search looks for.
    struct Query {
        var media = Media.both
        var identicalOnly = false
        var adjective: String { identicalOnly ? "identical" : "similar" }
    }

    // What to search next.
    @Published var query = Query()
    @Published var place = Place.pictures
    @Published private(set) var otherFolders: [String] = []

    @Published private(set) var progress = SimilarProgress()
    /// What the running search looks for.
    @Published private(set) var searching = Query()

    // The last finished search. A cancelled one leaves it alone.
    @Published private(set) var finishedAt: Date?
    @Published private(set) var report = SimilarReport()
    @Published private(set) var review = SimilarReview()
    private(set) var searchedFolders: [String] = []
    private(set) var searched = Query()
    @Published private(set) var isTrashing = false

    private var finder: SimilarFinder?
    private var timer: Timer?

    // MARK: Setup

    var folders: [String] {
        switch place {
        case .pictures:
            let url = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            return [url?.path ?? NSHomeDirectory() + "/Pictures"]
        case .home: return [NSHomeDirectory()]
        case .other: return otherFolders
        }
    }

    /// Several folders or drives can be compared with each other.
    func addFolders() {
        MainWindow.pickFolders(message: "Choose folders or drives to compare", prompt: "Choose", several: true) {
            [weak self] in self?.add($0)
        }
    }

    func add(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        for p in paths where !otherFolders.contains(p) { otherFolders.append(p) }
        place = .other
    }

    func removeFolder(_ path: String) {
        otherFolders.removeAll { $0 == path }
        if otherFolders.isEmpty, place == .other { place = .pictures }
    }

    func removeAllFolders() {
        otherFolders = []
        if place == .other { place = .pictures }
    }

    // MARK: Search

    /// Calls `finished` when done, but not after a cancel.
    func search(_ folders: [String], for query: Query, finished: @escaping @MainActor () -> Void) {
        cancel()
        var options = SimilarOptions()
        options.kinds = query.media.kinds
        options.identicalOnly = query.identicalOnly
        let f = SimilarFinder(options: options)
        finder = f
        progress = SimilarProgress()
        searching = query
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let f = self.finder else { return }
                self.progress = f.progress
            }
        }
        // Its own thread: the search blocks until it is done.
        let thread = Thread {
            let report = f.run(folders: folders)
            DispatchQueue.main.async {
                guard self.finder === f, let report else { return }
                self.cancel()
                self.report = report
                self.review = SimilarReview(groups: report.groups)
                self.searchedFolders = folders
                self.searched = query
                self.finishedAt = Date()
                finished()
            }
        }
        thread.stackSize = 8 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func cancel() {
        finder?.cancel()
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
        guard !jobs.isEmpty, !isTrashing, !MainWindow.hasSheet else { return }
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
        MainWindow.present(alert) { [weak self] confirmed in
            if confirmed { self?.run(jobs) }
        }
    }

    private func run(_ jobs: [TrashJob]) {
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
                MainWindow.present(a)
            }
        }
    }
}

// MARK: - Setup

struct SimilarSetup: View {
    @EnvironmentObject var app: AppModel
    @EnvironmentObject var model: SimilarModel
    @State private var dropping = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Text("Find similar photos and videos").font(.system(size: 28, weight: .bold))
                VStack(alignment: .leading, spacing: 8) {
                    Text("Look for").fontWeight(.semibold)
                    Picker("Look for", selection: $model.query.media) {
                        Text("Photos and Videos").tag(SimilarModel.Media.both)
                        Text("Photos").tag(SimilarModel.Media.photos)
                        Text("Videos").tag(SimilarModel.Media.videos)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Match").fontWeight(.semibold)
                    Picker("Match", selection: $model.query.identicalOnly) {
                        Text("Similar and Identical").tag(false)
                        Text("Identical Only").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                    Text(model.query.identicalOnly
                         ? "Only exact copies, byte for byte. Usually much faster: most files don't have to be opened."
                         : "Also resized, recompressed and converted copies. Opens every file, so it can take a while.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Look in").fontWeight(.semibold)
                    VStack(alignment: .leading, spacing: 0) {
                        choice("Pictures folder", .pictures) { model.place = .pictures }
                        Divider()
                        choice("Home folder", .home) { model.place = .home }
                        Divider()
                        choice(otherLabel, .other) {
                            if model.otherFolders.isEmpty { model.addFolders() } else { model.place = .other }
                        }
                        if model.place == .other { otherFolders }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 4)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                }
                HStack(spacing: 16) {
                    Button { app.findSimilar(model.query, in: model.folders) } label: {
                        Text(model.query.identicalOnly ? "Find Identical" : "Find Similar").fontWeight(.semibold).padding(.horizontal, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.extraLarge)
                    Text("Nothing is deleted until you select files and confirm.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 520)
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let folders = Folders.among(urls)
            model.add(folders)
            return !folders.isEmpty
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping { Rectangle().strokeBorder(Color.accentColor, lineWidth: 3).allowsHitTesting(false) }
        }
    }

    private var otherLabel: String {
        switch model.otherFolders.count {
        case 0: return "Another folder…"
        case 1: return "Another folder"
        default: return "\(model.otherFolders.count) other folders"
        }
    }

    private func choice(_ title: String, _ place: SimilarModel.Place, pick: @escaping () -> Void) -> some View {
        let on = model.place == place
        return Button(action: pick) {
            HStack(spacing: 12) {
                Image(systemName: on ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 17))
                    .foregroundStyle(on ? Color.accentColor : Color.secondary)
                Text(title).font(.system(size: 15))
                Spacer()
            }
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var otherFolders: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(model.otherFolders, id: \.self) { path in
                HStack {
                    Text(Paths.display(path)).lineLimit(1).truncationMode(.middle).help(path)
                    Spacer()
                    Button { model.removeFolder(path) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless)
                        .help("Don't search this folder")
                        .accessibilityLabel("Remove \(path)")
                }
            }
            HStack {
                Button("Add Folder…") { model.addFolders() }
                Spacer()
                if model.otherFolders.count > 1 {
                    Button("Remove All") { model.removeAllFolders() }
                        .help("Clears this list. The folders themselves aren't touched")
                }
            }
            .buttonStyle(.link)
        }
        .font(.callout)
        .padding(.leading, 30)
        .padding(.bottom, 12)
    }
}

// MARK: - Results

struct SimilarResults: View {
    @EnvironmentObject var model: SimilarModel
    @State private var showSkipped = false

    var body: some View {
        VStack(spacing: 0) {
            header.padding(10)
            Divider()
            if model.review.groups.isEmpty {
                Text(model.report.groups.isEmpty ? "No \(model.searched.adjective) \(model.searched.media.name(or: true)) found." : "No more groups to review.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    // The rows sit directly in the lazy stack, so a group with
                    // hundreds of files doesn't load all its previews at once.
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.review.groups) { group in
                            GroupHeader(group: group)
                            ForEach(group.items) { FileRow(group: group, item: $0) }
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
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

    private var header: some View {
        HStack(spacing: 14) {
            let groups = model.review.groups
            let extra = groups.reduce(0) { $0 + $1.items.count - 1 }
            Text("\(Fmt.count(groups.count)) groups · \(Fmt.count(extra)) extra copies · \(Fmt.bytes(groups.reduce(0) { $0 + $1.extraBytes }))")
                .bold()
            Text("\(Fmt.count(model.report.compared)) \(model.searched.media.name()) compared").foregroundStyle(.secondary)
            if skippedCount > 0 {
                Button("\(Fmt.count(skippedCount)) skipped") { showSkipped = true }
                    .buttonStyle(.link)
                    .popover(isPresented: $showSkipped) { SkippedList(report: model.report) }
            }
            Spacer()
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
            if !model.searched.identicalOnly {
                Button("Tick Similar Copies") { model.tickSimilar() }
                    .help("Ticks files that only look like the best one. Check them: burst shots can match too")
                    .disabled(model.review.groups.isEmpty)
            }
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

private struct GroupHeader: View {
    let group: SimilarReview.Group

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(group.items.count) files").font(.headline)
            Text("\(Fmt.bytes(group.extraBytes)) in extra copies").foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.top, 18)
        .padding(.bottom, 8)
        .padding(.leading, 2)
    }
}

/// One file across the whole width. The files of a group sit right under each
/// other, which leaves room for long names and makes the previews easy to compare.
private struct FileRow: View {
    @EnvironmentObject var model: SimilarModel
    let group: SimilarReview.Group
    let item: SimilarReview.Item

    private var isFirst: Bool { item.id == group.items.first?.id }
    private var isLast: Bool { item.id == group.items.last?.id }

    var body: some View {
        let file = item.file
        let ticked = model.review.isTicked(item)
        HStack(spacing: 16) {
            Thumbnail(path: file.path)
                .frame(width: Thumbnail.size.width, height: Thumbnail.size.height)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.open(file) }
                .help("Double-click to open")
            VStack(alignment: .leading, spacing: 5) {
                Text((file.path as NSString).lastPathComponent)
                    .font(.system(size: 14, weight: .medium))
                    .lineLimit(2).truncationMode(.middle).help(Paths.withoutDataVolume(file.path))
                Text(details).font(.callout).monospacedDigit()
                Text(Paths.display((file.path as NSString).deletingLastPathComponent))
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).help(Paths.withoutDataVolume(file.path))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            badge.frame(width: 64)
            Button { model.reveal(file) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal in Finder")
            trashToggle(ticked).frame(width: 74, alignment: .leading)
        }
        .padding(8)
        .padding(.trailing, 6)
        .background {
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: isFirst ? 12 : 0, bottomLeadingRadius: isLast ? 12 : 0,
                bottomTrailingRadius: isLast ? 12 : 0, topTrailingRadius: isFirst ? 12 : 0)
            shape.fill(.quaternary.opacity(0.5))
            if ticked { shape.fill(Color.red.opacity(0.14)) }
        }
        .overlay(alignment: .top) {
            if !isFirst { Divider().padding(.leading, Thumbnail.size.width + 24) }
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button("Open") { model.open(file) }
            Button("Reveal in Finder") { model.reveal(file) }
            Button("Copy Path") { model.copyPath(file) }
        }
    }

    @ViewBuilder
    private func trashToggle(_ ticked: Bool) -> some View {
        if item.file.inPhotosLibrary {
            Text("In Photos library").font(.caption).foregroundStyle(.secondary)
                .help("Delete it in the Photos app. Removing it here would damage the library.")
        } else {
            let canTick = ticked || model.review.canTick(item, in: group)
            Toggle("Trash", isOn: Binding(
                get: { model.review.isTicked(item) },
                set: { model.setTicked($0, item, in: group) }))
                .toggleStyle(.checkbox)
                .disabled(!canTick)
                .help(canTick ? "Tick to move this file to the Trash" : "At least one file of the group has to stay")
        }
    }

    private var details: String {
        let f = item.file
        var parts = [Fmt.bytes(f.bytes)]
        // Unknown for formats macOS can't read.
        if f.width > 0 { parts.insert("\(f.width) × \(f.height)", at: 0) }
        if f.duration > 0 {
            parts.append(Duration.seconds(f.duration).formatted(.time(pattern: f.duration >= 3600 ? .hourMinuteSecond : .minuteSecond)))
        }
        return parts.joined(separator: " · ")
    }

    private var badge: some View {
        let (text, color): (String, Color) =
            isFirst ? ("Best", .blue)
            : group.isIdenticalToBest(item) ? ("Identical", .green) : ("Similar", .orange)
        return Text(text)
            .font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

private struct Thumbnail: View {
    static let size = CGSize(width: 200, height: 130)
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
                fileAt: URL(fileURLWithPath: path), size: Self.size,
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
