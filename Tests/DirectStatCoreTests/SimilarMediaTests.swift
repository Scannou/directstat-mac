import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DirectStatCore

final class SimilarMediaTests: XCTestCase {
    var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("directstat-similar-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: dir) }

    /// Random-looking but repeatable blobs; another seed is another picture.
    private func picture(seed: UInt64, width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        var state = seed
        func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat(state >> 40) / CGFloat(1 << 24)
        }
        let w = CGFloat(width), h = CGFloat(height)
        for _ in 0..<40 {
            ctx.setFillColor(red: next(), green: next(), blue: next(), alpha: 1)
            ctx.fillEllipse(in: CGRect(x: (next() - 0.2) * w, y: (next() - 0.2) * h,
                                       width: next() * w * 0.5, height: next() * h * 0.5))
        }
        return try XCTUnwrap(ctx.makeImage())
    }

    private func save(_ image: CGImage, _ name: String, type: UTType, quality: Double = 1) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    func testHashSurvivesResizeAndTellsPicturesApart() throws {
        let big = try XCTUnwrap(PerceptualHash.hash(picture(seed: 1, width: 1200, height: 900)))
        let small = try XCTUnwrap(PerceptualHash.hash(picture(seed: 1, width: 400, height: 300)))
        let other = try XCTUnwrap(PerceptualHash.hash(picture(seed: 2, width: 1200, height: 900)))
        XCTAssertLessThanOrEqual(PerceptualHash.distance(big, small), 4)
        XCTAssertGreaterThan(PerceptualHash.distance(big, other), 12)
    }

    func testBlankPictureHasNoHash() {
        XCTAssertNil(PerceptualHash.hash(luma: [Float](repeating: 200, count: 1024)))
    }

    func testGroupsDoNotChain() {
        // b is close to a, c is close to b, but c is not close to a.
        let photos = [0b0, 0b1111, 0b1111_1111].enumerated().map {
            MediaFile(path: "/\($0.offset)", width: 400 - $0.offset, height: 300, hashes: [UInt64($0.element)])
        }
        let groups = SimilarFinder.group(photos, maxHashDistance: 4) { _, _ in .init(accepted: true) }
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.best.path, "/0")
        XCTAssertEqual(groups.first?.copies.map(\.file.path), ["/1"])
    }

    func testFindsCopiesInFolders() throws {
        try save(picture(seed: 1, width: 1200, height: 900), "a/original.png", type: .png)
        try save(picture(seed: 1, width: 600, height: 450), "b/small.jpg", type: .jpeg, quality: 0.4)
        try save(picture(seed: 2, width: 1200, height: 900), "b/other.jpg", type: .jpeg)
        try save(picture(seed: 1, width: 120, height: 90), "b/icon.png", type: .png)
        try FileManager.default.copyItem(at: dir.appendingPathComponent("a/original.png"),
                                         to: dir.appendingPathComponent("b/exact.png"))
        try FileManager.default.linkItem(at: dir.appendingPathComponent("a/original.png"),
                                         to: dir.appendingPathComponent("a/hardlink.png"))
        try save(picture(seed: 1, width: 1000, height: 750), "L.photoslibrary/originals/x.jpg", type: .jpeg)
        try save(picture(seed: 1, width: 800, height: 600), "L.photoslibrary/resources/y.jpg", type: .jpeg)

        var options = SimilarOptions()
        options.useVision = false
        // The second folder is inside the first: nothing may be counted twice.
        let report = try XCTUnwrap(SimilarFinder(options: options).run(folders: [dir.path, dir.path + "/b"]))

        XCTAssertEqual(report.tooSmall, 1)
        XCTAssertEqual(report.compared, 5)
        XCTAssertEqual(report.groups.count, 1)
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.best.width, 1200)
        XCTAssertEqual(group.copies.count, 3)
        XCTAssertEqual(group.copies.filter(\.identical).count, 1)
        let inLibrary = group.copies.filter(\.file.inPhotosLibrary)
        XCTAssertEqual(inLibrary.map { ($0.file.path as NSString).lastPathComponent }, ["x.jpg"])
        // The exact copy is a clone: it shares its data with the original.
        let outside = group.copies.filter { !$0.file.inPhotosLibrary && !$0.identical }
        XCTAssertEqual(group.reclaimable, outside.reduce(0) { $0 + $1.file.allocated })
    }

    func testIdenticalOnly() throws {
        try save(picture(seed: 1, width: 1200, height: 900), "a/original.png", type: .png)
        try save(picture(seed: 1, width: 600, height: 450), "b/small.jpg", type: .jpeg, quality: 0.4)
        try save(picture(seed: 1, width: 120, height: 90), "a/icon.png", type: .png)
        // Large enough that the ends alone don't settle it. One byte in the
        // middle of the last one is different.
        var film = Data((0..<1_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ ($0 >> 8)) })
        try film.write(to: dir.appendingPathComponent("a/film.mkv"))
        try film.write(to: dir.appendingPathComponent("b/film copy.mkv"))
        film[500_000] ^= 1
        try film.write(to: dir.appendingPathComponent("b/other film.mkv"))
        for (from, to) in [("a/original.png", "b/exact.png"), ("a/icon.png", "b/icon.png")] {
            try FileManager.default.copyItem(at: dir.appendingPathComponent(from), to: dir.appendingPathComponent(to))
        }
        try FileManager.default.linkItem(at: dir.appendingPathComponent("b/small.jpg"),
                                         to: dir.appendingPathComponent("b/hardlink.jpg"))
        for name in ["a/empty.png", "b/empty.png"] { try Data().write(to: dir.appendingPathComponent(name)) }

        var options = SimilarOptions()
        options.kinds = [.photos, .videos]
        options.identicalOnly = true
        let finder = SimilarFinder(options: options)
        let report = try XCTUnwrap(finder.run(folders: [dir.path]))

        let groups = report.groups.map { g in
            Set(([g.best] + g.copies.map(\.file)).map { ($0.path as NSString).lastPathComponent })
        }
        XCTAssertEqual(Set(groups), [["original.png", "exact.png"], ["film.mkv", "film copy.mkv"]])
        XCTAssertTrue(report.groups.allSatisfy { $0.copies.allSatisfy(\.identical) })
        let photo = try XCTUnwrap(report.groups.first { $0.best.path.hasSuffix(".png") })
        XCTAssertEqual([photo.best.width, photo.best.height, photo.copies[0].file.width], [1200, 900, 1200])
        XCTAssertEqual(report.tooSmall, 2)
        XCTAssertEqual(report.unsupported.count, 0)
        XCTAssertEqual(report.unreadable.count, 0)
        XCTAssertEqual(finder.progress.itemsRead, 7, "files with a size of their own aren't opened")
    }

    func testAnyFileLeavesProgramsAlone() throws {
        let data = Data((0..<20_000).map { UInt8(truncatingIfNeeded: $0 &* 7 ^ ($0 >> 5)) })
        func put(_ path: String, _ d: Data? = nil) throws {
            let url = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (d ?? data).write(to: url)
        }
        let kept = ["Docs/report.pdf", "Backup/report copy.pdf", "Backup/no extension"]
        for p in kept { try put(p) }
        for p in ["Tool.app/Contents/x.bin", "Repo/.git/config", "Repo/lib/x.bin", "web/node_modules/a/x.bin", ".hidden/x.bin",
                  "Docs/.x.bin", "Song Project/Ableton Project Info/a.cfg", "Song Project/Samples/x.wav", "Notes.rtfd/x.bin",
                  "Users/me/Library/x.bin"] { try put(p) }
        // Too small to matter.
        for p in ["Docs/a.txt", "Backup/a.txt"] { try put(p, Data("same".utf8)) }
        try save(picture(seed: 1, width: 150, height: 100), "Docs/small.png", type: .png)
        try put("Docs/small padded.png", Data(repeating: 1, count: 30_000))
        try put("Backup/small padded.png", Data(repeating: 1, count: 30_000))

        var options = SimilarOptions()
        options.kinds = [.photos, .videos, .others]
        let report = try XCTUnwrap(SimilarFinder(options: options).run(folders: [dir.path]))
        let root = DiskScanner.resolveRoot(dir.path).path + "/"
        let groups = Dictionary(grouping: report.groups, by: \.kind).mapValues { gs in
            Set(gs.flatMap { [$0.best] + $0.copies.map(\.file) }.map { $0.path.replacingOccurrences(of: root, with: "") })
        }
        XCTAssertEqual(groups[.others], Set(kept))
        XCTAssertEqual(groups[.photos], ["Docs/small padded.png", "Backup/small padded.png"], "damaged pictures count too")
        XCTAssertTrue(report.groups.allSatisfy { $0.copies.allSatisfy(\.identical) })

        // Asked for explicitly: a project itself can be searched.
        let repo = try XCTUnwrap(SimilarFinder(options: options).run(folders: [dir.path + "/Repo", dir.path + "/Docs"]))
        XCTAssertEqual(repo.groups.count, 1)
    }

    /// Stops as soon as `count` items are read, and returns the partial report.
    private func stopEarly(_ options: SimilarOptions, after count: Int) throws -> (SimilarReport, SimilarProgress) {
        let finder = SimilarFinder(options: options)
        let watcher = Thread {
            while finder.progress.itemsRead < count { usleep(100) }
            finder.stop()
        }
        watcher.start()
        return (try XCTUnwrap(finder.run(folders: [dir.path])), finder.progress)
    }

    func testStopKeepsWhatWasFound() throws {
        // Same names in two folders, so the pairs are read one after the other.
        for i in 0..<40 {
            let image = try picture(seed: UInt64(i + 1), width: 1600, height: 1200)
            try save(image, String(format: "a/p%02d.png", i), type: .png)
            try save(image, String(format: "b/p%02d.jpg", i), type: .jpeg, quality: 0.7)
        }
        var options = SimilarOptions()
        options.useVision = false
        options.threads = 1
        let (report, progress) = try stopEarly(options, after: 10)
        XCTAssertTrue(report.stopped)
        XCTAssertGreaterThanOrEqual(report.groups.count, 4)
        XCTAssertLessThan(report.groups.count, 40)
        XCTAssertEqual(report.compared + report.notCompared, 80)
        XCTAssertGreaterThan(report.notCompared, 0)
        XCTAssertEqual(report.unreadable.count, 0)
        XCTAssertTrue(progress.isStopping)

        let full = SimilarFinder(options: options)
        XCTAssertNil(full.progress.fraction)
        let all = try XCTUnwrap(full.run(folders: [dir.path]))
        XCTAssertFalse(all.stopped)
        XCTAssertEqual(all.groups.count, 40)
        XCTAssertEqual(all.notCompared, 0)
        XCTAssertEqual(full.progress.itemsTotal, 80)
        XCTAssertGreaterThan(try XCTUnwrap(full.progress.fraction), 0.9)
    }

    func testStoppedIdenticalSearchHasNoHalfReadFiles() throws {
        // The same size, start and end, but every second pair differs in the middle.
        for i in 0..<30 {
            var data = Data(repeating: 0, count: 3_000_000 + i / 2)
            data[10] = UInt8(i / 2)
            try data.write(to: dir.appendingPathComponent("a\(i).mkv"))
            if i % 2 == 1 { data[1_500_000] = 1 }
            try data.write(to: dir.appendingPathComponent("b\(i).mkv"))
        }
        var options = SimilarOptions()
        options.kinds = [.photos, .videos]
        options.identicalOnly = true
        options.threads = 2
        let finder = SimilarFinder(options: options)
        let watcher = Thread {
            while finder.progress.stage != .confirming || finder.progress.done < 6 { usleep(50) }
            finder.stop()
        }
        watcher.start()
        // On a slow machine the search may be over before it is stopped.
        let report = try XCTUnwrap(finder.run(folders: [dir.path]))
        for g in report.groups {
            let first = try Data(contentsOf: URL(fileURLWithPath: g.best.path))
            for c in g.copies { XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: c.file.path)), first) }
        }
    }

    func testVideoDistance() {
        func video(_ hashes: [UInt64?], duration: Double = 60, width: Int = 1920) -> MediaFile {
            MediaFile(path: "/v", width: width, height: 1080, duration: duration, hashes: hashes)
        }
        let a = video(Array(repeating: 0, count: 10))
        XCTAssertEqual(a.distance(to: video(Array(repeating: 0b11, count: 10))), 2)
        XCTAssertEqual(a.distance(to: video(Array(repeating: 0, count: 10), duration: 60.4)), 0)
        XCTAssertNil(a.distance(to: video(Array(repeating: 0, count: 10), duration: 62)))
        XCTAssertNil(a.distance(to: video(Array(repeating: 0, count: 10), width: 1440)))
        // A few blank frames are fine, mostly blank against not blank isn't.
        XCTAssertEqual(a.distance(to: video([nil, nil] + Array(repeating: 0, count: 8))), 0)
        XCTAssertNil(a.distance(to: video(Array(repeating: nil, count: 6) + Array(repeating: 0, count: 4))))
    }

    /// Six seconds, a new scene every half second.
    private func saveVideo(_ name: String, firstScene: UInt64, width: Int, height: Int,
                           bitRate: Int, keyframeEvery: Int, codec: AVVideoCodecType = .h264) async throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitRate,
                                              AVVideoMaxKeyFrameIntervalKey: keyframeEvery],
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let rate = 20, scenes = 12, perScene = 10
        for scene in 0..<scenes {
            let image = try picture(seed: firstScene + UInt64(scene), width: width, height: height)
            for f in 0..<perScene {
                while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(2)) }
                var buffer: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
                let pixels = try XCTUnwrap(buffer)
                CVPixelBufferLockBaseAddress(pixels, [])
                let ctx = try XCTUnwrap(CGContext(
                    data: CVPixelBufferGetBaseAddress(pixels), width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(pixels), space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                CVPixelBufferUnlockBaseAddress(pixels, [])
                XCTAssertTrue(adaptor.append(pixels, withPresentationTime:
                    CMTime(value: CMTimeValue(scene * perScene + f), timescale: CMTimeScale(rate))))
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testFindsVideoCopies() async throws {
        try await saveVideo("a/original.mov", firstScene: 1, width: 1280, height: 720,
                            bitRate: 6_000_000, keyframeEvery: 20)
        try await saveVideo("b/small.mp4", firstScene: 1, width: 640, height: 360,
                            bitRate: 300_000, keyframeEvery: 90)
        try await saveVideo("b/other.mp4", firstScene: 100, width: 1280, height: 720,
                            bitRate: 3_000_000, keyframeEvery: 20)
        try Data(repeating: 1, count: 5000).write(to: dir.appendingPathComponent("b/broken.mp4"))
        try Data(repeating: 1, count: 5000).write(to: dir.appendingPathComponent("b/film.mkv"))

        var options = SimilarOptions()
        options.kinds = [.videos]
        // The second folder is inside the first: nothing may be listed twice.
        let folders = [dir.path, dir.path + "/b"]
        let found = await Task.detached { [options] in SimilarFinder(options: options).run(folders: folders) }.value
        let report = try XCTUnwrap(found)
        XCTAssertEqual(report.compared, 3)
        XCTAssertEqual(report.unreadable.map { ($0.path as NSString).lastPathComponent }, ["broken.mp4"])
        XCTAssertEqual(report.unreadable.first?.reason.isEmpty, false)
        XCTAssertEqual(report.unsupported.map { ($0.path as NSString).lastPathComponent }, ["film.mkv"])
        XCTAssertEqual(report.unsupported.first?.reason, "macOS can't read .mkv videos")
        XCTAssertEqual(report.groups.count, 1)
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual((group.best.path as NSString).lastPathComponent, "original.mov")
        XCTAssertEqual(group.copies.map { ($0.file.path as NSString).lastPathComponent }, ["small.mp4"])

        // Photos and videos in one search, each compared to its own kind.
        try save(picture(seed: 1, width: 1280, height: 720), "a/photo.png", type: .png)
        try save(picture(seed: 1, width: 640, height: 360), "b/photo.jpg", type: .jpeg)
        options.kinds = [.photos, .videos]
        options.useVision = false
        let finder = SimilarFinder(options: options)
        let both = await Task.detached { finder.run(folders: folders) }.value
        XCTAssertEqual(both?.compared, 5)
        XCTAssertEqual(Set(both?.groups.map { ($0.best.path as NSString).lastPathComponent } ?? []),
                       ["original.mov", "photo.png"])
        XCTAssertEqual(finder.progress.itemsRead, 6, "the broken video counts as read")
    }

    func testSkipsAppDataButNotCloudDrives() throws {
        for name in ["Pictures/a.png", "Library/Caches/b.png", "Library/c.png",
                     "Library/Mobile Documents/d.png", "Library/CloudStorage/Box/e.png"] {
            try save(picture(seed: 1, width: 300, height: 300), name, type: .png)
        }
        func names(in folder: String) throws -> Set<String> {
            let result = try XCTUnwrap(DiskScanner(path: folder).run())
            var found: [MediaKind: [MediaFile]] = [:]
            var seen: Set<SimilarFinder.FileKey> = [], report = SimilarReport()
            SimilarFinder().collect(result, into: &found, seen: &seen, report: &report,
                                    appData: DiskScanner.resolveRoot(dir.path).path + "/Library")
            return Set((found[.photos] ?? []).map { ($0.path as NSString).lastPathComponent })
        }
        XCTAssertEqual(try names(in: dir.path), ["a.png", "d.png", "e.png"])
        // Asked for explicitly: search all of it.
        XCTAssertEqual(try names(in: dir.path + "/Library"), ["b.png", "c.png", "d.png", "e.png"])
    }
}
