import CoreGraphics
import Darwin
import Foundation
import ImageIO
import Synchronization
import Vision

/// One photo on disk, with what is needed to compare it to others.
public struct Photo: Sendable {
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
    public var hash: UInt64

    public init(path: String, bytes: Int64 = 0, allocated: Int64 = 0, modTime: Int = 0,
                inPhotosLibrary: Bool = false, width: Int = 0, height: Int = 0, hash: UInt64 = 0) {
        self.path = path
        self.bytes = bytes
        self.allocated = allocated
        self.modTime = modTime
        self.inPhotosLibrary = inPhotosLibrary
        self.width = width
        self.height = height
        self.hash = hash
    }

    /// Best copy first: most pixels, then largest file, then oldest.
    static func byQuality(_ a: Photo, _ b: Photo) -> Bool {
        let pa = a.width * a.height, pb = b.width * b.height
        if pa != pb { return pa > pb }
        if a.bytes != b.bytes { return a.bytes > b.bytes }
        if a.modTime != b.modTime { return a.modTime < b.modTime }
        return a.path < b.path
    }

    /// Same proportions within 3%, so cropped versions don't count as copies.
    func hasSameShape(as other: Photo) -> Bool {
        let a = Double(width) * Double(other.height), b = Double(height) * Double(other.width)
        return max(a, b) <= min(a, b) * 1.03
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

public struct SimilarOptions: Sendable {
    /// Most hash bits that may differ.
    public var maxHashDistance = 8
    /// Largest Vision feature distance that still counts as the same picture.
    public var maxVisionDistance: Float = 0.35
    /// Confirm hash matches with Vision.
    public var useVision = true
    /// Ignore pictures whose shorter side is below this (icons, thumbnails).
    public var minSide = 200
    public var threads = ProcessInfo.processInfo.activeProcessorCount
    public init() {}
}

/// A lower-ranked copy of the best photo in its group.
public struct SimilarCopy: Sendable {
    public let photo: Photo
    /// Byte-for-byte the same file as the best one.
    public let identical: Bool
    public let hashDistance: Int
    /// Nil if Vision wasn't used.
    public let visionDistance: Float?
}

public struct SimilarGroup: Sendable {
    public let best: Photo
    public let copies: [SimilarCopy]
    /// Space the copies take, without those that belong to a Photos library.
    public var reclaimable: Int64 {
        copies.reduce(0) { $0 + ($1.photo.inPhotosLibrary ? 0 : $1.photo.allocated) }
    }
}

public struct SimilarReport: Sendable {
    /// Most reclaimable space first.
    public var groups: [SimilarGroup] = []
    public var compared = 0
    public var candidates = 0

    public var notDownloaded = 0
    public var tooSmall = 0
    public var blank = 0
    public var unreadable = 0
    public var unreadableFolders = 0
    public var visionFailures = 0

    public var scanTime: TimeInterval = 0
    public var hashTime: TimeInterval = 0
    public var compareTime: TimeInterval = 0
    public var confirmTime: TimeInterval = 0
}

/// Finds photos that look the same. Only reads files, never changes them.
public final class SimilarPhotoFinder: @unchecked Sendable {
    public enum Stage: String, Sendable {
        case scanning = "Listing files", hashing = "Reading photos"
        case comparing = "Comparing", confirming = "Confirming matches"
    }

    static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef", "srw",
    ]
    static let extensions: Set<String> = rawExtensions.union([
        "jpg", "jpeg", "jpe", "heic", "heif", "hif", "png", "tif", "tiff", "webp", "avif", "bmp", "jp2",
    ])

    private let options: SimilarOptions
    private let done = Atomic<Int>(0)
    private let stage = Mutex<(stage: Stage, total: Int)>((.scanning, 0))

    public init(options: SimilarOptions = SimilarOptions()) { self.options = options }

    public var progress: (stage: Stage, done: Int, total: Int) {
        let s = stage.withLock { $0 }
        return (s.stage, done.load(ordering: .relaxed), s.total)
    }

    private func begin(_ s: Stage, total: Int) {
        done.store(0, ordering: .relaxed)
        stage.withLock { $0 = (s, total) }
    }

    /// Blocks until finished.
    public func run(folders: [String]) -> SimilarReport {
        var report = SimilarReport()

        var start = Date()
        begin(.scanning, total: 0)
        var found: [Photo] = []
        var seen: Set<FileKey> = []
        for folder in folders {
            guard let result = DiskScanner(path: folder).run() else { continue }
            report.unreadableFolders += result.unreadableCount
            collect(result, into: &found, seen: &seen, report: &report)
        }
        report.scanTime = Date().timeIntervalSince(start)

        start = Date()
        let photos = readHashes(found, report: &report)
        report.compared = photos.count
        report.hashTime = Date().timeIntervalSince(start)

        start = Date()
        let candidates = photosWithMatch(photos)
        report.candidates = candidates.count
        report.compareTime = Date().timeIntervalSince(start)

        start = Date()
        let prints = options.useVision ? featurePrints(candidates) : [:]
        if options.useVision { report.visionFailures = candidates.count - prints.count }
        let limit = options.maxVisionDistance, useVision = options.useVision
        report.groups = SimilarPhotoFinder.group(candidates, maxHashDistance: options.maxHashDistance) { a, b in
            let pa = candidates[a], pb = candidates[b]
            if pa.bytes == pb.bytes, FileManager.default.contentsEqual(atPath: pa.path, andPath: pb.path) {
                return Verdict(accepted: true, identical: true)
            }
            guard useVision else { return Verdict(accepted: true) }
            var distance: Float = 0
            guard let fa = prints[a], let fb = prints[b],
                  (try? fa.computeDistance(&distance, to: fb)) != nil else { return Verdict(accepted: false) }
            return Verdict(accepted: distance <= limit, visionDistance: distance)
        }
        report.confirmTime = Date().timeIntervalSince(start)
        return report
    }

    // MARK: - Finding files

    private struct FileKey: Hashable { let device: dev_t; let inode: UInt64 }

    private func collect(_ result: ScanResult, into photos: inout [Photo], seen: inout Set<FileKey>,
                         report: inout SimilarReport) {
        let wanted = Dictionary(uniqueKeysWithValues: result.types.map {
            ($0.id, SimilarPhotoFinder.extensions.contains($0.ext))
        })
        var stack = [(node: result.root, path: result.rootPath,
                      inLibrary: result.rootPath.contains(".photoslibrary/"))]
        while let (node, path, inLibrary) = stack.popLast() {
            let base = path.hasSuffix("/") ? path : path + "/"
            let isLibrary = path.hasSuffix(".photoslibrary")
            for d in node.subdirs where d.exactName {
                // The rest of a library is thumbnails and previews of the originals.
                if isLibrary && d.name != "originals" && d.name != "Masters" { continue }
                if [".Trash", ".Trashes"].contains(d.name) || d.name.hasSuffix(".app") { continue }
                stack.append((d, base + d.name, inLibrary || isLibrary))
            }
            if isLibrary { continue }
            for f in node.files where wanted[f.typeID] == true && !f.name.hasPrefix("._") {
                let file = base + f.name
                var st = stat()
                guard f.exactName, lstat(file, &st) == 0 else { report.unreadable += 1; continue }
                guard st.st_mode & S_IFMT == S_IFREG else { continue }
                // Hard links, or folders given twice.
                guard seen.insert(FileKey(device: st.st_dev, inode: st.st_ino)).inserted else { continue }
                // Only in iCloud: reading it would start a download.
                if st.st_flags & UInt32(SF_DATALESS) != 0 { report.notDownloaded += 1; continue }
                photos.append(Photo(path: file, bytes: st.st_size, allocated: Int64(st.st_blocks) * 512,
                                    modTime: st.st_mtimespec.tv_sec, inPhotosLibrary: inLibrary))
            }
        }
    }

    // MARK: - Reading photos

    private enum Outcome { case ok(Photo), tooSmall, blank, unreadable }

    private func readHashes(_ found: [Photo], report: inout SimilarReport) -> [Photo] {
        begin(.hashing, total: found.count)
        let outcomes = parallelMap(found.count) { [options] i -> Outcome in
            var photo = found[i]
            guard let source = SimilarPhotoFinder.open(photo.path),
                  let size = SimilarPhotoFinder.displaySize(source) else { return .unreadable }
            guard min(size.width, size.height) >= options.minSide else { return .tooSmall }
            guard let image = SimilarPhotoFinder.thumbnail(source, path: photo.path) else { return .unreadable }
            guard let hash = PerceptualHash.hash(image) else { return .blank }
            photo.width = size.width
            photo.height = size.height
            photo.hash = hash
            return .ok(photo)
        }
        var photos: [Photo] = []
        for o in outcomes {
            switch o {
            case .ok(let p): photos.append(p)
            case .tooSmall: report.tooSmall += 1
            case .blank: report.blank += 1
            case .unreadable: report.unreadable += 1
            }
        }
        return photos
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

    /// Photos whose hash is close to that of at least one other photo.
    private func photosWithMatch(_ photos: [Photo]) -> [Photo] {
        begin(.comparing, total: photos.count)
        let hashes = photos.map(\.hash), limit = options.maxHashDistance
        let matched = parallelMap(photos.count) { i -> Bool in
            let h = hashes[i]
            return hashes.withUnsafeBufferPointer { p in
                for j in 0..<p.count where (h ^ p[j]).nonzeroBitCount <= limit {
                    if j != i && photos[i].hasSameShape(as: photos[j]) { return true }
                }
                return false
            }
        }
        // Best first, as `group` expects.
        return zip(photos, matched).filter(\.1).map(\.0).sorted(by: Photo.byQuality)
    }

    private func featurePrints(_ photos: [Photo]) -> [Int: VNFeaturePrintObservation] {
        begin(.confirming, total: photos.count)
        let prints = parallelMap(photos.count) { i -> VNFeaturePrintObservation? in
            guard let source = SimilarPhotoFinder.open(photos[i].path),
                  let image = SimilarPhotoFinder.thumbnail(source, path: photos[i].path) else { return nil }
            let request = VNGenerateImageFeaturePrintRequest()
            request.revision = VNGenerateImageFeaturePrintRequestRevision2
            request.imageCropAndScaleOption = .scaleFill
            try? VNImageRequestHandler(cgImage: image).perform([request])
            return request.results?.first
        }
        var out: [Int: VNFeaturePrintObservation] = [:]
        for (i, p) in prints.enumerated() { out[i] = p }
        return out
    }

    struct Verdict {
        var accepted: Bool
        var identical = false
        var visionDistance: Float?
    }

    /// Groups photos around the best copy. `photos` must be sorted best first.
    /// Every copy is compared to the best one, not to other copies, so a chain
    /// of slightly different pictures doesn't end up in one group.
    static func group(_ photos: [Photo], maxHashDistance: Int,
                      confirm: (Int, Int) -> Verdict) -> [SimilarGroup] {
        var taken = [Bool](repeating: false, count: photos.count)
        var groups: [SimilarGroup] = []
        for i in photos.indices where !taken[i] {
            var copies: [SimilarCopy] = []
            for j in photos.indices.dropFirst(i + 1) where !taken[j] {
                let distance = PerceptualHash.distance(photos[i].hash, photos[j].hash)
                guard distance <= maxHashDistance, photos[i].hasSameShape(as: photos[j]) else { continue }
                let verdict = confirm(i, j)
                guard verdict.accepted else { continue }
                taken[j] = true
                copies.append(SimilarCopy(photo: photos[j], identical: verdict.identical,
                                          hashDistance: distance, visionDistance: verdict.visionDistance))
            }
            if !copies.isEmpty { groups.append(SimilarGroup(best: photos[i], copies: copies)) }
        }
        return groups.sorted {
            $0.reclaimable != $1.reclaimable ? $0.reclaimable > $1.reclaimable : $0.best.path < $1.best.path
        }
    }

    // MARK: - Threads

    private final class Results<T>: @unchecked Sendable {
        let lock = NSLock()
        var items: [T?]
        init(count: Int) { items = Array(repeating: nil, count: count) }
    }

    /// Runs `body` for 0..<count on `options.threads` threads. Counts progress in `done`.
    private func parallelMap<T>(_ count: Int, _ body: @escaping @Sendable (Int) -> T) -> [T] {
        let results = Results<T>(count: count)
        let next = Results<Int>(count: 1)
        next.items[0] = 0
        let group = DispatchGroup()
        for _ in 0..<max(1, min(options.threads, count)) {
            group.enter()
            let t = Thread { [self] in
                while true {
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
        return results.items.map { $0! }
    }
}
