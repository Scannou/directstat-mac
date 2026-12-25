import XCTest
@testable import DirectStatCore

final class SimilarReviewTests: XCTestCase {
    private func group(_ best: MediaFile, _ copies: [(MediaFile, Bool)]) -> SimilarGroup {
        SimilarGroup(best: best, copies: copies.map {
            SimilarCopy(file: $0.0, identical: $0.1, hashDistance: 0, visionDistance: nil)
        })
    }

    private func file(_ path: String, library: Bool = false) -> MediaFile {
        MediaFile(path: path, bytes: 10, allocated: 10, inPhotosLibrary: library)
    }

    private func tickedPaths(_ r: SimilarReview) -> Set<String> {
        Set(r.shown.flatMap(\.items).filter { r.isTicked($0) }.map(\.id))
    }

    func testHiddenKindIsLeftAlone() {
        var videos = group(file("/v"), [(file("/w"), true)])
        videos.kind = .videos
        var r = SimilarReview(groups: [group(file("/a"), [(file("/b"), true)]), videos])
        r.kind = .videos
        XCTAssertEqual(r.shown.map { $0.items.map(\.id) }, [["/v", "/w"]])
        r.tickIdentical()
        XCTAssertEqual(r.trashJobs.flatMap(\.files).map(\.path), ["/w"])

        r.kind = .photos
        XCTAssertEqual(r.tickedCount, 0)
        XCTAssertEqual(r.tickedBytes, 0)
        XCTAssertTrue(r.trashJobs.isEmpty, "a ticked video isn't deleted while only photos are shown")
        r.untickAll()

        r.kind = nil
        XCTAssertEqual(r.tickedCount, 1, "the hidden tick was kept")
    }

    func testOneFileAlwaysStays() {
        var r = SimilarReview(groups: [group(file("/a"), [(file("/b"), false), (file("/c"), true)])])
        XCTAssertTrue(tickedPaths(r).isEmpty)
        for item in r.shown[0].items { r.setTicked(true, item, in: r.shown[0]) }
        XCTAssertEqual(tickedPaths(r), ["/a", "/b"])
        XCTAssertFalse(r.canTick(r.shown[0].items[2], in: r.shown[0]))
        XCTAssertEqual(r.tickedBytes, 20)
        XCTAssertEqual(r.trashJobs.first?.staying.map(\.path), ["/c"])
    }

    func testTickIdenticalKeepsOneExactFile() {
        var r = SimilarReview(groups: [
            group(file("/a"), [(file("/b"), true), (file("/similar"), false)]),
            group(file("/e"), [(file("/f"), false)]),
        ])
        r.tickIdentical()
        XCTAssertEqual(tickedPaths(r), ["/b"])

        r = SimilarReview(groups: [group(file("/c"), [(file("/lib", library: true), true)])])
        r.setTicked(true, r.shown[0].items[1], in: r.shown[0])
        XCTAssertTrue(tickedPaths(r).isEmpty, "Photos library files can't be ticked")
        r.tickIdentical()
        XCTAssertEqual(tickedPaths(r), ["/c"], "the one in the Photos library stays")
    }

    func testTickSimilarAddsToIdentical() {
        var r = SimilarReview(groups: [
            group(file("/a"), [(file("/b"), true), (file("/c"), false), (file("/lib", library: true), false)]),
            group(file("/d"), [(file("/e"), false), (file("/f"), false)]),
        ])
        r.tickSimilar()
        XCTAssertEqual(tickedPaths(r), ["/c", "/e", "/f"])
        XCTAssertEqual(r.tickedWithoutIdentical, 3)
        r.tickIdentical()
        XCTAssertEqual(tickedPaths(r), ["/b", "/c", "/e", "/f"])
        XCTAssertEqual(r.tickedWithoutIdentical, 3)

        // The best one of the second group is ticked by hand: leave the rest alone.
        r.untickAll()
        r.setTicked(true, r.shown[1].items[0], in: r.shown[1])
        r.tickSimilar()
        XCTAssertEqual(tickedPaths(r), ["/c", "/d"])

        // The best one of the first group is ticked by hand: its twin stays.
        r.untickAll()
        r.setTicked(true, r.shown[0].items[0], in: r.shown[0])
        r.tickIdentical()
        r.tickSimilar()
        XCTAssertEqual(tickedPaths(r), ["/a", "/c", "/e", "/f"])
    }

    func testClonesFreeNothingWhileOneStays() {
        func clone(_ path: String, id: UInt64, count: Int, privateBytes: Int64 = 0) -> MediaFile {
            var f = file(path)
            f.sharing = DiskSharing(clone: .init(device: 1, id: id), count: count, privateBytes: privateBytes)
            return f
        }
        let a = clone("/a", id: 1, count: 2), b = clone("/b", id: 1, count: 2)
        XCTAssertEqual(DiskSharing.freedBytes(deleting: [a]), 0)
        XCTAssertEqual(DiskSharing.freedBytes(deleting: [a, b]), 10, "the shared data goes once, with the last one")
        XCTAssertEqual(DiskSharing.freedBytes(deleting: [clone("/c", id: 2, count: 1, privateBytes: 4)]), 4)
        XCTAssertEqual(DiskSharing.freedBytes(deleting: [file("/other disk")]), 10)

        var r = SimilarReview(groups: [group(a, [(b, true), (file("/real copy"), true)])])
        XCTAssertEqual(r.shown[0].extraBytes, 10)
        r.tickIdentical()
        XCTAssertEqual(tickedPaths(r).count, 2)
        XCTAssertEqual(r.tickedBytes, 10)
    }

    func testReadsSharingFromDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("directstat-clone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = dir.appendingPathComponent("a").path, b = dir.appendingPathComponent("b").path
        try Data(repeating: 7, count: 100_000).write(to: URL(fileURLWithPath: a))
        guard clonefile(a, b, 0) == 0 else { throw XCTSkip("the temporary folder's disk has no clones") }
        try Data(repeating: 7, count: 100_000).write(to: dir.appendingPathComponent("c"))
        let sa = try XCTUnwrap(DiskSharing(path: a)), sb = try XCTUnwrap(DiskSharing(path: b))
        let sc = try XCTUnwrap(DiskSharing(path: dir.path + "/c"))
        XCTAssertEqual(sa.clone, sb.clone)
        XCTAssertEqual(sa.count, 2)
        XCTAssertNotEqual(sa.clone, sc.clone)
        XCTAssertEqual(sc.count, 1)
    }

    func testLocationStartsWithTheDrive() {
        XCTAssertEqual(Paths.location("/Volumes/My HDD/Photos/2024"), "My HDD/Photos/2024")
        XCTAssertEqual(Paths.location("/Volumes/My HDD"), "My HDD")
        XCTAssertEqual(Paths.location("/Users/x/Pictures", home: "/Users/x"), "~/Pictures")
        XCTAssertEqual(Paths.location("/System/Volumes/Data/Users/Shared"), "/Users/Shared")
    }

    func testRemoveDropsFinishedGroups() {
        var r = SimilarReview(groups: [
            group(file("/a"), [(file("/b"), true), (file("/c"), false)]),
            group(file("/d"), [(file("/e"), true)]),
        ])
        r.tickIdentical()
        r.remove(["/a", "/e"])
        XCTAssertEqual(r.shown.map { $0.items.map(\.id) }, [["/b", "/c"]])
        XCTAssertEqual(tickedPaths(r), ["/b"])
        XCTAssertFalse(r.shown[0].isIdenticalToBest(r.shown[0].items[1]))
    }

    func testTrashJobChecksFilesFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("directstat-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let folder = DiskScanner.resolveRoot(dir.path).path
        func make(_ name: String) throws -> MediaFile {
            let path = folder + "/" + name
            try Data(name.utf8).write(to: URL(fileURLWithPath: path))
            var st = stat()
            XCTAssertEqual(lstat(path, &st), 0)
            return MediaFile(path: path, bytes: st.st_size, modTime: st.st_mtimespec.tv_sec)
        }
        let keep = try make("keep"), good = try make("good"), changed = try make("changed")
        try Data("other content".utf8).write(to: URL(fileURLWithPath: changed.path))

        // Records instead of trashing, so the test leaves the real Trash alone.
        var asked: [String] = []
        let r = TrashJob(files: [good, changed], staying: [keep]).run { asked.append($0.path) }
        XCTAssertEqual(asked, [good.path])
        XCTAssertEqual(r.trashed, [good.path])
        XCTAssertEqual(r.failures.map(\.path), [changed.path])

        // Nothing may go once the file that should stay is gone.
        try FileManager.default.removeItem(atPath: keep.path)
        asked = []
        let r2 = TrashJob(files: [good], staying: [keep]).run { asked.append($0.path) }
        XCTAssertTrue(asked.isEmpty)
        XCTAssertEqual(r2.failures.count, 1)
    }

    func testCancelledSearchReturnsNil() {
        let finder = SimilarFinder()
        finder.cancel()
        XCTAssertNil(finder.run(folders: [NSTemporaryDirectory()]))
    }
}
