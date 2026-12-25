import Darwin
import Foundation

/// The groups being reviewed and which files are ticked for the Trash.
/// Never lets every file of a group be ticked.
public struct SimilarReview: Sendable {
    public struct Item: Identifiable, Sendable {
        public let file: MediaFile
        /// All exact files of a group are the same byte for byte.
        public let exact: Bool
        public var id: String { file.path }
    }

    public struct Group: Identifiable, Sendable {
        public let id: Int
        public let kind: MediaKind
        /// Best copy first.
        public fileprivate(set) var items: [Item]

        /// Same bytes as the first file, which is the one shown as best.
        public func isIdenticalToBest(_ item: Item) -> Bool { item.exact && items.first?.exact == true }
        /// Space that deleting everything but the best file frees.
        public var extraBytes: Int64 {
            DiskSharing.freedBytes(deleting: items.dropFirst().lazy.map(\.file).filter { !$0.inPhotosLibrary })
        }
    }

    private var groups: [Group]
    /// Paths of the ticked files, shown or not.
    private var ticked: Set<String> = []
    /// Show only groups of this kind. Everything here covers only shown groups,
    /// so nothing the user can't see is ever ticked or deleted.
    public var kind: MediaKind?

    public var shown: [Group] { kind == nil ? groups : groups.filter { $0.kind == kind } }
    public var isEmpty: Bool { groups.isEmpty }
    public var hasTicked: Bool { !ticked.isEmpty && tickedCount > 0 }
    public var tickedCount: Int { shown.reduce(0) { $0 + $1.items.count { ticked.contains($0.id) } } }

    public init(groups: [SimilarGroup] = []) {
        self.groups = groups.enumerated().map { id, g in
            Group(id: id, kind: g.kind, items: [Item(file: g.best, exact: true)]
                  + g.copies.map { Item(file: $0.file, exact: $0.identical) })
        }
    }

    /// Space that deleting the ticked files frees.
    public var tickedBytes: Int64 {
        DiskSharing.freedBytes(deleting: shown.lazy.flatMap(\.items).filter { ticked.contains($0.id) }.map(\.file))
    }

    public func isTicked(_ item: Item) -> Bool { ticked.contains(item.id) }

    /// False for Photos library files and for the last file left in a group.
    public func canTick(_ item: Item, in group: Group) -> Bool {
        if item.file.inPhotosLibrary { return false }
        return group.items.contains { $0.id != item.id && !ticked.contains($0.id) }
    }

    public mutating func setTicked(_ on: Bool, _ item: Item, in group: Group) {
        // The caller's group may be from before the last change.
        guard on else { ticked.remove(item.id); return }
        guard let current = groups.first(where: { $0.id == group.id }),
              current.items.contains(where: { $0.id == item.id }), canTick(item, in: current) else { return }
        ticked.insert(item.id)
    }

    public mutating func untickAll() { ticked.subtract(shown.flatMap { $0.items.map(\.id) }) }

    /// Also ticks every file of which a byte-for-byte identical one stays.
    public mutating func tickIdentical() {
        for g in shown {
            let exact = g.items.filter(\.exact)
            // Photos library files stay anyway, so prefer them as the one to keep.
            guard let keep = exact.first(where: \.file.inPhotosLibrary)
                    ?? exact.first(where: { !ticked.contains($0.id) }) else { continue }
            for item in exact where item.id != keep.id && !item.file.inPhotosLibrary { ticked.insert(item.id) }
        }
    }

    /// Also ticks every file that only looks like the best one. Skips groups
    /// where the best file, and all identical to it, are ticked themselves.
    public mutating func tickSimilar() {
        for g in shown {
            guard let best = g.items.first else { continue }
            let isBest = { (item: Item) in item.id == best.id || g.isIdenticalToBest(item) }
            guard g.items.contains(where: { isBest($0) && !ticked.contains($0.id) }) else { continue }
            for item in g.items where !isBest(item) && !item.file.inPhotosLibrary { ticked.insert(item.id) }
        }
    }

    /// Ticked files whose exact content would be lost, because no identical file stays.
    public var tickedWithoutIdentical: Int {
        shown.reduce(0) { sum, g in
            let exactStays = g.items.contains { $0.exact && !ticked.contains($0.id) }
            return sum + g.items.filter { ticked.contains($0.id) && !($0.exact && exactStays) }.count
        }
    }

    /// One job per group that has ticked files.
    public var trashJobs: [TrashJob] {
        shown.compactMap { g in
            let files = g.items.filter { ticked.contains($0.id) }.map(\.file)
            if files.isEmpty { return nil }
            return TrashJob(files: files, staying: g.items.filter { !ticked.contains($0.id) }.map(\.file))
        }
    }

    /// Drops all files in a folder that is gone.
    public mutating func remove(folder: String) {
        remove(Set(groups.flatMap { $0.items.map(\.id) }.filter { Paths.contains(folder, $0) }))
    }

    /// Drops files that are gone, and groups with nothing left to compare.
    public mutating func remove(_ paths: Set<String>) {
        ticked.subtract(paths)
        for i in groups.indices { groups[i].items.removeAll { paths.contains($0.id) } }
        groups.removeAll { $0.items.count < 2 }
        let left = Set(groups.flatMap { $0.items.map(\.id) })
        ticked.formIntersection(left)
    }
}

/// The ticked files of one group, and the files of that group that stay.
public struct TrashJob: Sendable {
    public let files: [MediaFile]
    public let staying: [MediaFile]

    /// Checks every file right before handing it to `trash`. Trashes nothing
    /// if none of the files meant to stay is still there unchanged.
    public func run(trash: (URL) throws -> Void) -> (trashed: [String], failures: [SkippedFile]) {
        guard staying.contains(where: { DeleteCheck.problem($0) == nil }) else {
            let reason = "The copy that should stay is gone or changed. Search again."
            return ([], files.map { SkippedFile(path: $0.path, reason: reason) })
        }
        var trashed: [String] = [], failures: [SkippedFile] = []
        for file in files {
            if let problem = DeleteCheck.problem(file) {
                failures.append(SkippedFile(path: file.path, reason: problem))
                continue
            }
            do {
                try trash(URL(fileURLWithPath: file.path))
                trashed.append(file.path)
            } catch {
                failures.append(SkippedFile(path: file.path, reason: error.localizedDescription))
            }
        }
        return (trashed, failures)
    }
}

extension DeleteCheck {
    /// Also makes sure the file's content is the one that was compared.
    public static func problem(_ file: MediaFile) -> String? {
        if let problem = problem(path: file.path, isDirectory: false) { return problem }
        var st = stat()
        guard lstat(file.path, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              st.st_size == file.bytes, st.st_mtimespec.tv_sec == file.modTime else {
            return "It changed since the search. Search again."
        }
        return nil
    }
}
