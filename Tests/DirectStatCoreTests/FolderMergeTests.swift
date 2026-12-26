import XCTest
@testable import DirectStatCore

final class FolderMergeTests: XCTestCase {
    var dir: String!

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("directstat-merge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        dir = DiskScanner.resolveRoot(url.path).path
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(atPath: dir) }

    private func write(_ path: String, _ text: String) throws {
        let full = dir + "/" + path
        try FileManager.default.createDirectory(atPath: (full as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: full))
    }

    private func read(_ path: String) -> String? {
        FileManager.default.contents(atPath: dir + "/" + path).map { String(decoding: $0, as: UTF8.self) }
    }

    private func tree(_ path: String) -> Set<String> {
        Set(FileManager.default.enumerator(atPath: dir + "/" + path)?.compactMap { $0 as? String }
            .filter { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: dir + "/" + path + "/" + $0, isDirectory: &d) && !d.boolValue } ?? [])
    }

    /// Moves to a folder of the test instead of the real Trash.
    private func trash(_ url: URL) throws {
        try FileManager.default.moveItem(atPath: url.path, toPath: dir + "/trash")
    }

    private func setUpFolders() throws {
        try write("from/same.jpg", "one")
        try write("from/other name.jpg", "two")
        try write("from/new.jpg", "three")
        try write("from/clash.jpg", "from's")
        try write("from/sub/deep.txt", "deep")
        try write("from/a.xmp", "settings")
        try write("from/.DS_Store", "x")
        try write("into/SAME.jpg", "one")
        try write("into/sub/two.jpg", "two")
        try write("into/clash.jpg", "into's")
        try write("into/b.xmp", "settings")
        try write("into/own.jpg", "own")
    }

    func testMergeKeepsEverything() throws {
        try setUpFolders()
        let merge = FolderMerge(source: dir + "/from", into: dir + "/into")
        let before = (tree("from"), tree("into"))
        let plan = try merge.plan()
        XCTAssertEqual(plan.alreadyThere, 2, "same.jpg and, under another name, two.jpg")
        XCTAssertEqual(plan.copied, 4)
        XCTAssertEqual(plan.renamed, 1)
        XCTAssertEqual(tree("from"), before.0)
        XCTAssertEqual(tree("into"), before.1, "planning changes nothing")

        try merge.run(plan, trash: trash)
        XCTAssertEqual(tree("into"), ["SAME.jpg", "sub/two.jpg", "clash.jpg", "clash 2.jpg", "b.xmp", "a.xmp",
                                      "own.jpg", "new.jpg", "sub/deep.txt"])
        XCTAssertEqual(read("into/clash.jpg"), "into's")
        XCTAssertEqual(read("into/clash 2.jpg"), "from's")
        XCTAssertEqual(read("into/new.jpg"), "three")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/from"))
        XCTAssertEqual(tree("trash"), before.0, "the whole folder can be put back")
    }

    func testFolderStaysIfAnythingChanged() throws {
        try setUpFolders()
        let changes: [(String, () throws -> Void)] = [
            ("a new file", { try self.write("from/late.jpg", "late") }),
            ("an edited file", { try self.write("from/same.jpg", "edited") }),
            ("the kept copy is gone", { try FileManager.default.removeItem(atPath: self.dir + "/into/sub/two.jpg") }),
            ("the name is taken by now", { try self.write("into/new.jpg", "someone else's") }),
        ]
        for (what, change) in changes {
            try? FileManager.default.removeItem(atPath: dir + "/from")
            try? FileManager.default.removeItem(atPath: dir + "/into")
            try setUpFolders()
            let merge = FolderMerge(source: dir + "/from", into: dir + "/into")
            let plan = try merge.plan()
            try change()
            let source = tree("from")
            var trashed = false
            XCTAssertThrowsError(try merge.run(plan) { _ in trashed = true }, what)
            XCTAssertFalse(trashed, what)
            XCTAssertEqual(tree("from"), source, what)
            XCTAssertEqual(read("into/clash.jpg"), "into's", what)
        }
        XCTAssertEqual(read("into/new.jpg"), "someone else's", "never overwritten")
    }

    func testCancelAndFailedTrashKeepTheFolder() throws {
        try setUpFolders()
        let stopped = FolderMerge(source: dir + "/from", into: dir + "/into")
        let plan = try stopped.plan()
        stopped.cancel()
        XCTAssertThrowsError(try stopped.run(plan, trash: trash))
        XCTAssertEqual(tree("from").count, 7)

        // A second try finds what is there already.
        let merge = FolderMerge(source: dir + "/from", into: dir + "/into")
        XCTAssertThrowsError(try merge.run(merge.plan()) { _ in throw CocoaError(.fileWriteNoPermission) })
        XCTAssertEqual(tree("from").count, 7)
        XCTAssertEqual(try merge.plan().copied, 0, "all copies were made the first time")
    }

    func testNeverCopiesThroughALink() throws {
        let fm = FileManager.default
        try setUpFolders()
        try fm.createDirectory(atPath: dir + "/elsewhere", withIntermediateDirectories: true)
        try fm.removeItem(atPath: dir + "/into/sub")
        try fm.createSymbolicLink(atPath: dir + "/into/sub", withDestinationPath: dir + "/elsewhere")
        XCTAssertThrowsError(try FolderMerge(source: dir + "/from", into: dir + "/into").plan())

        // Replaced by a link only after the plan was made.
        try fm.removeItem(atPath: dir + "/into/sub")
        let merge = FolderMerge(source: dir + "/from", into: dir + "/into")
        let plan = try merge.plan()
        try fm.createSymbolicLink(atPath: dir + "/into/sub", withDestinationPath: dir + "/elsewhere")
        XCTAssertThrowsError(try merge.run(plan, trash: trash))
        XCTAssertEqual(tree("elsewhere"), [])
        XCTAssertEqual(tree("from").count, 7)
    }

    func testRefusesWhatItCannotMerge() throws {
        try setUpFolders()
        XCTAssertThrowsError(try FolderMerge(source: dir + "/from", into: dir + "/from/sub").plan())
        XCTAssertThrowsError(try FolderMerge(source: dir + "/from", into: dir + "/from").plan())
        XCTAssertThrowsError(try FolderMerge(source: dir + "/from", into: dir + "/missing").plan())
        try write("from/Tool.app/Contents/Info.plist", "x")
        XCTAssertThrowsError(try FolderMerge(source: dir + "/from", into: dir + "/into").plan())

        for p in ["/", "/Users", "/Users/x", "/Users/x/Pictures", "/Volumes/HDD", "/System/Volumes/Data/Users/x/Documents",
                  "/Applications/Foo", "/Library/Foo"] {
            XCTAssertFalse(FolderMerge.canRemove(p, home: "/Users/x"), p)
        }
        for p in ["/Users/x/Pictures/2024", "/Users/x/Backup", "/Volumes/HDD/Photos"] {
            XCTAssertTrue(FolderMerge.canRemove(p, home: "/Users/x"), p)
        }
    }

    // MARK: Suggestions

    private func find(_ pairs: [(String, String)], alone: [String] = [], roots: [String]) -> [SimilarFolders] {
        func file(_ p: String) -> MediaFile { MediaFile(path: p, bytes: 10, allocated: 10) }
        let groups = pairs.map { a, b in
            SimilarGroup(best: file(a), copies: [SimilarCopy(file: file(b), identical: false, hashDistance: 1, visionDistance: nil)])
        }
        let all = Set(pairs.flatMap { [$0.0, $0.1] } + alone)
        return SimilarFolders.find(in: groups, among: all.map(file), roots: roots)
    }

    func testSuggestsTheOuterFolder() {
        // Two trips copied to another drive, one photo is only on the first.
        let names = ["Trips/Rome/1", "Trips/Rome/2", "Trips/Rome/3", "Trips/Oslo/1", "Trips/Oslo/2", "Trips/Oslo/3"]
        let found = find(names.map { ("/Volumes/A/\($0).jpg", "/Volumes/B/old/\($0).jpg") },
                         alone: ["/Volumes/A/Trips/Oslo/4.jpg"], roots: ["/Volumes/A", "/Volumes/B"])
        XCTAssertEqual(found.map(\.first.path), ["/Volumes/A/Trips"])
        XCTAssertEqual(found.map(\.second.path), ["/Volumes/B/old/Trips"])
        XCTAssertEqual(found.first?.first.count, 7)
        XCTAssertEqual(found.first?.first.shared, 6)
        XCTAssertEqual(found.first?.second.count, 6)
    }

    func testIgnoresCoincidences() {
        let roots = ["/Volumes/A", "/Volumes/B"]
        XCTAssertEqual(find((1...2).map { ("/Volumes/A/x/\($0).jpg", "/Volumes/B/y/\($0).jpg") }, roots: roots), [])
        let others = (10...30).flatMap { ["/Volumes/A/x/\($0).jpg", "/Volumes/B/y/\($0).jpg"] }
        XCTAssertEqual(find((1...5).map { ("/Volumes/A/x/\($0).jpg", "/Volumes/B/y/\($0).jpg") }, alone: others, roots: roots), [])
        // Within one folder, or a folder and its own subfolder.
        XCTAssertEqual(find((1...5).map { ("/Volumes/A/x/\($0).jpg", "/Volumes/A/x/\($0) copy.jpg") }, roots: roots), [])
        XCTAssertEqual(find((1...5).map { ("/Volumes/A/x/\($0).jpg", "/Volumes/A/x/small/\($0).jpg") }, roots: roots), [])
        // A small folder that is all in a large one counts.
        let more = (10...30).map { "/Volumes/B/y/\($0).jpg" }
        let found = find((1...5).map { ("/Volumes/A/x/\($0).jpg", "/Volumes/B/y/\($0).jpg") }, alone: more, roots: roots)
        XCTAssertEqual(found.map(\.second.path), ["/Volumes/A/x"])
    }
}
