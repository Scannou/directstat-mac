import DirectStatCore
import Foundation

private let similarUsage = """
usage: directstat-cli similar <folder>... [--top N] [--threads N] [--min-side PX]
                              [--hash-distance N] [--vision-distance X] [--no-vision]

Finds photos that look the same, even in another size, quality or format.
Give several folders to compare them with each other. Only reads files.

  --top N              groups to print, 0 = all (default 20)
  --threads N          photos read at once (default: all cores; try 2 for a hard disk)
  --min-side PX        skip pictures with a shorter side below this (default 200)
  --hash-distance N    how different the first, quick match may be, 0-63 (default 8)
  --vision-distance X  how different the confirmed match may be (default 0.35)
  --no-vision          skip the confirmation: faster, more false matches
"""

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func runSimilar(_ arguments: [String]) -> Never {
    var options = SimilarOptions()
    var top = 20
    var folders: [String] = []

    var args = arguments.makeIterator()
    func number<T: LosslessStringConvertible & Comparable>(_ flag: String, atLeast low: T) -> T {
        guard let s = args.next(), let n = T(s), n >= low else { fail("\(flag) needs a number, \(low) or more") }
        return n
    }
    while let a = args.next() {
        switch a {
        case "--top": top = number(a, atLeast: 0)
        case "--threads": options.threads = number(a, atLeast: 1)
        case "--min-side": options.minSide = number(a, atLeast: 1)
        case "--hash-distance": options.maxHashDistance = number(a, atLeast: 0)
        case "--vision-distance": options.maxVisionDistance = number(a, atLeast: 0)
        case "--no-vision": options.useVision = false
        case "-h", "--help": print(similarUsage); exit(0)
        default:
            if a.hasPrefix("--") { fail("unknown option \(a)\n\n\(similarUsage)") }
            folders.append(a)
        }
    }
    if folders.isEmpty { fail(similarUsage) }
    for f in folders {
        var isDir: ObjCBool = false
        let path = (f as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue
        else { fail("not a folder: \(f)") }
    }

    let finder = SimilarPhotoFinder(options: options)
    let showProgress = isatty(STDERR_FILENO) != 0
    let ticker = Thread {
        while !Thread.current.isCancelled {
            Thread.sleep(forTimeInterval: 0.5)
            if showProgress && !Thread.current.isCancelled {
                let p = finder.progress
                let count = p.total > 0 ? " \(p.done) of \(p.total)" : ""
                FileHandle.standardError.write("\r\u{1B}[K\(p.stage.rawValue)\(count)".data(using: .utf8)!)
            }
        }
    }
    ticker.start()
    let report = finder.run(folders: folders)
    ticker.cancel()
    if showProgress { FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!) }

    printReport(report, top: top)
    exit(0)
}

private func printReport(_ r: SimilarReport, top: Int) {
    let shown = top == 0 ? r.groups[...] : r.groups.prefix(top)
    for (n, g) in shown.enumerated() {
        print("Group \(n + 1): \(g.copies.count + 1) photos, \(fmt(g.reclaimable)) in extra copies")
        printPhoto(g.best, tag: "best", note: "")
        for c in g.copies {
            var note = "identical"
            if !c.identical {
                note = "hash \(c.hashDistance)"
                if let v = c.visionDistance { note += String(format: ", vision %.2f", v) }
            }
            printPhoto(c.photo, tag: "copy", note: "  (\(note))")
        }
        print("")
    }
    if shown.count < r.groups.count {
        print("\(r.groups.count - shown.count) more groups, use --top 0 to see all\n")
    }

    let copies = r.groups.reduce(0) { $0 + $1.copies.count }
    print("\(r.groups.count) groups, \(copies) extra copies, \(fmt(r.groups.reduce(0) { $0 + $1.reclaimable }))")
    print("\(r.compared) photos compared, \(r.candidates) had a quick match")
    let skipped = [
        (r.tooSmall, "too small"), (r.blank, "almost blank"), (r.notDownloaded, "only in iCloud"),
        (r.unreadable, "unreadable"),
    ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
    if !skipped.isEmpty { print("Skipped: " + skipped.joined(separator: ", ")) }
    if r.unreadableFolders > 0 {
        print("\(r.unreadableFolders) folders could not be read (grant Full Disk Access to your terminal)")
    }
    if r.visionFailures > 0 {
        print("\(r.visionFailures) photos could not be confirmed by Vision; only identical copies of them are listed")
    }
    let rate = r.hashTime > 0 ? Double(r.compared) / r.hashTime : 0
    print(String(format: "Time: list %.1f s, read %.1f s (%.0f photos/s), compare %.1f s, confirm %.1f s",
                 r.scanTime, r.hashTime, rate, r.compareTime, r.confirmTime))
}

private func printPhoto(_ p: Photo, tag: String, note: String) {
    let library = p.inPhotosLibrary ? "  [Photos library: delete it in Photos]" : ""
    print("  \(tag) \(pad("\(p.width)x\(p.height)", 11)) \(pad(fmt(p.bytes), 9))"
          + "  \(Paths.withoutDataVolume(p.path))\(note)\(library)")
}
