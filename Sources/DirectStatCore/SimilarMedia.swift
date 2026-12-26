import AVFoundation
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Synchronization
import Vision

/// One photo or video on disk, with what is needed to compare it to others.
public struct MediaFile: Sendable {
    public let path: String
    /// Length of the file.
    public let bytes: Int64
    /// Bytes actually allocated on disk.
    public let allocated: Int64
    public let modTime: Int
    /// Part of a Photos library. Deleting it directly would damage the library.
    public let inPhotosLibrary: Bool
    /// Size in pixels as displayed (rotation applied).
    public var width: Int
    public var height: Int
    /// Length in seconds; 0 for a photo.
    public var duration: Double
    /// One perceptual hash for a photo, one per sampled frame for a video.
    /// Nil for an almost blank frame.
    public var hashes: [UInt64?]
    /// Only looked up for files that end up in a group.
    public var sharing: DiskSharing?

    public init(path: String, bytes: Int64 = 0, allocated: Int64 = 0, modTime: Int = 0,
                inPhotosLibrary: Bool = false, width: Int = 0, height: Int = 0,
                duration: Double = 0, hashes: [UInt64?] = []) {
        self.path = path
        self.bytes = bytes
        self.allocated = allocated
        self.modTime = modTime
        self.inPhotosLibrary = inPhotosLibrary
        self.width = width
        self.height = height
        self.duration = duration
        self.hashes = hashes
    }

    /// Best copy first: most pixels, then largest file, then oldest.
    static func byQuality(_ a: MediaFile, _ b: MediaFile) -> Bool {
        let pa = a.width * a.height, pb = b.width * b.height
        if pa != pb { return pa > pb }
        if a.bytes != b.bytes { return a.bytes > b.bytes }
        if a.modTime != b.modTime { return a.modTime < b.modTime }
        return a.path < b.path
    }

    /// Same proportions within 3%, so cropped versions don't count as copies.
    func hasSameShape(as other: MediaFile) -> Bool {
        let a = Double(width) * Double(other.height), b = Double(height) * Double(other.width)
        return max(a, b) <= min(a, b) * 1.03
    }

    /// Converting a video can add or drop a few frames at the end. Sampled
    /// frames shift with the length, so the tolerance has to stay small.
    func hasSameDuration(as other: MediaFile) -> Bool {
        abs(duration - other.duration) <= 0.5 + 0.0005 * max(duration, other.duration)
    }

    /// Hash bits that differ, averaged over all frames. Nil if the two have
    /// another shape or length, or too few frames in common to tell.
    func distance(to other: MediaFile) -> Double? {
        guard hashes.count == other.hashes.count, hasSameDuration(as: other), hasSameShape(as: other)
        else { return nil }
        var bits = 0, both = 0, either = 0
        for i in hashes.indices {
            let a = hashes[i], b = other.hashes[i]
            if a != nil || b != nil { either += 1 }
            if let a, let b { both += 1; bits += PerceptualHash.distance(a, b) }
        }
        // Blank in only one of them is a mismatch: tolerate a few, not most.
        guard both >= min(3, hashes.count), both * 2 >= either else { return nil }
        return Double(bits) / Double(both)
    }
}

/// A 63-bit fingerprint of what a picture looks like. Resizing or recompressing
/// a picture flips only a few bits, so copies have a small Hamming distance.
public enum PerceptualHash {
    static let side = 32

    private static let cosines: [[Float]] = (0..<8).map { u in
        (0..<side).map { x in
            Float(cos(Double.pi * Double(2 * x + 1) * Double(u) / Double(2 * side)))
        }
    }

    /// `luma` is a 32x32 grayscale picture, row by row. Returns nil for an
    /// almost blank picture: its hash would be noise and match other blank ones.
    public static func hash(luma: [Float]) -> UInt64? {
        precondition(luma.count == side * side)
        let mean = luma.reduce(0, +) / Float(luma.count)
        let variance = luma.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(luma.count)
        guard variance >= 9 else { return nil }

        // Lowest 8x8 frequencies of the 2D cosine transform.
        var rows = [Float](repeating: 0, count: side * 8)
        for y in 0..<side {
            for u in 0..<8 {
                var sum: Float = 0
                for x in 0..<side { sum += luma[y * side + x] * cosines[u][x] }
                rows[y * 8 + u] = sum
            }
        }
        var freq = [Float](repeating: 0, count: 64)
        for v in 0..<8 {
            for u in 0..<8 {
                var sum: Float = 0
                for y in 0..<side { sum += rows[y * 8 + u] * cosines[v][y] }
                freq[v * 8 + u] = sum
            }
        }
        // Entry 0 is the overall brightness, which says nothing about content.
        let median = freq[1...].sorted()[31]
        var h: UInt64 = 0
        for i in 1..<64 where freq[i] > median { h |= 1 << UInt64(i) }
        return h
    }

    public static func hash(_ image: CGImage) -> UInt64? {
        // Draw at 4x the final size and average, which avoids aliasing.
        let scale = 4, big = side * scale
        var pixels = [UInt8](repeating: 255, count: big * big)
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let gray = CGColorSpace(name: CGColorSpace.genericGrayGamma2_2),
                  let ctx = CGContext(data: raw.baseAddress, width: big, height: big, bitsPerComponent: 8,
                                      bytesPerRow: big, space: gray,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: big, height: big))
            return true
        }
        guard drawn else { return nil }
        var luma = [Float](repeating: 0, count: side * side)
        for y in 0..<big {
            for x in 0..<big {
                luma[(y / scale) * side + x / scale] += Float(pixels[y * big + x])
            }
        }
        for i in luma.indices { luma[i] /= Float(scale * scale) }
        return hash(luma: luma)
    }

    public static func distance(_ a: UInt64, _ b: UInt64) -> Int { (a ^ b).nonzeroBitCount }
}

/// `others` are all files that aren't photos or videos.
public enum MediaKind: Sendable { case photos, videos, others }

public struct SimilarOptions: Sendable {
    /// What to look for. Photos are only compared to photos, videos to videos.
    public var kinds: [MediaKind] = [.photos]
    /// Find only byte-for-byte copies. Much cheaper: pictures aren't decoded, and
    /// a file is opened only if another one has the same size.
    public var identicalOnly = false
    /// Most hash bits that may differ (for videos, the average per frame).
    public var maxHashDistance = 8
    /// Largest Vision feature distance that still counts as the same picture.
    public var maxVisionDistance: Float = 0.35
    /// Confirm hash matches with Vision. Photos only: ten matching frames and
    /// a matching length are already strong evidence for a video.
    public var useVision = true
    /// Ignore files whose shorter side is below this (icons, thumbnails).
    /// Nil picks a default: old phone videos are smaller than any real photo.
    public var minSide: Int?
    /// Files read at once. Nil picks a default: videos share few hardware decoders.
    public var threads: Int?
    public init() {}

    /// Other files can only be the same or not.
    var comparesContents: Bool { identicalOnly || anyFile }
    var anyFile: Bool { kinds.contains(.others) }

    func effectiveMinSide(_ kind: MediaKind) -> Int { minSide ?? (anyFile ? 0 : kind == .photos ? 200 : 100) }
    func effectiveThreads(_ kind: MediaKind) -> Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return max(1, threads ?? (kind == .photos ? cores : min(cores, 4)))
    }
}

/// A lower-ranked copy of the best file in its group.
public struct SimilarCopy: Sendable {
    public internal(set) var file: MediaFile
    /// Byte-for-byte the same file as the best one.
    public let identical: Bool
    /// See `SimilarOptions.maxHashDistance`.
    public let hashDistance: Double
    /// Nil if Vision wasn't used.
    public let visionDistance: Float?
}

public struct SimilarGroup: Sendable {
    public internal(set) var best: MediaFile
    public internal(set) var copies: [SimilarCopy]
    public var kind = MediaKind.photos
    /// Space that deleting the copies frees, without those that belong to a Photos library.
    public var reclaimable: Int64 {
        DiskSharing.freedBytes(deleting: copies.lazy.map(\.file).filter { !$0.inPhotosLibrary })
    }
}

/// A file that could not be compared, and why.
public struct SkippedFile: Sendable {
    public let path: String
    public let reason: String
}

public struct SimilarReport: Sendable {
    /// Most reclaimable space first.
    public var groups: [SimilarGroup] = []
    public var compared = 0
    public var candidates = 0
    /// Ended early by `SimilarFinder.stop`: more matches may exist.
    public var stopped = false
    /// Files left out because of that.
    public var notCompared = 0

    public var notDownloaded = 0
    public var tooSmall = 0
    public var blank = 0
    public var unreadable: [SkippedFile] = []
    /// Videos in a format macOS can't decode.
    public var unsupported: [SkippedFile] = []
    public var unreadableFolders = 0
    public var visionFailures = 0
    /// Folders that hold mostly the same files.
    public var folders: [SimilarFolders] = []

    public var scanTime: TimeInterval = 0
    public var hashTime: TimeInterval = 0
    public var compareTime: TimeInterval = 0
    public var confirmTime: TimeInterval = 0

    public init() {}
}

public struct SimilarProgress: Sendable {
    public var stage = SimilarFinder.Stage.scanning
    /// Steps of the current stage. `total` is 0 while listing files.
    public var done = 0
    public var total = 0
    /// Photos and videos read since the start, and how many there are to read.
    public var itemsRead = 0
    public var itemsTotal = 0
    /// Of the whole search, 0...1. An estimate. Nil while listing files.
    public var fraction: Double?
    /// `stop` was called: the files read so far are being compared.
    public var isStopping = false
    public var currentPath = ""
    public init() {}
}

/// Finds photos or videos that look the same. Only reads files, never changes them.
public final class SimilarFinder: @unchecked Sendable {
    public enum Stage: String, Sendable {
        case scanning = "Listing files", hashing = "Reading files"
        case comparing = "Comparing", confirming = "Confirming matches"
    }

    static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw",
    ]
    static let photoExtensions: Set<String> = rawExtensions.union([
        "jpg", "jpeg", "jpe", "heic", "heif", "hif", "png", "tif", "tiff", "webp", "avif", "bmp", "jp2",
    ])
    /// Without "ts", which is far more often TypeScript than video.
    static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "qt", "3gp", "3g2", "avi", "mpg", "mpeg", "mts", "m2ts",
    ]
    static let unsupportedVideoExtensions: Set<String> = [
        "mkv", "webm", "wmv", "flv", "ogv", "rm", "rmvb", "divx", "vob",
    ]
    /// Frames compared per video.
    static let frameCount = 10

    private let options: SimilarOptions
    private let done = Atomic<Int>(0)
    private let itemsRead = Atomic<Int>(0)
    private let currentPath = Mutex<String>("")
    private let cancelled = Atomic<Bool>(false)
    private let scanner = Mutex<DiskScanner?>(nil)
    private let readingStopped = Atomic<Bool>(false)
    private let confirmingStopped = Atomic<Bool>(false)
    private let bytesRead = Atomic<Int>(0)

    private struct Step {
        var stage = Stage.scanning
        var total = 0
        /// Measures the step instead of `total` if it is set.
        var totalBytes = 0
        /// The part of the whole search this step covers.
        var part = 0.0...0.0
        var itemsTotal = 0
    }
    private let step = Mutex(Step())

    public init(options: SimilarOptions = SimilarOptions()) { self.options = options }

    public var progress: SimilarProgress {
        var p = SimilarProgress()
        let s = step.withLock { $0 }
        (p.stage, p.total, p.itemsTotal) = (s.stage, s.total, s.itemsTotal)
        p.done = done.load(ordering: .relaxed)
        p.isStopping = isStopped
        if s.stage != .scanning {
            let inStep = s.totalBytes > 0 ? Double(bytesRead.load(ordering: .relaxed)) / Double(s.totalBytes)
                : s.total > 0 ? Double(p.done) / Double(s.total) : 0
            p.fraction = s.part.lowerBound + min(inStep, 1) * (s.part.upperBound - s.part.lowerBound)
        }
        p.itemsRead = itemsRead.load(ordering: .relaxed)
        p.currentPath = p.stage == .scanning ? scanner.withLock { $0?.progress.currentPath ?? "" }
                                             : currentPath.withLock { $0 }
        return p
    }

    /// `from` and `to` say which part of `part` the step covers.
    private func begin(_ s: Stage, total: Int, bytes: Int64 = 0, of part: ClosedRange<Double>,
                       from: Double = 0, to: Double = 1) {
        let size = part.upperBound - part.lowerBound
        step.withLock {
            done.store(0, ordering: .relaxed)
            bytesRead.store(0, ordering: .relaxed)
            $0.stage = s
            $0.total = total
            $0.totalBytes = Int(bytes)
            $0.part = (part.lowerBound + from * size)...(part.lowerBound + to * size)
        }
    }

    /// Ends the search early but keeps what it found: `run` compares the files
    /// read so far and returns their groups. Called again while it confirms
    /// matches, it leaves out the ones not confirmed yet.
    public func stop() {
        // An identical-only search has nothing left to do with half-read files.
        if step.withLock({ $0.stage }) == .confirming { confirmingStopped.store(true, ordering: .relaxed) }
        readingStopped.store(true, ordering: .relaxed)
    }

    private var isStopped: Bool { readingStopped.load(ordering: .relaxed) }
    private var isConfirmingStopped: Bool { confirmingStopped.load(ordering: .relaxed) }

    /// `run` returns nil soon after: files being read at that moment are finished first.
    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        scanner.withLock { $0?.cancel() }
    }

    private var isCancelled: Bool { cancelled.load(ordering: .relaxed) }

    /// Blocks until finished. Returns nil if cancelled.
    public func run(folders: [String]) -> SimilarReport? {
        var report = SimilarReport()

        let start = Date()
        begin(.scanning, total: 0, of: 0...0)
        var found: [MediaKind: [MediaFile]] = [:]
        var seen: Set<FileKey> = []
        for folder in folders {
            let s = DiskScanner(path: folder)
            scanner.withLock { $0 = s }
            // Checked after storing it, so a cancel can't slip in between.
            guard !isCancelled, let result = s.run() else { return nil }
            report.unreadableFolders += result.unreadableCount
            collect(result, into: &found, seen: &seen, report: &report)
        }
        report.scanTime = Date().timeIntervalSince(start)

        // How long each kind takes compared to the others, for the progress.
        var costs: [Double] = [], items = 0
        for kind in options.kinds {
            var files = found[kind] ?? []
            if options.comparesContents {
                files = SimilarFinder.sameSize(files).flatMap { $0 }
                costs.append(files.reduce(0) { $0 + SimilarFinder.sampleCost + Double($1.bytes) })
            } else {
                // Measured: a video takes about as long as 35 photos.
                costs.append(Double(files.count) * (kind == .photos ? 1 : 35))
            }
            items += files.count
        }
        step.withLock { $0.itemsTotal = items }
        let allCosts = max(costs.reduce(0, +), 1)
        var before = 0.0
        for (kind, cost) in zip(options.kinds, costs) {
            let files = found[kind] ?? []
            let part = (before / allCosts)...((before + cost) / allCosts)
            before += cost
            if isStopped {
                report.notCompared += files.count
            } else if options.comparesContents {
                findIdentical(files, kind: kind, part: part, report: &report)
            } else {
                compare(files, kind: kind, part: part, report: &report)
            }
            if isCancelled { return nil }
        }
        report.stopped = isStopped
        for i in report.groups.indices {
            report.groups[i].best.sharing = DiskSharing(path: report.groups[i].best.path)
            for j in report.groups[i].copies.indices {
                report.groups[i].copies[j].file.sharing = DiskSharing(path: report.groups[i].copies[j].file.path)
            }
        }
        // Not in the comparison, which would count it again and again.
        let sizes = report.groups.map(\.reclaimable)
        report.groups = report.groups.indices.sorted {
            sizes[$0] != sizes[$1] ? sizes[$0] > sizes[$1] : report.groups[$0].best.path < report.groups[$1].best.path
        }.map { report.groups[$0] }
        report.folders = SimilarFolders.find(in: report.groups, among: found.values.flatMap { $0 },
                                             roots: folders.map { DiskScanner.resolveRoot($0).path })
        return report
    }

    /// Finds the groups among files of one kind and adds them to the report.
    private func compare(_ found: [MediaFile], kind: MediaKind, part: ClosedRange<Double>, report: inout SimilarReport) {
        var start = Date()
        // By name: copies often have similar names, so they are read around the
        // same time, and a search that is stopped early still finds them.
        let ordered = found.map { (name: ($0.path as NSString).lastPathComponent.lowercased(), file: $0) }
            .sorted { $0.name < $1.name }.map(\.file)
        begin(.hashing, total: ordered.count, of: part, to: 0.85)
        let photos = readHashes(ordered, kind: kind, report: &report)
        if isCancelled { return }
        report.compared += photos.count
        report.hashTime += Date().timeIntervalSince(start)

        start = Date()
        begin(.comparing, total: photos.count, of: part, from: 0.85, to: 0.86)
        let candidates = filesWithMatch(photos, kind: kind)
        if isCancelled { return }
        report.candidates += candidates.count
        report.compareTime += Date().timeIntervalSince(start)

        start = Date()
        let useVision = options.useVision && kind == .photos
        let split = useVision ? 0.97 : 0.86
        begin(.confirming, total: candidates.count, of: part, from: 0.86, to: split)
        let prints = useVision ? featurePrints(candidates) : [:]
        if isCancelled { return }
        if useVision, !isConfirmingStopped { report.visionFailures = candidates.count - prints.count }
        begin(.confirming, total: candidates.count, of: part, from: split)
        let limit = options.maxVisionDistance
        report.groups += SimilarFinder.group(candidates, kind: kind, maxHashDistance: Double(options.maxHashDistance)) { [self] a, b in
            if isCancelled { return Verdict(accepted: false) }
            done.store(a, ordering: .relaxed)
            let pa = candidates[a], pb = candidates[b]
            if pa.bytes == pb.bytes, self.haveSameContents(pa.path, pb.path) {
                return Verdict(accepted: true, identical: true)
            }
            guard useVision else { return Verdict(accepted: true) }
            var distance: Float = 0
            guard let fa = prints[a], let fb = prints[b],
                  (try? fa.computeDistance(&distance, to: fb)) != nil else { return Verdict(accepted: false) }
            return Verdict(accepted: distance <= limit, visionDistance: distance)
        }
        report.confirmTime += Date().timeIntervalSince(start)
    }

    /// Byte-for-byte comparison that a cancel can interrupt: videos are large.
    private func haveSameContents(_ a: String, _ b: String) -> Bool {
        let fa = Darwin.open(a, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fa >= 0 else { return false }
        defer { close(fa) }
        let fb = Darwin.open(b, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fb >= 0 else { return false }
        defer { close(fb) }
        let size = 4 << 20
        let ba = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        let bb = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { ba.deallocate(); bb.deallocate() }
        /// Bytes read, less than `size` only at the end. Nil on an error.
        func fill(_ fd: Int32, _ buffer: UnsafeMutableRawPointer) -> Int? {
            var n = 0
            while n < size {
                let r = read(fd, buffer + n, size - n)
                if r < 0 { if errno == EINTR { continue }; return nil }
                if r == 0 { break }
                n += r
            }
            return n
        }
        while !isCancelled, !isConfirmingStopped {
            guard let na = fill(fa, ba), let nb = fill(fb, bb), na == nb, memcmp(ba, bb, na) == 0 else { return false }
            if na < size { return true }
        }
        return false
    }

    // MARK: - Identical files

    /// Read from each end of a file before reading all of it.
    static let sampleSize = 64 << 10
    /// Time to open a file and read its ends, as bytes read in that time.
    private static let sampleCost = 2_000_000.0

    private struct ContentKey: Hashable { let bytes: Int64; let digest: Data }

    /// Files that share a key with at least one other file.
    private static func sets<K: Hashable>(_ files: [MediaFile], sharing key: (MediaFile) -> K) -> [[MediaFile]] {
        Dictionary(grouping: files, by: key).values.filter { $0.count > 1 }
    }

    /// Only these can be the same. Largest files first.
    private static func sameSize(_ files: [MediaFile]) -> [[MediaFile]] {
        sets(files.filter { $0.bytes > 0 }) { $0.bytes }.sorted { $0[0].bytes > $1[0].bytes }
    }

    /// Like `compare`, but only for files with the same contents.
    private func findIdentical(_ found: [MediaFile], kind: MediaKind, part: ClosedRange<Double>, report: inout SimilarReport) {
        report.compared += found.count
        var start = Date()
        let sameSize = SimilarFinder.sameSize(found).flatMap { $0 }
        let samples = Double(sameSize.count) * SimilarFinder.sampleCost
        let split = samples / max(samples + sameSize.reduce(0) { $0 + Double($1.bytes) }, 1)
        begin(.hashing, total: sameSize.count, of: part, to: split)
        // Uncompressed pictures often have the same size. Both ends tell them
        // apart without reading them whole.
        let sampled = setsWithSameContents(sameSize, wholeFile: false, kind: kind, report: &report)
        if isCancelled { return }
        report.candidates += sampled.reduce(0) { $0 + $1.count }
        report.hashTime += Date().timeIntervalSince(start)

        start = Date()
        let isDone = { (set: [MediaFile]) in set[0].bytes <= Int64(2 * SimilarFinder.sampleSize) }
        // One set after the other, so a search that is stopped has whole sets.
        let large = sampled.filter { !isDone($0) }.sorted { $0[0].bytes > $1[0].bytes }.flatMap { $0 }
        begin(.confirming, total: large.count, bytes: large.reduce(0) { $0 + $1.bytes }, of: part, from: split)
        let sets = sampled.filter(isDone)
            + setsWithSameContents(large, wholeFile: true, kind: kind, report: &report)
        if isCancelled { return }
        // The files of a set are the same, so measuring one is enough.
        let measured = parallelMap(sets.count, threads: options.effectiveThreads(kind)) { [self] i in
            measure(sets[i][0], kind: kind)
        }.compactMap { $0 }
        if isCancelled { return }
        for (set, size) in zip(sets, measured) {
            // Without a size it is damaged or in an unknown format: still a copy.
            if size.width > 0, min(size.width, size.height) < options.effectiveMinSide(kind) {
                report.tooSmall += set.count
                continue
            }
            let files = set.map { file in
                var f = file
                (f.width, f.height, f.duration) = (size.width, size.height, size.duration)
                return f
            }.sorted(by: MediaFile.byQuality)
            report.groups.append(SimilarGroup(best: files[0], copies: files.dropFirst().map {
                SimilarCopy(file: $0, identical: true, hashDistance: 0, visionDistance: nil)
            }, kind: kind))
        }
        report.confirmTime += Date().timeIntervalSince(start)
    }

    private func setsWithSameContents(_ files: [MediaFile], wholeFile: Bool, kind: MediaKind,
                                      report: inout SimilarReport) -> [[MediaFile]] {
        let digests = parallelMap(files.count, threads: options.effectiveThreads(kind),
                                  until: { [self] in isStopped }) { [self] i -> Result<Data, POSIXError>? in
            currentPath.withLock { $0 = files[i].path }
            defer { if !wholeFile { itemsRead.add(1, ordering: .relaxed) } }
            let result = digest(files[i], wholeFile: wholeFile)
            // Incomplete if the search was stopped meanwhile.
            return isStopped ? nil : result
        }.map { $0 ?? nil }
        if isCancelled { return [] }
        var keys: [String: ContentKey] = [:]
        for (file, result) in zip(files, digests) {
            switch result {
            case nil: report.notCompared += 1
            case .success(let d): keys[file.path] = ContentKey(bytes: file.bytes, digest: d)
            case .failure(let e):
                report.unreadable.append(SkippedFile(path: file.path, reason: String(cString: strerror(e.code.rawValue))))
            }
        }
        return SimilarFinder.sets(files.filter { keys[$0.path] != nil }) { keys[$0.path]! }
    }

    /// SHA-256 of the whole file, or of its first and last `sampleSize` bytes.
    /// After a cancel or stop the result is incomplete and must not be used.
    private func digest(_ file: MediaFile, wholeFile: Bool) -> Result<Data, POSIXError> {
        func failure() -> Result<Data, POSIXError> { .failure(POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)) }
        let fd = Darwin.open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return failure() }
        defer { close(fd) }
        let sample = Int64(SimilarFinder.sampleSize)
        let ranges = wholeFile || file.bytes <= 2 * sample
            ? [0..<file.bytes] : [0..<sample, (file.bytes - sample)..<file.bytes]
        let size = wholeFile ? 4 << 20 : 2 * SimilarFinder.sampleSize
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        for range in ranges {
            var at = range.lowerBound
            while at < range.upperBound, !isCancelled, !isStopped {
                let n = pread(fd, buffer, min(size, Int(range.upperBound - at)), at)
                if n < 0 { if errno == EINTR { continue }; return failure() }
                // Shorter than when it was listed: it is being changed.
                if n == 0 { return .failure(POSIXError(.EIO)) }
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
                bytesRead.add(n, ordering: .relaxed)
                at += Int64(n)
            }
        }
        return .success(Data(hash.finalize()))
    }

    /// The file with its size in pixels and length, left at 0 if unknown.
    private func measure(_ file: MediaFile, kind: MediaKind) -> MediaFile {
        switch kind {
        case .others: return file
        case .photos:
            guard let source = SimilarFinder.open(file.path), let size = SimilarFinder.displaySize(source) else { return file }
            var photo = file
            (photo.width, photo.height) = size
            return photo
        case .videos:
            return blocking(timeout: 20) {
                try? await SimilarFinder.measureVideo(file, AVURLAsset(url: URL(fileURLWithPath: file.path)))?.video
            }.flatMap { $0 } ?? file
        }
    }

    // MARK: - Finding files

    struct FileKey: Hashable { let device: dev_t; let inode: UInt64 }

    /// Smaller files are left out of a search for any file: many are the same
    /// by design, and deleting them frees nothing.
    static let minOtherSize: Int64 = 10_000

    /// Folders with files that a program needs where they are, even if the same
    /// file is somewhere else too. Only for a search for any file.
    private func belongsToProgram(_ d: DirNode, path: String, parent: String) -> Bool {
        let name = d.name
        if name.hasPrefix(".") || ["node_modules", "Pods", "DerivedData", "__pycache__", "site-packages",
                                   "Backups.backupdb"].contains(name) { return true }
        // Code repositories, and Ableton projects with their collected samples.
        if d.subdirs.contains(where: { $0.name == ".git" || $0.name == "Ableton Project Info" }) { return true }
        let system: Set = ["System", "Library", "Applications", "private", "usr", "opt", "bin", "sbin", "cores"]
        if Paths.withoutDataVolume(parent) == "/", system.contains(name) { return true }
        // Every user's own Library, on other drives too.
        let folders = parent.split(separator: "/")
        if name == "Library", folders.count >= 2, folders[folders.count - 2] == "Users" {
            return Paths.withoutDataVolume(path) != NSHomeDirectory() + "/Library"
        }
        // Apps, libraries and documents that are folders inside.
        return name.contains(".")
            && (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]))?.isPackage == true
            && !name.hasSuffix(".photoslibrary")
    }

    /// `appData` is a parameter so tests can use another folder.
    func collect(_ result: ScanResult, into found: inout [MediaKind: [MediaFile]], seen: inout Set<FileKey>,
                 report: inout SimilarReport, appData: String = NSHomeDirectory() + "/Library") {
        var wanted: [UInt16: MediaKind] = [:]
        var unsupported: Set<UInt16> = []
        for t in result.types {
            if options.kinds.contains(.photos), SimilarFinder.photoExtensions.contains(t.ext) { wanted[t.id] = .photos }
            guard options.kinds.contains(.videos) else { continue }
            if SimilarFinder.videoExtensions.contains(t.ext) { wanted[t.id] = .videos }
            if SimilarFinder.unsupportedVideoExtensions.contains(t.ext) {
                // Comparing bytes works for any format.
                if options.comparesContents { wanted[t.id] = .videos } else { unsupported.insert(t.id) }
            }
        }
        var stack = [(node: result.root, path: result.rootPath,
                      inLibrary: result.rootPath.contains(".photoslibrary/"))]
        while let (node, path, inLibrary) = stack.popLast() {
            let base = path.hasSuffix("/") ? path : path + "/"
            let isLibrary = path.hasSuffix(".photoslibrary")
            let isAppData = node !== result.root && Paths.withoutDataVolume(path) == appData
            for d in node.subdirs where d.exactName {
                // The rest of a library is thumbnails and previews of the originals.
                if isLibrary && d.name != "originals" && d.name != "Masters" { continue }
                // Pictures in here belong to apps (caches, Messages, Mail). Only
                // cloud drives hold the user's own files. A search that starts
                // inside this folder isn't affected.
                if isAppData && d.name != "Mobile Documents" && d.name != "CloudStorage" { continue }
                if [".Trash", ".Trashes"].contains(d.name) || d.name.hasSuffix(".app") { continue }
                if options.anyFile, !isLibrary, belongsToProgram(d, path: base + d.name, parent: path) { continue }
                stack.append((d, base + d.name, inLibrary || isLibrary))
            }
            if isLibrary || isAppData { continue }
            for f in node.files where !f.name.hasPrefix("._") {
                let isUnsupported = unsupported.contains(f.typeID)
                var kind = wanted[f.typeID]
                if options.anyFile {
                    if f.size < SimilarFinder.minOtherSize || f.name.hasPrefix(".") { continue }
                    kind = kind ?? .others
                }
                guard isUnsupported || kind != nil else { continue }
                let file = base + f.name
                var st = stat()
                guard f.exactName, lstat(file, &st) == 0 else {
                    let reason = f.exactName ? String(cString: strerror(errno)) : "file name isn't valid text"
                    report.unreadable.append(SkippedFile(path: file, reason: reason))
                    continue
                }
                guard st.st_mode & S_IFMT == S_IFREG else { continue }
                // Hard links, or folders given twice.
                guard seen.insert(FileKey(device: st.st_dev, inode: st.st_ino)).inserted else { continue }
                if isUnsupported {
                    let ext = (f.name as NSString).pathExtension.lowercased()
                    report.unsupported.append(SkippedFile(path: file, reason: "macOS can't read .\(ext) videos"))
                    continue
                }
                // Only in iCloud: reading it would start a download.
                if st.st_flags & UInt32(SF_DATALESS) != 0 { report.notDownloaded += 1; continue }
                found[kind!, default: []].append(MediaFile(
                    path: file, bytes: st.st_size, allocated: Int64(st.st_blocks) * 512,
                    modTime: st.st_mtimespec.tv_sec, inPhotosLibrary: inLibrary))
            }
        }
    }

    // MARK: - Reading files

    private enum Outcome: Sendable { case ok(MediaFile), tooSmall, blank, stopped, unreadable(String) }

    private func readHashes(_ found: [MediaFile], kind: MediaKind, report: inout SimilarReport) -> [MediaFile] {
        let minSide = options.effectiveMinSide(kind)
        let outcomes = parallelMap(found.count, threads: options.effectiveThreads(kind),
                                   until: { [self] in isStopped }) { [self] i -> Outcome in
            currentPath.withLock { $0 = found[i].path }
            defer { itemsRead.add(1, ordering: .relaxed) }
            switch kind {
            case .others: return .unreadable("not a photo or video")
            case .photos: return SimilarFinder.readPhoto(found[i], minSide: minSide)
            case .videos:
                // A damaged file must not hold up the whole run.
                return blocking(timeout: 120, until: { self.isStopped }) {
                    await SimilarFinder.readVideo(found[i], minSide: minSide)
                } ?? (self.isStopped ? .stopped : .unreadable("took longer than 2 minutes"))
            }
        }
        var photos: [MediaFile] = []
        for (file, o) in zip(found, outcomes) {
            switch o {
            case .ok(let p): photos.append(p)
            case .tooSmall: report.tooSmall += 1
            case .blank: report.blank += 1
            case .stopped, nil: report.notCompared += 1
            case .unreadable(let why): report.unreadable.append(SkippedFile(path: file.path, reason: why))
            }
        }
        return photos
    }

    private static func readPhoto(_ file: MediaFile, minSide: Int) -> Outcome {
        guard let source = open(file.path), let size = displaySize(source) else {
            return .unreadable("not a picture, or damaged")
        }
        guard min(size.width, size.height) >= minSide else { return .tooSmall }
        guard let image = thumbnail(source, path: file.path) else {
            return .unreadable("can't decode the picture")
        }
        guard let hash = PerceptualHash.hash(image) else { return .blank }
        var photo = file
        photo.width = size.width
        photo.height = size.height
        photo.hashes = [hash]
        return .ok(photo)
    }

    /// Fills in the size and length. Nil if the file has no video track.
    private static func measureVideo(_ file: MediaFile, _ asset: AVURLAsset) async throws
        -> (video: MediaFile, range: CMTimeRange)? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        // The picture track's own length: sound often runs a little longer.
        let (size, transform, range) = try await track.load(.naturalSize, .preferredTransform, .timeRange)
        let shown = CGRect(origin: .zero, size: size).applying(transform)
        var video = file
        video.width = Int(shown.width.rounded())
        video.height = Int(shown.height.rounded())
        video.duration = range.duration.seconds.isFinite ? max(0, range.duration.seconds) : 0
        return (video, range)
    }

    private static func readVideo(_ file: MediaFile, minSide: Int) async -> Outcome {
        let asset = AVURLAsset(url: URL(fileURLWithPath: file.path))
        var video: MediaFile
        let range: CMTimeRange
        do {
            guard let measured = try await measureVideo(file, asset) else {
                return .unreadable("no video in this file")
            }
            (video, range) = measured
        } catch {
            return .unreadable(error.localizedDescription)
        }
        guard video.duration > 0 else { return .unreadable("unknown length") }
        guard min(video.width, video.height) >= minSide else { return .tooSmall }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 360, height: 360)
        // Exact times: the nearest keyframe is quicker to get, but it is a
        // different moment in every re-encoded copy.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let times = (0..<frameCount).map { i in
            range.start + CMTime(seconds: video.duration * (Double(i) + 0.5) / Double(frameCount),
                                 preferredTimescale: 60_000)
        }
        var hashes = [UInt64?](repeating: nil, count: frameCount)
        var decoded = 0
        var failure = "can't decode the video"
        // Leaving the loop doesn't stop the decoding by itself.
        defer { generator.cancelAllCGImageGeneration() }
        for await result in generator.images(for: times) {
            if Task.isCancelled { return .unreadable("cancelled") }
            do {
                let image = try result.image
                guard let i = times.firstIndex(where: { $0 == result.requestedTime }) else { continue }
                decoded += 1
                hashes[i] = PerceptualHash.hash(image)
            } catch {
                failure = error.localizedDescription
            }
        }
        guard decoded > 0 else { return .unreadable(failure) }
        guard hashes.contains(where: { $0 != nil }) else { return .blank }
        video.hashes = hashes
        return .ok(video)
    }

    /// Waits for async work on one of our own threads (never on a Swift
    /// concurrency thread, which this would block). Nil after `timeout` seconds
    /// or a cancel, or once `stopped` is true.
    private func blocking<T: Sendable>(timeout: TimeInterval, until stopped: () -> Bool = { false },
                                       _ body: @escaping @Sendable () async -> T) -> T? {
        let box = Results<T>(count: 1)
        let finished = DispatchSemaphore(value: 0)
        let task = Task.detached(priority: .userInitiated) {
            let value = await body()
            box.lock.withLock { box.items[0] = value }
            finished.signal()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while finished.wait(timeout: .now() + 0.1) == .timedOut {
            if isCancelled || stopped() || Date() > deadline {
                task.cancel()
                return nil
            }
        }
        return box.lock.withLock { box.items[0] }
    }

    private static func open(_ path: String) -> CGImageSource? {
        CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                   [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    private static func displaySize(_ source: CGImageSource) -> (width: Int, height: Int)? {
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        // Orientations 5-8 are turned by 90 degrees.
        let turned = (props[kCGImagePropertyOrientation] as? Int ?? 1) >= 5
        return turned ? (h, w) : (w, h)
    }

    private static func thumbnail(_ source: CGImageSource, path: String) -> CGImage? {
        // Decoding a whole RAW file is slow, so take its built-in preview. Other
        // formats may hold an outdated or letterboxed one, so decode those.
        let isRaw = rawExtensions.contains((path as NSString).pathExtension.lowercased())
        let create = isRaw ? kCGImageSourceCreateThumbnailFromImageIfAbsent
                           : kCGImageSourceCreateThumbnailFromImageAlways
        let opts: [CFString: Any] = [
            create: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, CGImageSourceGetPrimaryImageIndex(source),
                                                   opts as CFDictionary)
    }

    // MARK: - Matching

    /// Files whose hashes are close to those of at least one other file.
    private func filesWithMatch(_ photos: [MediaFile], kind: MediaKind) -> [MediaFile] {
        let limit = options.maxHashDistance
        // Photos have a single hash. Checking it on its own first keeps the
        // comparison of every photo to every other one fast.
        let hashes = kind == .photos ? photos.map { $0.hashes[0]! } : []
        let matched = parallelMap(photos.count, threads: options.effectiveThreads(.photos)) { i -> Bool in
            if hashes.isEmpty {
                return photos.indices.contains { j in
                    j != i && photos[i].distance(to: photos[j]).map { $0 <= Double(limit) } == true
                }
            }
            let h = hashes[i]
            return hashes.withUnsafeBufferPointer { p in
                for j in 0..<p.count where (h ^ p[j]).nonzeroBitCount <= limit {
                    if j != i && photos[i].hasSameShape(as: photos[j]) { return true }
                }
                return false
            }
        }.compactMap { $0 }
        // Best first, as `group` expects.
        return zip(photos, matched).filter(\.1).map(\.0).sorted(by: MediaFile.byQuality)
    }

    private func featurePrints(_ photos: [MediaFile]) -> [Int: VNFeaturePrintObservation] {
        let prints = parallelMap(photos.count, threads: options.effectiveThreads(.photos),
                                 until: { [self] in isConfirmingStopped }) { i -> VNFeaturePrintObservation? in
            guard let source = SimilarFinder.open(photos[i].path),
                  let image = SimilarFinder.thumbnail(source, path: photos[i].path) else { return nil }
            let request = VNGenerateImageFeaturePrintRequest()
            request.revision = VNGenerateImageFeaturePrintRequestRevision2
            request.imageCropAndScaleOption = .scaleFill
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return request.results?.first
        }
        var out: [Int: VNFeaturePrintObservation] = [:]
        for (i, p) in prints.enumerated() { out[i] = p ?? nil }
        return out
    }

    struct Verdict {
        var accepted: Bool
        var identical = false
        var visionDistance: Float?
    }

    /// Groups files around the best copy. `photos` must be sorted best first.
    /// Every copy is compared to the best one, not to other copies, so a chain
    /// of slightly different pictures doesn't end up in one group.
    static func group(_ photos: [MediaFile], kind: MediaKind = .photos, maxHashDistance: Double,
                      confirm: (Int, Int) -> Verdict) -> [SimilarGroup] {
        var taken = [Bool](repeating: false, count: photos.count)
        var groups: [SimilarGroup] = []
        for i in photos.indices where !taken[i] {
            var copies: [SimilarCopy] = []
            for j in photos.indices.dropFirst(i + 1) where !taken[j] {
                guard let distance = photos[i].distance(to: photos[j]), distance <= maxHashDistance
                else { continue }
                let verdict = confirm(i, j)
                guard verdict.accepted else { continue }
                taken[j] = true
                copies.append(SimilarCopy(file: photos[j], identical: verdict.identical,
                                          hashDistance: distance, visionDistance: verdict.visionDistance))
            }
            if !copies.isEmpty { groups.append(SimilarGroup(best: photos[i], copies: copies, kind: kind)) }
        }
        return groups
    }

    // MARK: - Threads

    private final class Results<T>: @unchecked Sendable {
        let lock = NSLock()
        var items: [T?]
        init(count: Int) { items = Array(repeating: nil, count: count) }
    }

    /// Runs `body` for 0..<count on several threads. Counts progress in `done`.
    /// Ends early after a cancel or once `stopped` is true; the results that
    /// are missing then are nil.
    private func parallelMap<T>(_ count: Int, threads: Int, until stopped: @escaping @Sendable () -> Bool = { false },
                                _ body: @escaping @Sendable (Int) -> T) -> [T?] {
        let results = Results<T>(count: count)
        let next = Results<Int>(count: 1)
        next.items[0] = 0
        let group = DispatchGroup()
        for _ in 0..<max(1, min(threads, count)) {
            group.enter()
            let t = Thread { [self] in
                while !self.isCancelled, !stopped() {
                    next.lock.lock()
                    let i = next.items[0]!
                    next.items[0] = i + 1
                    next.lock.unlock()
                    if i >= count { break }
                    autoreleasepool {
                        let value = body(i)
                        results.lock.lock()
                        results.items[i] = value
                        results.lock.unlock()
                    }
                    self.done.add(1, ordering: .relaxed)
                }
                group.leave()
            }
            t.stackSize = 8 << 20
            t.qualityOfService = .userInitiated
            t.start()
        }
        group.wait()
        return results.items
    }
}
