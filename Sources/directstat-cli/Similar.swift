import DirectStatCore
import Foundation

private let similarUsage = """
usage: directstat-cli similar <folder>... [--videos | --all-files] [--identical]
                              [--top N] [--threads N]
                              [--min-side PX] [--hash-distance N] [--vision-distance X]
                              [--no-vision] [--show-skipped]

Finds photos (or videos) that look the same, even in another size, quality or format.
Give several folders to compare them with each other. Only reads files.

  --videos             compare videos instead of photos
  --all-files          identical files of any kind, without small files, apps, code
                       projects and system folders
  --identical          only byte-for-byte copies: much faster, the match limits don't apply
  --top N              groups to print, 0 = all (default 20)
  --threads N          files read at once (default: all cores, 4 for videos; try 2 for a hard disk)
  --min-side PX        skip files with a shorter side below this (default 200, videos 100)
  --hash-distance N    how different the fingerprints may be, 0-63 (default 8)
  --vision-distance X  photos: how different the confirmed match may be (default 0.35)
  --no-vision          photos: skip the confirmation: faster, more false matches
  --show-skipped       list unreadable and unsupported files, with the reason
"""

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

func runSimilar(_ arguments: [String]) -> Never {
    var options = SimilarOptions()
    var top = 20
    var showSkipped = false
    var folders: [String] = []

    var args = arguments.makeIterator()
    func number<T: LosslessStringConvertible & Comparable>(_ flag: String, atLeast low: T) -> T {
        guard let s = args.next(), let n = T(s), n >= low else { fail("\(flag) needs a number, \(low) or more") }
        return n
    }
    while let a = args.next() {
        switch a {
        case "--videos": options.kinds = [.videos]
        case "--all-files": options.kinds = [.photos, .videos, .others]; options.identicalOnly = true
        case "--identical": options.identicalOnly = true
        case "--top": top = number(a, atLeast: 0)
        case "--threads": options.threads = number(a, atLeast: 1)
        case "--min-side": options.minSide = number(a, atLeast: 1)
        case "--hash-distance": options.maxHashDistance = number(a, atLeast: 0)
        case "--vision-distance": options.maxVisionDistance = number(a, atLeast: 0)
        case "--no-vision": options.useVision = false
        case "--show-skipped": showSkipped = true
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

    let finder = SimilarFinder(options: options)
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
    guard let report = finder.run(folders: folders) else { exit(1) }
    ticker.cancel()
    if showProgress { FileHandle.standardError.write("\r\u{1B}[K".data(using: .utf8)!) }

    printReport(report, kind: options.kinds.last!, identicalOnly: options.identicalOnly, top: top, showSkipped: showSkipped)
    exit(0)
}

private func printReport(_ r: SimilarReport, kind: MediaKind, identicalOnly: Bool, top: Int, showSkipped: Bool) {
    let noun = kind == .photos ? "photos" : kind == .videos ? "videos" : "files"
    let shown = top == 0 ? r.groups[...] : r.groups.prefix(top)
    for (n, g) in shown.enumerated() {
        print("Group \(n + 1): \(g.copies.count + 1) \(noun), \(fmt(g.reclaimable)) in extra copies")
        printFile(g.best, tag: "best", note: "")
        for c in g.copies {
            var note = "identical"
            if !c.identical {
                note = String(format: kind == .photos ? "hash %.0f" : "hash %.1f", c.hashDistance)
                if let v = c.visionDistance { note += String(format: ", vision %.2f", v) }
            }
            printFile(c.file, tag: "copy", note: "  (\(note))")
        }
        print("")
    }
    if shown.count < r.groups.count {
        print("\(r.groups.count - shown.count) more groups, use --top 0 to see all\n")
    }

    if showSkipped {
        printSkipped(r.unreadable, title: "Unreadable")
        printSkipped(r.unsupported, title: "Unsupported format")
    }

    let copies = r.groups.reduce(0) { $0 + $1.copies.count }
    print("\(r.groups.count) groups, \(copies) extra copies, \(fmt(r.groups.reduce(0) { $0 + $1.reclaimable }))")
    print("\(r.compared) \(noun) compared, \(r.candidates) had a quick match")
    let skipped = [
        (r.tooSmall, "too small"), (r.blank, "almost blank"), (r.notDownloaded, "only in iCloud"),
        (r.unreadable.count, "unreadable"), (r.unsupported.count, "in a format macOS can't read"),
    ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
    if !skipped.isEmpty { print("Skipped: " + skipped.joined(separator: ", ")) }
    if !showSkipped && !(r.unreadable.isEmpty && r.unsupported.isEmpty) {
        print("Use --show-skipped to list the unreadable and unsupported files")
    }
    if r.unreadableFolders > 0 {
        print("\(r.unreadableFolders) folders could not be read (grant Full Disk Access to your terminal)")
    }
    if r.visionFailures > 0 {
        print("\(r.visionFailures) photos could not be confirmed by Vision; only identical copies of them are listed")
    }
    if identicalOnly {
        print(String(format: "Time: list %.1f s, read %.1f s, confirm %.1f s", r.scanTime, r.hashTime, r.confirmTime))
        return
    }
    let rate = r.hashTime > 0 ? Double(r.compared) / r.hashTime : 0
    print(String(format: "Time: list %.1f s, read %.1f s (%.\(kind == .photos ? 0 : 1)f \(noun)/s), compare %.1f s, confirm %.1f s",
                 r.scanTime, r.hashTime, rate, r.compareTime, r.confirmTime))
}

private func printSkipped(_ files: [SkippedFile], title: String) {
    if files.isEmpty { return }
    print("\(title): \(files.count)")
    for f in files.sorted(by: { $0.path < $1.path }) {
        print("  \(Paths.withoutDataVolume(f.path))  (\(f.reason))")
    }
    print("")
}

private func printFile(_ p: MediaFile, tag: String, note: String) {
    let library = p.inPhotosLibrary ? "  [Photos library: delete it in Photos]" : ""
    let length = p.duration > 0 ? pad(clock(p.duration), 9) + " " : ""
    print("  \(tag) \(pad(p.width > 0 ? "\(p.width)x\(p.height)" : "", 11)) \(pad(fmt(p.allocated), 9))"
          + " \(length) \(Paths.withoutDataVolume(p.path))\(note)\(library)")
}

/// 75 -> "1:15", 3675 -> "1:01:15"
private func clock(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
                     : String(format: "%d:%02d", s / 60, s % 60)
}
