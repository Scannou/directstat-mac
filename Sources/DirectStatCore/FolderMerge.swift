import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Merges one folder into another without losing anything:
/// 1. `plan` looks at every file and changes nothing.
/// 2. `run` copies what the target doesn't have yet, never over another file,
///    and checks the copies.
/// 3. Only if all of that worked, the source folder goes to the Trash as a whole.
public final class FolderMerge: @unchecked Sendable {
    public struct Problem: Error, Equatable { public let reason: String }

    struct Stamp: Equatable, Sendable {
        let bytes: Int64, seconds: Int, nanoseconds: Int, inode: UInt64
        init?(_ path: String) {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            (bytes, seconds, nanoseconds, inode) = (st.st_size, st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_ino)
        }
    }

    struct Entry: Sendable {
        let source: String
        let stamp: Stamp
        /// Where it is copied to, or the same file that is there already.
        let target: String
        /// Set if it is there already.
        let existing: Stamp?
        let isRenamed: Bool
    }

    public struct Plan: Sendable {
        public let source: String
        public let target: String
        let entries: [Entry]
        /// Files the target doesn't have, and how many of them need another
        /// name because a different file has theirs.
        public var copied: Int { entries.count { $0.existing == nil } }
        public var renamed: Int { entries.count { $0.isRenamed } }
        public var copiedBytes: Int64 { entries.reduce(0) { $0 + ($1.existing == nil ? $1.stamp.bytes : 0) } }
        /// Files that are the same byte for byte in the target.
        public var alreadyThere: Int { entries.count { $0.existing != nil } }
    }

    public let source: String
    public let target: String
    private let cancelled = Atomic<Bool>(false)
    private let steps = Atomic<Int>(0)
    private let total = Atomic<Int>(0)

    public init(source: String, into target: String) {
        self.source = source
        self.target = target
    }

    public func cancel() { cancelled.store(true, ordering: .relaxed) }
    public var isCancelled: Bool { cancelled.load(ordering: .relaxed) }
    public var progress: (done: Int, total: Int) {
        (steps.load(ordering: .relaxed), total.load(ordering: .relaxed))
    }

    /// False for drives, home folders and the standard folders in them: macOS
    /// and apps expect those to exist.
    public static func canRemove(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let p = Paths.withoutDataVolume(path), parts = p.split(separator: "/")
        if parts.count < 2 || (parts[0] == "Volumes" && parts.count == 2) { return false }
        if parts[0] == "Users", parts.count == 2 { return false }
        let parent = (p as NSString).deletingLastPathComponent
        if parent == home || (parts[0] == "Users" && parts.count == 3) {
            return !["Applications", "Desktop", "Documents", "Downloads", "Library", "Movies", "Music",
                     "Pictures", "Public"].contains(String(parts.last!))
        }
        return !["System", "Library", "Applications", "bin", "sbin", "usr"].contains(String(parts[0]))
    }

    // MARK: Plan

    private struct Found { let relative: String; let path: String; let isLink: Bool; let stamp: Stamp }

    /// Every file below `root`, without Finder's own ".DS_Store".
    private func files(in root: String) throws -> [Found] {
        var out: [Found] = []
        var stack = [""]
        while let folder = stack.popLast() {
            if isCancelled { throw Problem(reason: "Stopped.") }
            let path = folder.isEmpty ? root : root + "/" + folder
            for name in try FileManager.default.contentsOfDirectory(atPath: path) where name != ".DS_Store" {
                let relative = folder.isEmpty ? name : folder + "/" + name, full = root + "/" + relative
                var st = stat()
                guard lstat(full, &st) == 0, let stamp = Stamp(full) else {
                    throw Problem(reason: "Can't read \(Paths.location(full)).")
                }
                if st.st_flags & UInt32(SF_DATALESS) != 0 {
                    throw Problem(reason: "\(Paths.location(full)) is only in iCloud. Download it in Finder first.")
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    // Mixing the insides of two apps or libraries would break both.
                    let isPackage = (try? URL(fileURLWithPath: full).resourceValues(forKeys: [.isPackageKey]))?.isPackage
                    if isPackage == true {
                        throw Problem(reason: "\(Paths.location(full)) is an app or a library. Move it in Finder first.")
                    }
                    stack.append(relative)
                case S_IFREG: out.append(Found(relative: relative, path: full, isLink: false, stamp: stamp))
                case S_IFLNK: out.append(Found(relative: relative, path: full, isLink: true, stamp: stamp))
                default: throw Problem(reason: "\(Paths.location(full)) isn't a normal file.")
                }
            }
        }
        return out.sorted { $0.relative < $1.relative }
    }

    /// Looks at both folders and reads files that may be the same. Changes nothing.
    public func plan() throws -> Plan {
        guard FolderMerge.canRemove(source) else { throw Problem(reason: "\(Paths.location(source)) can't be removed.") }
        guard let s = realpath(source, nil), let t = realpath(target, nil) else { throw Problem(reason: "One of the folders is gone. Search again.") }
        let (realSource, realTarget) = (String(cString: s), String(cString: t))
        free(s); free(t)
        guard realSource != realTarget, !Paths.contains(realSource, realTarget), !Paths.contains(realTarget, realSource)
        else { throw Problem(reason: "One of the folders is inside the other.") }

        let from = try files(in: source), to = try files(in: target)
        var bySize: [Int64: [Found]] = [:]
        for f in to where !f.isLink { bySize[f.stamp.bytes, default: []].append(f) }
        var digests: [String: Data] = [:]
        func digest(_ f: Found) throws -> Data {
            if let d = digests[f.path] { return d }
            let d = try contents(f.path)
            digests[f.path] = d
            return d
        }
        // File names on Mac disks usually ignore case.
        var taken = Set(to.map { $0.relative.lowercased() })
        let atPath = Dictionary(to.map { ($0.relative.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        // A link in the target would lead the copies out of it.
        let links = Set(to.filter(\.isLink).map { $0.relative.lowercased() })
        for f in from {
            var folder = (f.relative as NSString).deletingLastPathComponent
            while !folder.isEmpty {
                if links.contains(folder.lowercased()) {
                    throw Problem(reason: "\(Paths.location(target + "/" + folder)) is a link to another place. Merge these folders in Finder.")
                }
                folder = (folder as NSString).deletingLastPathComponent
            }
        }
        steps.store(0, ordering: .relaxed)
        total.store(from.count, ordering: .relaxed)

        var entries: [Entry] = []
        for f in from {
            if isCancelled { throw Problem(reason: "Stopped.") }
            defer { steps.add(1, ordering: .relaxed) }
            var same: Found?
            if f.isLink {
                if let t = atPath[f.relative.lowercased()], t.isLink, link(t.path) == link(f.path) { same = t }
            } else {
                // A photo counts as there under any name. Other files only under
                // their own: two settings files can be the same by chance.
                let candidates = (bySize[f.stamp.bytes] ?? []).filter {
                    FolderMerge.isMedia(f.relative) && f.stamp.bytes > 0 || $0.relative.lowercased() == f.relative.lowercased()
                }
                for c in candidates where try digest(c) == digest(f) { same = c; break }
            }
            if let same {
                entries.append(Entry(source: f.path, stamp: f.stamp, target: same.path, existing: same.stamp, isRenamed: false))
                continue
            }
            let free = freeName(f.relative, taken: taken)
            taken.insert(free.lowercased())
            entries.append(Entry(source: f.path, stamp: f.stamp, target: target + "/" + free,
                                 existing: nil, isRenamed: free != f.relative))
        }
        let plan = Plan(source: source, target: target, entries: entries)
        let space = try? URL(fileURLWithPath: target).resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space, plan.copiedBytes > Int64(space) {
            throw Problem(reason: "There isn't enough free space on the disk of \(Paths.location(target)).")
        }
        return plan
    }

    /// "a/photo.jpg" -> "a/photo 2.jpg" if the first is taken, also by a folder.
    private func freeName(_ relative: String, taken: Set<String>) -> String {
        func isFree(_ r: String) -> Bool {
            var st = stat()
            return !taken.contains(r.lowercased()) && lstat(target + "/" + r, &st) != 0
        }
        if isFree(relative) { return relative }
        let ext = (relative as NSString).pathExtension, base = (relative as NSString).deletingPathExtension
        var n = 2
        while true {
            let r = "\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")
            if isFree(r) { return r }
            n += 1
        }
    }

    private static func isMedia(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return SimilarFinder.photoExtensions.contains(ext) || SimilarFinder.videoExtensions.contains(ext)
            || SimilarFinder.unsupportedVideoExtensions.contains(ext)
    }

    private func link(_ path: String) -> String? { try? FileManager.default.destinationOfSymbolicLink(atPath: path) }

    /// SHA-256 of a file.
    private func contents(_ path: String) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Problem(reason: "Can't read \(Paths.location(path)): \(String(cString: strerror(errno))).") }
        defer { close(fd) }
        let size = 4 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        while true {
            if isCancelled { throw Problem(reason: "Stopped.") }
            let n = read(fd, buffer, size)
            if n < 0 {
                if errno == EINTR { continue }
                throw Problem(reason: "Can't read \(Paths.location(path)): \(String(cString: strerror(errno))).")
            }
            if n == 0 { return Data(hash.finalize()) }
            hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
        }
    }

    // MARK: Run

    /// Throws if anything goes wrong or it is cancelled. The source folder is
    /// complete then; files copied by that time stay in the target.
    public func run(_ plan: Plan, trash: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let missing = plan.entries.filter { $0.existing == nil }
        steps.store(0, ordering: .relaxed)
        total.store(missing.count, ordering: .relaxed)
        for e in missing {
            if isCancelled { throw Problem(reason: "Stopped.") }
            guard Stamp(e.source) == e.stamp else { throw changed(e.source) }
            let folder = (e.target as NSString).deletingLastPathComponent
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            // The plan made sure of this; a folder may have been replaced since.
            guard DeleteCheck.problem(path: folder, isDirectory: true) == nil else { throw changed(folder) }
            // Fails if something is there by now. Keeps dates and tags.
            try fm.copyItem(atPath: e.source, toPath: e.target)
            guard try isSame(e) else {
                // Our own copy from a moment ago, and not a good one.
                try? fm.removeItem(atPath: e.target)
                throw Problem(reason: "The copy of \(Paths.location(e.source)) didn't match the original.")
            }
            steps.add(1, ordering: .relaxed)
        }
        // Right before the folder goes: nothing in it may be new or changed, and
        // everything must still be in the target.
        let now = try files(in: plan.source)
        guard now.count == plan.entries.count else { throw changed(plan.source) }
        for e in plan.entries {
            guard Stamp(e.source) == e.stamp else { throw changed(e.source) }
            guard let there = Stamp(e.target), there.bytes == e.stamp.bytes, e.existing == nil || there == e.existing
            else { throw changed(e.target) }
        }
        if isCancelled { throw Problem(reason: "Stopped.") }
        try trash(URL(fileURLWithPath: plan.source))
    }

    private func changed(_ path: String) -> Problem {
        Problem(reason: "\(Paths.location(path)) changed in the meantime. Search again.")
    }

    private func isSame(_ e: Entry) throws -> Bool {
        if let l = link(e.source) { return link(e.target) == l }
        // On the same disk macOS usually doesn't copy the data, only refers to it.
        if let a = DiskSharing(path: e.source), let b = DiskSharing(path: e.target), a.clone == b.clone { return true }
        return try contents(e.source) == contents(e.target)
    }
}
