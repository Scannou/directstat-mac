import DirectStatCore
import SwiftUI

struct StartView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var similar: SimilarModel
    @State private var dropping = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                diskSection
                if model.accessMissing { AccessNotice() }
                VStack(spacing: 0) {
                    homeRow
                    Divider().padding(.leading, 54)
                    folderRow
                    Divider().padding(.leading, 54)
                    similarRow
                }
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
            }
            .frame(maxWidth: 680)
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            guard let folder = Folders.among(urls).first else { return false }
            model.scan(.folder(folder))
            return true
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping { Rectangle().strokeBorder(Color.accentColor, lineWidth: 3).allowsHitTesting(false) }
        }
    }

    private var diskSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let v = model.disk {
                let free = Double(v.available) / Double(max(v.total, 1))
                BigNumber(kicker: v.name, number: "\(Fmt.bytes(v.available)) free",
                          detail: "\(Fmt.bytes(v.used)) used of \(Fmt.bytes(v.total))")
                Bar(fraction: 1 - free, color: free < 0.1 ? .red : .blue)
                    .accessibilityElement()
                    .accessibilityLabel("Disk \(Int(((1 - free) * 100).rounded())) percent full")
            }
            HStack(spacing: 12) {
                let done = model.session(.disk)
                Button { model.scan(.disk) } label: {
                    Text(done == nil ? "Scan \(model.diskName)" : "Scan Again").fontWeight(.semibold).padding(.horizontal, 6)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                if let done {
                    Button("Show Results") { model.showResults(.disk) }
                    Text("Scanned at \(Fmt.time(done.finishedAt))").font(.callout).foregroundStyle(.secondary)
                }
            }
            .controlSize(.extraLarge)
            .padding(.top, 4)
        }
    }

    private var homeRow: some View {
        let done = model.session(.home)
        return StartRow(icon: "house", title: "Home folder",
                        detail: done.map { "Scanned at \(Fmt.time($0.finishedAt))" } ?? "Everything in your user folder",
                        showResults: done == nil ? nil : { model.showResults(.home) }) {
            Button { model.scan(.home) } label: { Text("Scan").frame(minWidth: 64) }
                .accessibilityLabel("Scan home folder")
        }
    }

    private var folderRow: some View {
        let done = model.session(.folder)
        return StartRow(icon: "folder", title: "Another folder",
                        detail: done.map { "\(model.name(of: $0.target)), scanned at \(Fmt.time($0.finishedAt))" }
                            ?? "Or drop a folder anywhere on this window",
                        showResults: done.map { d in { model.showResults(d.target) } }) {
            Button { model.chooseFolder() } label: { Text("Choose…").frame(minWidth: 64) }
                .accessibilityLabel("Choose another folder")
        }
    }

    private var similarRow: some View {
        StartRow(icon: "doc.on.doc", title: "Duplicate and similar files",
                 detail: similar.finishedText
                     ?? "Copies of any file, and photos and videos that look alike",
                 showResults: similar.finishedAt == nil ? nil : { model.showResults(.similar) }) {
            Button { model.openSimilarSetup() } label: { Text("Find…").frame(minWidth: 64) }
                .accessibilityLabel("Find duplicate and similar files")
        }
    }
}

private struct StartRow<Action: View>: View {
    let icon: String
    let title: String
    let detail: String
    let showResults: (() -> Void)?
    @ViewBuilder let action: Action

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 18)).foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 15, weight: .medium))
                Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if let showResults { Button("Show Results", action: showResults) }
            action
        }
        .controlSize(.large)
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

private struct AccessNotice: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 18)).foregroundStyle(.orange)
            Text(model.accessRequested
                 ? "Turn on DirectStat under Full Disk Access, then come back here."
                 : "DirectStat can't read some folders yet, so scans will miss files.")
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(model.accessRequested ? "Check Again" : "Open System Settings") {
                if model.accessRequested { model.checkAccess() } else { model.openFullDiskAccessSettings() }
            }
            .controlSize(.large)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Full Disk Access")
    }
}

// MARK: - Shared with the scanning screen

/// Large figure with a line above it and a note on the right.
struct BigNumber: View {
    let kicker: String
    let number: String
    let detail: String

    var body: some View {
        HStack(alignment: .lastTextBaseline, spacing: 24) {
            VStack(alignment: .leading, spacing: 2) {
                Text(kicker).font(.system(size: 15)).foregroundStyle(.secondary)
                Text(number).font(.system(size: 44, weight: .bold)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
            }
            Spacer(minLength: 0)
            Text(detail).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

struct Bar: View {
    /// 0...1
    let fraction: Double
    let color: Color

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Rectangle().fill(.quaternary)
                Rectangle().fill(color).frame(width: geo.size.width * min(max(fraction, 0), 1))
            }
            .clipShape(Capsule())
        }
        .frame(height: 14)
    }
}

enum Folders {
    /// The folders among dropped items. Files are left out.
    static func among(_ urls: [URL]) -> [String] {
        urls.filter { url in
            var isDir: ObjCBool = false
            return url.isFileURL && FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }.map(\.path)
    }
}

// MARK: - Scanning

struct ScanningView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var similar: SimilarModel
    let target: Target

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch target {
            case .similar: similarProgress
            case .disk:
                let used = model.disk?.used ?? 0
                BigNumber(kicker: "Scanning \(model.diskName)", number: Fmt.bytes(model.progress.bytes),
                          detail: used > 0 ? "of \(Fmt.bytes(used)) used" : "")
                if used > 0 {
                    let fraction = min(Double(model.progress.bytes) / Double(used), 1)
                    Bar(fraction: fraction, color: .blue)
                        .accessibilityElement()
                        .accessibilityLabel("Scan progress")
                        .accessibilityValue("\(Int(fraction * 100)) percent")
                }
                pathLine(Paths.display(model.progress.currentPath))
            case .home, .folder:
                BigNumber(kicker: "Scanning \(model.name(of: target))",
                          number: "\(Fmt.bytes(model.progress.bytes)) so far", detail: "")
                pathLine(Paths.display(model.progress.currentPath))
            }
            stopButton
                .keyboardShortcut(.cancelAction)
                .controlSize(.extraLarge)
                .padding(.top, 4)
            NotifyToggle()
        }
        .frame(maxWidth: 680)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var similarProgress: some View {
        let p = similar.progress
        let media = similar.searching.media.name()
        BigNumber(kicker: p.isStopping ? "Stopping: checking what was found so far"
                      : similar.searching.identicalOnly ? "Looking for identical \(media)" : "Comparing \(media)",
                  number: p.fraction == nil ? "Listing files…"
                      : "\(Fmt.count(p.itemsRead)) of \(Fmt.count(p.itemsTotal)) files",
                  detail: p.fraction.map { "\(Int($0 * 100))%" } ?? "")
        Bar(fraction: p.fraction ?? 0, color: .blue)
            .accessibilityElement()
            .accessibilityLabel("Search progress")
            .accessibilityValue("\(Int((p.fraction ?? 0) * 100)) percent")
        switch p.stage {
        case .scanning, .hashing: pathLine(Paths.display(p.currentPath))
        case .comparing, .confirming:
            pathLine(p.total > 0 ? "\(p.stage.rawValue): \(Fmt.count(p.done)) of \(Fmt.count(p.total))" : "\(p.stage.rawValue)…")
        }
    }

    @ViewBuilder private var stopButton: some View {
        // Nothing can be found while files are only being listed.
        if target == .similar, similar.progress.fraction != nil {
            HStack(spacing: 16) {
                Button("Stop") { similar.stop() }
                    // A second click skips the matches that aren't confirmed yet.
                    .disabled(similar.progress.isStopping && similar.progress.stage != .confirming)
                Text("Shows the matches found so far. To discard them, go back.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        } else {
            Button("Cancel") { model.goBack() }
        }
    }

    private func pathLine(_ text: String) -> some View {
        // A space keeps the line's height while there is no path yet.
        Text(text.isEmpty ? " " : text)
            .font(.callout).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
    }
}
