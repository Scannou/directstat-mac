import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import DirectStatCore

final class SimilarPhotosTests: XCTestCase {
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
            Photo(path: "/\($0.offset)", width: 400 - $0.offset, height: 300, hash: UInt64($0.element))
        }
        let groups = SimilarPhotoFinder.group(photos, maxHashDistance: 4) { _, _ in .init(accepted: true) }
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.best.path, "/0")
        XCTAssertEqual(groups.first?.copies.map(\.photo.path), ["/1"])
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
        let report = SimilarPhotoFinder(options: options).run(folders: [dir.path, dir.path + "/b"])

        XCTAssertEqual(report.tooSmall, 1)
        XCTAssertEqual(report.compared, 5)
        XCTAssertEqual(report.groups.count, 1)
        let group = try XCTUnwrap(report.groups.first)
        XCTAssertEqual(group.best.width, 1200)
        XCTAssertEqual(group.copies.count, 3)
        XCTAssertEqual(group.copies.filter(\.identical).count, 1)
        let inLibrary = group.copies.filter(\.photo.inPhotosLibrary)
        XCTAssertEqual(inLibrary.map { ($0.photo.path as NSString).lastPathComponent }, ["x.jpg"])
        let outside = group.copies.filter { !$0.photo.inPhotosLibrary }
        XCTAssertEqual(group.reclaimable, outside.reduce(0) { $0 + $1.photo.allocated })
    }
}
