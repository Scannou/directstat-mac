import AppKit
import DirectStatCore
import QuickLookThumbnailing
import SwiftUI

@MainActor
final class SimilarModel: ObservableObject {
    enum Place { case pictures, home, other }

    enum Media {
        case both, photos, videos, others, all

        var kinds: [MediaKind] {
            switch self {
            case .both: return [.photos, .videos]
            case .photos: return [.photos]
            case .videos: return [.videos]
            case .others: return [.others]
            case .all: return [.photos, .videos, .others]
            }
        }

        /// For use in a sentence: "Comparing photos and videos".
        func name(or: Bool = false) -> String {
            switch self {
            case .both: return or ? "photos or videos" : "photos and videos"
            case .photos: return "photos"
            case .videos: return "videos"
            case .others: return "other files"
            case .all: return "files"
            }
        }
    }

    /// What a search looks for.
    struct Query {
        var media = Media.both
        /// The user's choice, for photos and videos.
        var wantsIdentical = false
        /// Any other file can only be the same or not.
        var identicalOnly: Bool { wantsIdentical || media == .all }
        var title: String { media == .all ? "Duplicate files" : "Similar photos and videos" }
        var adjective: String { identicalOnly ? "identical" : "similar" }
    }

    // What to search next.
    @Published var query = Query()
    @Published var place = Place.pictures
    @Published private(set) var otherFolders: [String] = []

    @Published private(set) var progress = SimilarProgress()
    /// What the running search looks for.
    @Published private(set) var searching = Query()

    /// A folder merge in progress.
    struct Merging { var text: String; var done = 0; var total = 0 }
    @Published private(set) var merging: Merging?
    private var folderMerge: FolderMerge?
    private var mergeTimer: Timer?
    /// Files are being moved or merged.
    var isBusy: Bool { isTrashing || merging != nil }

    // The last finished search. A cancelled one leaves it alone.
    @Published private(set) var finishedAt: Date?
    @Published private(set) var report = SimilarReport()
    @Published private(set) var review = SimilarReview()
    private(set) var searchedFolders: [String] = []
    private(set) var searched = Query()
    @Published private(set) var isTrashing = false
    /// Why files couldn't be moved to the Trash the last time, by path.
    @Published private(set) var failures: [String: String] = [:]

    /// Path of the row the keyboard acts on.
    @Published var selected: String?
    /// ID of the group shown side by side. Nil shows the list.
    @Published private(set) var comparing: Int?
    /// Pairs of folders to merge, and whether they are shown instead of the list.
    @Published private(set) var folders: [SimilarFolders] = []
    @Published private(set) var showsFolders = false

    private var finder: SimilarFinder?
    private var timer: Timer?

    // MARK: Setup

    var chosenFolders: [String] {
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
                self.failures = [:]
                self.selected = nil
                self.comparing = nil
                self.showsFolders = false
                self.folders = report.folders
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

    /// "Scanned at 12:31", nil before the first search.
    var finishedText: String? {
        finishedAt.map { (report.stopped ? "Stopped at " : "Scanned at ") + Fmt.time($0) }
    }

    /// "17 groups, 19 extra copies, 5 MB", of what is shown.
    var summary: String {
        let groups = review.shown
        if groups.isEmpty { return "No \(searched.adjective) \(shownMedia.name(or: true)) found" }
        let extra = groups.reduce(0) { $0 + $1.items.count - 1 }
        return "\(Fmt.count(groups.count)) \(groups.count == 1 ? "group" : "groups"), "
            + "\(Fmt.count(extra)) extra \(extra == 1 ? "copy" : "copies"), \(Fmt.bytes(groups.reduce(0) { $0 + $1.extraBytes }))"
    }

    /// Ends the search and shows what it found so far.
    func stop() { finder?.stop() }

    // MARK: Review

    /// Nil shows photos and videos.
    var shownKind: MediaKind? {
        get { review.kind }
        set {
            guard !isTrashing else { return }
            review.kind = newValue
            selected = nil
        }
    }
    /// Only if both were searched for.
    var canChooseKind: Bool { [.both, .all].contains(searched.media) && !review.isEmpty }
    /// What the list is about, for use in a sentence.
    var shownMedia: Media {
        switch review.kind {
        case .photos: return .photos
        case .videos: return .videos
        case .others: return .others
        case nil: return searched.media
        }
    }

    func setTicked(_ on: Bool, _ item: SimilarReview.Item, in group: SimilarReview.Group) {
        guard !isTrashing else { return }
        review.setTicked(on, item, in: group)
    }

    // MARK: Folders

    func showFolders() { MainWindow.keepingFrame { showsFolders = true } }
    func hideFolders() { MainWindow.keepingFrame { showsFolders = false } }

    func startMerging(_ merge: FolderMerge, _ text: String) {
        folderMerge = merge
        merging = Merging(text: text)
        mergeTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let p = self.folderMerge?.progress else { return }
                self.merging = Merging(text: text, done: p.done, total: p.total)
            }
        }
    }

    func endMerging() {
        mergeTimer?.invalidate()
        mergeTimer = nil
        folderMerge = nil
        merging = nil
    }

    func stopMerging() { folderMerge?.cancel() }

    /// After a merge: its files are in the Trash.
    func folderIsGone(_ path: String) {
        review.remove(folder: path)
        folders.removeAll { [$0.first.path, $0.second.path].contains { $0 == path || Paths.contains(path, $0) } }
        if folders.isEmpty { hideFolders() }
    }

    // MARK: Compare

    var comparedGroup: SimilarReview.Group? { review.shown.first { $0.id == comparing } }
    var comparedIndex: Int? { review.shown.firstIndex { $0.id == comparing } }

    func compare(_ group: SimilarReview.Group) { MainWindow.keepingFrame { comparing = group.id } }
    func stopComparing() { MainWindow.keepingFrame { comparing = nil } }

    /// Goes to another group; after the last one comes the first.
    func compareNext(_ step: Int) {
        guard let i = comparedIndex, !isTrashing else { return }
        let count = review.shown.count
        comparing = review.shown[(i + step + count) % count].id
    }

    /// Arrows and Space in the list, arrows and Esc in the comparison.
    func handleKey(_ key: UInt16) -> Bool {
        guard !isBusy else { return false }
        if showsFolders {
            guard key == 53 else { return false }
            hideFolders()
            return true
        }
        if comparing != nil {
            switch key {
            case 123: compareNext(-1)
            case 124: compareNext(1)
            case 53: stopComparing()
            default: return false
            }
            return true
        }
        let rows = review.shown.flatMap { g in g.items.map { (id: $0.id, group: g) } }
        let row = rows.firstIndex { $0.id == selected }
        switch key {
        case 125: selected = rows.isEmpty ? nil : rows[min((row ?? -1) + 1, rows.count - 1)].id
        case 126: selected = rows.isEmpty ? nil : rows[max((row ?? 1) - 1, 0)].id
        case 49:
            guard let row else { return false }
            compare(rows[row].group)
        case 48:
            // Tab moves on to the buttons, where Space has to press them.
            selected = nil
            return false
        default: return false
        }
        return true
    }

    // MARK: Files

    func folder(of file: MediaFile) -> String {
        Paths.location((file.path as NSString).deletingLastPathComponent)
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
        guard !jobs.isEmpty, !isBusy, !MainWindow.hasSheet else { return }
        let files = jobs.flatMap(\.files)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = files.count == 1 ? "Move 1 file to the Trash?" : "Move \(files.count) files to the Trash?"
        let unlike = review.tickedWithoutIdentical
        let warning = unlike == 0 ? "" : "\(unlike) of \(files.count) only look similar to the file that stays. "
            + "Make sure they aren't different shots.\n\n"
        let others = review.shown.contains { g in g.kind == .others && g.items.contains { review.isTicked($0) } }
        let needed = others ? "Be careful: a program or project may need its copy exactly where it is. If you don't know what a file is for, keep it.\n\n" : ""
        let shown = 8
        var list = files.prefix(shown).map { Paths.display($0.path) }
        if files.count > shown { list.append("…and \(files.count - shown) more") }
        alert.informativeText = (review.tickedBytes == 0
            ? "These files share their data with others on the disk, so this frees almost no space. "
            : "\(Fmt.bytes(review.tickedBytes)). The space is freed when you empty the Trash. ")
            + "At least one file of every group stays.\n\n" + warning + needed + list.joined(separator: "\n")
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        MainWindow.present(alert) { [weak self] confirmed in
            if confirmed { self?.run(jobs) }
        }
    }

    private func run(_ jobs: [TrashJob]) {
        isTrashing = true
        failures = [:]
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
                let index = self.comparedIndex
                self.review.remove(gone)
                self.failures = Dictionary(failed.map { ($0.path, $0.reason) }, uniquingKeysWith: { a, _ in a })
                if let index, self.comparedIndex == nil {
                    // Nothing left to compare in this group: on to the next one.
                    let groups = self.review.shown
                    MainWindow.keepingFrame { self.comparing = groups.isEmpty ? nil : groups[min(index, groups.count - 1)].id }
                }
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
                Text("Find duplicate and similar files").font(.system(size: 28, weight: .bold))
                VStack(alignment: .leading, spacing: 8) {
                    Text("Look for").fontWeight(.semibold)
                    Picker("Look for", selection: $model.query.media) {
                        Text("Photos and Videos").tag(SimilarModel.Media.both)
                        Text("Photos").tag(SimilarModel.Media.photos)
                        Text("Videos").tag(SimilarModel.Media.videos)
                        Text("All Files").tag(SimilarModel.Media.all)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("Match").fontWeight(.semibold)
                    Picker("Match", selection: Binding(
                        get: { model.query.identicalOnly }, set: { model.query.wantsIdentical = $0 })) {
                        Text("Similar and Identical").tag(false)
                        Text("Identical Only").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.large)
                    .disabled(model.query.media == .all)
                    Text(model.query.media == .all
                         ? "Leaves out files under 10 KB, apps, code and Ableton projects, and system folders, which need their copies."
                         : model.query.identicalOnly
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
                    Button { app.findSimilar(model.query, in: model.chosenFolders) } label: {
                        Text(model.query.media == .all ? "Find Duplicates" : model.query.identicalOnly ? "Find Identical" : "Find Similar").fontWeight(.semibold).padding(.horizontal, 6)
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

/// The list, or one of its groups side by side.
struct SimilarResults: View {
    @EnvironmentObject var model: SimilarModel

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                // Stays in place under the comparison, so going back finds the
                // list where it was.
                let comparing = model.comparedGroup
                let isCovered = comparing != nil || model.showsFolders
                SimilarList()
                    .opacity(isCovered ? 0 : 1)
                    .disabled(isCovered)
                    .accessibilityHidden(isCovered)
                if model.showsFolders {
                    FolderPairs()
                } else if let comparing { CompareView(group: comparing).id(comparing.id) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !model.showsFolders {
                Divider()
                footer.padding(.horizontal, 12).frame(height: 44).background(.bar)
            }
        }
        .disabled(model.isBusy)
        .overlay {
            if let m = model.merging {
                VStack(spacing: 12) {
                    Text(m.total > 0 ? "\(m.text) \(Fmt.count(m.done)) of \(Fmt.count(m.total)) files" : m.text).monospacedDigit()
                    ProgressView(value: Double(m.done), total: Double(max(m.total, 1))).frame(width: 260)
                    Button("Stop") { model.stopMerging() }
                        .help("Both folders stay. Files copied so far are kept")
                }
                .padding(18)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            } else if model.isTrashing {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Moving to the Trash…")
                }
                .padding(14)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.comparing == nil {
                Button("Tick Identical") { model.tickIdentical() }
                    .help("Ticks only files that are the same byte for byte as one that stays")
                    .disabled(model.review.shown.isEmpty)
                if !model.searched.identicalOnly {
                    Button("Tick Similar") { model.tickSimilar() }
                        .help("Ticks files that only look like the best one. Check them: burst shots can match too")
                        .disabled(model.review.shown.isEmpty)
                }
                Button("Untick All") { model.untickAll() }
                    .disabled(!model.review.hasTicked)
            }
            Spacer()
            let ticked = model.review.tickedCount
            Text(ticked == 0 ? "0 ticked" : "\(Fmt.count(ticked)) ticked (\(Fmt.bytes(model.review.tickedBytes)))")
                .monospacedDigit()
                .help("Space that emptying the Trash will free. Copies that share their data with a file that stays free nothing")
            Button("Move to Trash…") { model.trashTicked() }
                .buttonStyle(.borderedProminent)
                .disabled(!model.review.hasTicked)
        }
    }
}

/// Widths shared by the column titles and the rows.
private enum Column {
    static let modified: CGFloat = 88, dimensions: CGFloat = 92, size: CGFloat = 66, match: CGFloat = 66
    static let finder: CGFloat = 28, trash: CGFloat = 40
    static let spacing: CGFloat = 12
    /// From the window's edge to the first and last column.
    static let margin: CGFloat = 22
}

private struct SimilarList: View {
    @EnvironmentObject var model: SimilarModel
    @State private var showSkipped = false
    /// Without the scroll bar, so the titles line up with the rows.
    @State private var listWidth: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            titles
            Divider()
            if model.review.shown.contains(where: { $0.kind == .others }) {
                OtherFilesWarning()
                Divider()
            }
            if !model.folders.isEmpty {
                FolderSuggestion()
                Divider()
            }
            if model.review.shown.isEmpty {
                Text(emptyText)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        // The rows sit directly in the lazy stack, so a group with
                        // hundreds of files doesn't load all its previews at once.
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(model.review.shown) { group in
                                GroupHeader(group: group)
                                ForEach(group.items) { FileRow(group: group, item: $0).id($0.id) }
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 14)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { listWidth = $0 }
                    }
                    .onChange(of: model.selected) { _, row in
                        if let row { proxy.scrollTo(row) }
                    }
                }
            }
        }
    }

    private var titles: some View {
        HStack(spacing: Column.spacing) {
            let groups = model.review.shown
            HStack(spacing: 14) {
                Text(groups.isEmpty ? "" : model.summary)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                    .help("Space that deleting the extra copies frees. Copies that share their data with another file aren't counted")
                if skippedCount > 0 {
                    Button("\(Fmt.count(skippedCount)) skipped") { showSkipped = true }
                        .buttonStyle(.link)
                        .popover(isPresented: $showSkipped) { SkippedList(report: model.report) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !groups.isEmpty {
                Text("Modified").frame(width: Column.modified, alignment: .trailing)
                Text("Dimensions").frame(width: Column.dimensions, alignment: .trailing)
                Text("Size").frame(width: Column.size, alignment: .trailing).help("Size on disk")
                Text("Match").frame(width: Column.match, alignment: .leading).padding(.leading, 8)
                Color.clear.frame(width: Column.finder, height: 1)
                Text("Trash").frame(width: Column.trash)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1)
        .padding(.horizontal, Column.margin)
        .frame(width: model.review.shown.isEmpty ? nil : listWidth)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: 34)
    }

    private var emptyText: String {
        let kind = model.shownKind
        guard !model.report.groups.contains(where: { kind == nil || $0.kind == kind }) else { return "No more groups to review." }
        let what = "No \(model.searched.adjective) \(model.shownMedia.name(or: true)) found"
        return model.report.stopped ? what + " before the search was stopped." : what + "."
    }

    private var skippedCount: Int {
        let r = model.report
        return r.unreadable.count + r.unsupported.count + r.notDownloaded + r.tooSmall + r.blank
            + r.unreadableFolders + r.visionFailures
    }
}

/// Unlike a photo, any other file may be there twice for a reason.
private struct OtherFilesWarning: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text("**Be careful what you remove.** A program or project may need its copy exactly where it is. If you don't know what a file is for, keep it.")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 9)
        .background(Color.orange.opacity(0.14))
        .accessibilityElement(children: .combine)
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
            Text("\(group.items.count) files").fontWeight(.semibold)
            Text(group.extraText).foregroundStyle(.secondary).monospacedDigit()
        }
        .font(.system(size: 12))
        .padding(.top, 11)
        .padding(.bottom, 5)
        .padding(.leading, 10)
    }
}

private struct FileRow: View {
    @EnvironmentObject var model: SimilarModel
    let group: SimilarReview.Group
    let item: SimilarReview.Item

    static let previewSize = CGSize(width: 66, height: 44)

    private var isFirst: Bool { item.id == group.items.first?.id }
    private var isLast: Bool { item.id == group.items.last?.id }

    var body: some View {
        let file = item.file
        let path = Paths.withoutDataVolume(file.path)
        HStack(spacing: Column.spacing) {
            Button { model.compare(group) } label: {
                Preview(path: file.path, side: 88, fillsWide: true)
                    .frame(width: Self.previewSize.width, height: Self.previewSize.height)
                    .background(Color(white: 0.11))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Compare the files of this group side by side")
            .accessibilityLabel("Compare the group of \((path as NSString).lastPathComponent)")
            VStack(alignment: .leading, spacing: 1) {
                Text((path as NSString).lastPathComponent).font(.system(size: 14, weight: .medium))
                if let failure = model.failures[item.id] {
                    Text(failure).font(.system(size: 12)).foregroundStyle(.red)
                } else {
                    Text(model.folder(of: file)).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .truncationMode(.middle)
            .help(path)
            .frame(maxWidth: .infinity, alignment: .leading)
            VStack(alignment: .trailing, spacing: 1) {
                Text(Fmt.day(file.modified))
                Text(file.modified.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(width: Column.modified, alignment: .trailing)
            .help("Last modified \(Fmt.date(file.modified))")
            VStack(alignment: .trailing, spacing: 1) {
                // Unknown for formats macOS can't read.
                Text(file.dimensionsText ?? "–")
                if let length = file.lengthText { Text(length).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .frame(width: Column.dimensions, alignment: .trailing)
            Text(Fmt.bytes(file.allocated)).frame(width: Column.size, alignment: .trailing)
            MatchLabel(group: group, item: item).frame(width: Column.match, alignment: .leading).padding(.leading, 8)
            Button { model.reveal(file) } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless)
                .help("Show in Finder")
                .accessibilityLabel("Show \((path as NSString).lastPathComponent) in Finder")
                .frame(width: Column.finder)
            TrashTick(group: group, item: item, title: "").frame(width: Column.trash)
        }
        .lineLimit(1)
        .monospacedDigit()
        .padding(.vertical, 5)
        .padding(.horizontal, 10)
        .background {
            shape.fill(.quaternary.opacity(0.5))
            if model.review.isTicked(item) { shape.fill(Color.red.opacity(0.14)) }
        }
        .overlay(alignment: .top) { if !isFirst { Divider() } }
        .overlay { if model.selected == item.id { shape.strokeBorder(Color.accentColor, lineWidth: 2) } }
        .contentShape(Rectangle())
        .onTapGesture { model.selected = item.id }
        .fileMenu(file, model)
    }

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: isFirst ? 10 : 0, bottomLeadingRadius: isLast ? 10 : 0,
                               bottomTrailingRadius: isLast ? 10 : 0, topTrailingRadius: isFirst ? 10 : 0)
    }
}

// MARK: - Compare

/// The files of one group next to each other, all at the same size.
private struct CompareView: View {
    let group: SimilarReview.Group

    var body: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 12, count = CGFloat(group.items.count)
            // Large groups scroll sideways instead of shrinking the pictures.
            let width = max(300, (geo.size.width - 32 - spacing * (count - 1)) / count)
            ScrollView(.horizontal) {
                LazyHStack(spacing: spacing) {
                    ForEach(group.items) { CompareCard(group: group, item: $0).frame(width: width) }
                }
                .padding(16)
                .frame(height: geo.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

private struct CompareCard: View {
    @EnvironmentObject var model: SimilarModel
    let group: SimilarReview.Group
    let item: SimilarReview.Item

    var body: some View {
        let file = item.file
        let path = Paths.withoutDataVolume(file.path)
        VStack(spacing: 0) {
            Preview(path: file.path, side: 1000, fillsWide: false)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(white: 0.11))
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { model.open(file) }
                .help("Double-click to open")
            VStack(alignment: .leading, spacing: 4) {
                Text((path as NSString).lastPathComponent).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                if let failure = model.failures[item.id] {
                    Text(failure).font(.system(size: 12)).foregroundStyle(.red).lineLimit(2)
                } else {
                    Text(model.folder(of: file)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                }
                Text("Modified \(Fmt.date(file.modified))").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                HStack(spacing: 8) {
                    MatchLabel(group: group, item: item)
                    Text([file.dimensionsText, Fmt.bytes(file.allocated), file.lengthText].compactMap { $0 }.joined(separator: ", "))
                        .monospacedDigit()
                        .minimumScaleFactor(0.75)
                    Spacer(minLength: 0)
                    TrashTick(group: group, item: item, title: "Trash")
                }
                .lineLimit(1)
            }
            .truncationMode(.middle)
            .help(path)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 14)
            .frame(height: 150)
            .background {
                Rectangle().fill(.quaternary.opacity(0.5))
                if model.review.isTicked(item) { Color.red.opacity(0.14) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .fileMenu(file, model)
    }
}

// MARK: - Shared by both

private struct MatchLabel: View {
    let group: SimilarReview.Group
    let item: SimilarReview.Item

    var body: some View {
        let (text, color): (String, Color) =
            item.id == group.items.first?.id ? ("Best", .blue)
            : group.isIdenticalToBest(item) ? ("Identical", .green) : ("Similar", .orange)
        Text(text).fontWeight(.semibold).foregroundStyle(color)
    }
}

/// The checkbox, or why there is none.
private struct TrashTick: View {
    @EnvironmentObject var model: SimilarModel
    let group: SimilarReview.Group
    let item: SimilarReview.Item
    let title: String

    var body: some View {
        if item.file.inPhotosLibrary {
            note("Photos", "In a Photos library. Delete it in the Photos app: removing it here would damage the library")
        } else if model.review.isTicked(item) || model.review.canTick(item, in: group) {
            Toggle(title, isOn: Binding(
                get: { model.review.isTicked(item) },
                set: { model.setTicked($0, item, in: group) }))
                .toggleStyle(.checkbox)
                .help("Tick to move this file to the Trash")
                .accessibilityLabel("Trash \((item.file.path as NSString).lastPathComponent)")
        } else {
            note("Kept", "At least one copy in each group stays")
        }
    }

    private func note(_ text: String, _ help: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize().help(help)
    }
}

private extension View {
    @MainActor func fileMenu(_ file: MediaFile, _ model: SimilarModel) -> some View {
        contextMenu {
            Button("Open") { model.open(file) }
            Button("Show in Finder") { model.reveal(file) }
            Button("Copy Path") { model.copyPath(file) }
        }
    }
}

private extension MediaFile {
    var modified: Date { Date(timeIntervalSince1970: TimeInterval(modTime)) }
    /// Nil for formats macOS can't read.
    var dimensionsText: String? { width > 0 ? "\(width) × \(height)" : nil }
    /// Nil for a photo.
    var lengthText: String? {
        guard duration > 0 else { return nil }
        return Duration.seconds(duration).formatted(.time(pattern: duration >= 3600 ? .hourMinuteSecond : .minuteSecond))
    }
}

extension SimilarReview.Group {
    var extraText: String {
        let extra = extraBytes
        if extra == 0, items.dropFirst().contains(where: { $0.file.sharing != nil && !$0.file.inPhotosLibrary }) {
            return "copies share their data, deleting them frees no space"
        }
        return "\(Fmt.bytes(extra)) in extra copies"
    }
}

private struct Preview: View {
    let path: String
    /// Longest side in points.
    let side: CGFloat
    /// Crop wide pictures to fill the frame. Tall ones are always shown whole.
    let fillsWide: Bool
    @Environment(\.displayScale) private var scale
    @State private var image: NSImage?
    @State private var failed = false

    private static let small = cache(2000), large = cache(12)
    private static func cache(_ limit: Int) -> NSCache<NSString, NSImage> {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = limit
        return c
    }

    var body: some View {
        ZStack {
            if let image {
                let fills = fillsWide && image.size.width >= image.size.height
                Image(nsImage: image).resizable().interpolation(.high)
                    .aspectRatio(contentMode: fills ? .fill : .fit)
            } else if failed {
                // No preview: the icon Finder shows.
                Image(nsImage: NSWorkspace.shared.icon(forFile: path)).resizable().scaledToFit()
                    .frame(maxWidth: 128, maxHeight: 128).padding(fillsWide ? 4 : 0)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: path) {
            let cache = fillsWide ? Self.small : Self.large
            if let cached = cache.object(forKey: path as NSString) { image = cached; return }
            let request = QLThumbnailGenerator.Request(
                fileAt: URL(fileURLWithPath: path), size: CGSize(width: side, height: side),
                scale: scale, representationTypes: .thumbnail)
            do {
                let made = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).nsImage
                cache.setObject(made, forKey: path as NSString)
                image = made
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
