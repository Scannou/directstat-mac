import AppKit
import DirectStatCore
import SwiftUI

/// Pairs of folders that hold mostly the same files, with the choice of which
/// one to keep.
struct FolderPairs: View {
    @EnvironmentObject var model: SimilarModel

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                Text("Merging copies what is missing into the folder you choose, then moves the other one to the Trash. Files are never overwritten.")
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                ForEach(model.folders) { pair in
                    HStack(alignment: .top, spacing: 0) {
                        side(pair.first, other: pair.second)
                        Divider()
                        side(pair.second, other: pair.first)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 16)
        }
    }

    private func side(_ side: SimilarFolders.Side, other: SimilarFolders.Side) -> some View {
        let canMerge = FolderMerge.canRemove(other.path)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(.blue)
                Text((side.path as NSString).lastPathComponent)
                    .font(.system(size: 15, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button { NSWorkspace.shared.open(URL(fileURLWithPath: side.path)) } label: { Image(systemName: "arrow.up.forward.square") }
                    .buttonStyle(.borderless)
                    .help("Open in Finder")
                    .accessibilityLabel("Open \((side.path as NSString).lastPathComponent) in Finder")
            }
            Text(Paths.location(side.path))
                .font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                .help(Paths.withoutDataVolume(side.path))
            Text("\(Fmt.count(side.count)) \(model.searched.media.name()), \(Fmt.bytes(side.bytes))")
                .monospacedDigit().padding(.top, 6)
            Text(side.shared == side.count ? "All have a match in the other folder"
                 : "\(Fmt.count(side.shared)) have a match in the other folder, \(Fmt.count(side.count - side.shared)) are only here")
                .monospacedDigit().foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Button("Keep This Folder…") { model.merge(other.path, into: side.path) }
                .controlSize(.large)
                .disabled(!canMerge)
                .help(canMerge ? "Merge the other folder into this one"
                      : "The other one is a drive or a standard folder, which can't be removed")
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
}

/// Shown above the list when there is something to merge.
struct FolderSuggestion: View {
    @EnvironmentObject var model: SimilarModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "folder.fill.badge.questionmark").foregroundStyle(.blue)
            Text(model.folders.count == 1 ? "Two folders hold mostly the same files."
                 : "\(Fmt.count(model.folders.count)) pairs of folders hold mostly the same files.")
            Button("Review and Merge…") { model.showFolders() }.buttonStyle(.link)
            Spacer()
        }
        .padding(.horizontal, 22)
        .frame(height: 36)
        .background(Color.blue.opacity(0.12))
    }
}

extension SimilarModel {
    /// Looks at both folders, asks with the exact numbers, then merges.
    func merge(_ source: String, into target: String) {
        guard !isBusy, !MainWindow.hasSheet else { return }
        let merge = FolderMerge(source: source, into: target)
        startMerging(merge, "Comparing the folders…")
        Task.detached(priority: .userInitiated) {
            let result = Result { try merge.plan() }
            await MainActor.run {
                self.endMerging()
                switch result {
                case .success(let plan): self.confirm(merge, plan)
                case .failure(let e): self.report(e, cancelled: merge.isCancelled)
                }
            }
        }
    }

    private func confirm(_ merge: FolderMerge, _ plan: FolderMerge.Plan) {
        func files(_ n: Int) -> String { n == 1 ? "1 file" : "\(Fmt.count(n)) files" }
        let source = Paths.location(plan.source), target = Paths.location(plan.target)
        var lines: [String] = []
        if plan.copied > 0 {
            var line = "• \(files(plan.copied)) (\(Fmt.bytes(plan.copiedBytes))) not there yet: copied. Smaller or converted versions count as separate files."
            if plan.renamed > 0 { line += " \(files(plan.renamed)) with a name that is taken: a number is added." }
            lines.append(line)
        }
        if plan.alreadyThere > 0 { lines.append("• \(files(plan.alreadyThere)) already there, byte for byte: nothing to do.") }
        let alert = NSAlert()
        alert.messageText = "Merge into “\((plan.target as NSString).lastPathComponent)”?"
        alert.informativeText = "Kept: \(target)\nTo the Trash: \(source)\n\n" + lines.joined(separator: "\n")
            + "\n\nThe second folder goes to the Trash only after every file is safely in the first. You can put it back from there."
        alert.addButton(withTitle: "Merge")
        alert.addButton(withTitle: "Cancel")
        MainWindow.present(alert) { [weak self] confirmed in
            if confirmed { self?.run(merge, plan) }
        }
    }

    private func run(_ merge: FolderMerge, _ plan: FolderMerge.Plan) {
        guard !isBusy else { return }
        startMerging(merge, "Merging the folders…")
        Task.detached(priority: .userInitiated) {
            let result = Result { try merge.run(plan) { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) } }
            await MainActor.run {
                self.endMerging()
                switch result {
                case .success:
                    self.folderIsGone(plan.source)
                    let a = NSAlert()
                    a.messageText = "The folders are merged"
                    a.informativeText = "\(Paths.location(plan.source)) is in the Trash. Scan again to compare the files that are now in \(Paths.location(plan.target))."
                    MainWindow.present(a)
                case .failure(let e): self.report(e, cancelled: merge.isCancelled)
                }
            }
        }
    }

    private func report(_ error: Error, cancelled: Bool) {
        if cancelled { return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "Couldn't merge the folders"
        a.informativeText = ((error as? FolderMerge.Problem)?.reason ?? error.localizedDescription)
            + "\n\nNo folder was removed, and no file was changed."
        MainWindow.present(a)
    }
}
