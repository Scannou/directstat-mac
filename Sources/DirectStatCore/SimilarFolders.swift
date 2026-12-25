import Foundation

/// Two folders that hold mostly the same photos and videos, subfolders included.
public struct SimilarFolders: Sendable, Equatable, Identifiable {
    public struct Side: Sendable, Equatable {
        public let path: String
        /// Photos and videos in it, and their size on disk.
        public let count: Int
        public let bytes: Int64
        /// How many of them have a match in the other folder.
        public let shared: Int
    }

    /// The one with more files comes first.
    public let first: Side
    public let second: Side
    public var id: String { first.path + "\n" + second.path }

    /// Fewer common files are a coincidence rather than a copied folder.
    static let minShared = 3
    /// Part of the smaller folder that must be in the other one.
    static let minPart = 0.5

    /// Compares only what a search has already matched, so it costs almost nothing.
    /// Never looks above `roots`, the searched folders.
    static func find(in groups: [SimilarGroup], among files: [MediaFile], roots: [String]) -> [SimilarFolders] {
        func parent(_ p: String) -> String { (p as NSString).deletingLastPathComponent }
        func name(_ p: String) -> String { (p as NSString).lastPathComponent.lowercased() }
        let roots = Set(roots)

        // Everything in a folder, subfolders included.
        var direct: [String: (count: Int, bytes: Int64)] = [:]
        for f in files where !f.inPhotosLibrary {
            let t = direct[parent(f.path)] ?? (0, 0)
            direct[parent(f.path)] = (t.count + 1, t.bytes + f.allocated)
        }
        var totals: [String: (count: Int, bytes: Int64)] = [:]
        for (folder, t) in direct {
            var p = folder
            while true {
                let sum = totals[p] ?? (0, 0)
                totals[p] = (sum.count + t.count, sum.bytes + t.bytes)
                if roots.contains(p) || p.count <= 1 { break }
                p = parent(p)
            }
        }

        struct Pair: Hashable { let a: String, b: String }
        var shared: [Pair: (a: Set<String>, b: Set<String>)] = [:]
        /// The pairs one level further in.
        var inner: [Pair: Set<Pair>] = [:]
        for g in groups {
            let files = ([g.best] + g.copies.map(\.file)).filter { !$0.inPhotosLibrary }.map(\.path)
            // A burst with hundreds of files says little and would take long.
            guard files.count <= 40 else { continue }
            for (i, x) in files.enumerated() {
                for y in files.dropFirst(i + 1) {
                    var (fx, fy) = parent(x) < parent(y) ? (x, y) : (y, x)
                    var (a, b) = (parent(fx), parent(fy))
                    if a > b { swap(&a, &b); swap(&fx, &fy) }
                    // Up through folders with the same names: if every trip was
                    // copied, suggest the folder with all trips.
                    var last: Pair?
                    while a != b, !Paths.contains(a, b), !Paths.contains(b, a),
                          FolderMerge.canRemove(a) || FolderMerge.canRemove(b) {
                        let key = a < b ? Pair(a: a, b: b) : Pair(a: b, b: a)
                        shared[key, default: ([], [])].a.insert(a < b ? fx : fy)
                        shared[key, default: ([], [])].b.insert(a < b ? fy : fx)
                        if let last { inner[key, default: []].insert(last) }
                        last = key
                        guard name(a) == name(b), !roots.contains(a), !roots.contains(b) else { break }
                        (a, b) = (parent(a), parent(b))
                    }
                }
            }
        }

        var found: [SimilarFolders] = []
        // Outer folders first, so the ones inside them aren't listed again.
        for (pair, files) in shared.sorted(by: { ($0.key.a.count + $0.key.b.count, $0.key.a, $0.key.b) < ($1.key.a.count + $1.key.b.count, $1.key.a, $1.key.b) }) {
            guard let ta = totals[pair.a], let tb = totals[pair.b],
                  min(files.a.count, files.b.count) >= minShared,
                  max(Double(files.a.count) / Double(ta.count), Double(files.b.count) / Double(tb.count)) >= minPart
            else { continue }
            let covered = found.contains { f in
                let (p, q) = (f.first.path, f.second.path)
                func within(_ x: String, _ outer: String) -> Bool { x == outer || Paths.contains(outer, x) }
                return (within(pair.a, p) && within(pair.b, q)) || (within(pair.a, q) && within(pair.b, p))
            }
            if covered { continue }
            // Nothing more in common than in a pair inside it: suggest that one.
            if inner[pair]?.contains(where: { shared[$0]?.a.count == files.a.count && shared[$0]?.b.count == files.b.count }) == true { continue }
            let a = Side(path: pair.a, count: ta.count, bytes: ta.bytes, shared: files.a.count)
            let b = Side(path: pair.b, count: tb.count, bytes: tb.bytes, shared: files.b.count)
            found.append(b.count > a.count ? SimilarFolders(first: b, second: a) : SimilarFolders(first: a, second: b))
        }
        return found.sorted { ($0.second.shared, $1.id) > ($1.second.shared, $0.id) }
    }
}

extension Paths {
    /// True if `path` is somewhere inside `folder`.
    public static func contains(_ folder: String, _ path: String) -> Bool {
        path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }
}
