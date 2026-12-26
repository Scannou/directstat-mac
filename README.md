<img src="docs/icon.png" width="128" alt="DirectStat icon">

# DirectStat

A disk usage viewer for macOS. See where your disk space went and what is safe to delete, and find duplicate files,
including photos and videos that only look alike.

Native SwiftUI + AppKit, no dependencies.

Status: the latest release is 0.4.0; `main` is working toward 0.4.1. macOS 15 or later (Apple Silicon and Intel).
Downloads are on the [Releases](https://github.com/Scannou/directstat-mac/releases) page.

DirectStat is free and open source (MIT). If it is useful to you, you can
[support it on Ko-fi](https://ko-fi.com/scannou).

![DirectStat showing a folder tree sorted by size with modification dates, cleanup suggestions, and a treemap](docs/screenshot.png)

## Features

- **Folder tree**: sort by size, name, item count or last-modified date
- **Treemap**: files as tiles sized by the space they take, colored by type. Click to select, hover for path and size
- **Cleanup**: finds known space hogs (Xcode DerivedData, app and tool caches, `node_modules`, Docker image,
  iPhone backups, Trash…) and labels them "Safe to delete" or "Review first"
- **Largest Files** and **File Types** lists
- **Duplicate and similar files**: finds copies of any file across folders and drives, photos and videos that look
  alike, and folders worth merging, [see below](#duplicate-and-similar-files)
- **Not in this scan**: on whole-disk scans, shows used space no folder accounts for (snapshots, system, no access)
- **Delete in place**: move one or several items to the Trash, or delete them permanently. Tree and treemap update
  without a rescan
- **Fast**: parallel scanner built on `getattrlistbulk`. Results stay in memory until you quit
- **Notification** when a long scan finishes while you are in another app. Can be turned off in the DirectStat menu
- **Private**: no network access at all. File names and sizes never leave your Mac

Sizes in the folder tree match `du`: space on disk, with hard links counted once. Copies made with Finder's
Duplicate share their data, but each one is counted in full, so deleting one can free less than shown.

## Install

Requires macOS 15 or later.

1. Download the latest `DirectStat-x.y.z.dmg` from [Releases](../../releases), open it, and drag DirectStat onto
   the Applications folder.
2. Open DirectStat. It is signed and notarized by Apple.
3. To scan every folder, turn on DirectStat in **System Settings › Privacy & Security › Full Disk Access**.

**Updating:** replace the app with the new version; Full Disk Access stays on. Only when coming from version 0.3.0 or
older, which weren't signed, remove DirectStat from the Full Disk Access list and add it again.

## Duplicate and similar files

![Duplicate files: groups of identical photos and documents, one copy in each ticked for the Trash, with a warning to be careful and a suggestion to merge two folders](docs/duplicates.png)

Pick what to look for (photos, videos, both, or all files) and where. You can compare several folders or drives with each other.

| Match | Finds | Speed |
|---|---|---|
| **Similar and Identical** | Also copies in another size, quality or format | Opens every file |
| **Identical Only** | Exact copies, byte for byte, in any format, MKV and WebM included. The only choice for All Files | Usually much faster: opens only files that share their size with another one |

Each group lists the best copy first: most pixels, then largest file. Click a preview to compare the group side by
side, tick the copies you don't need, and move them to the Trash. One file of every group always stays. Copies that
share their data on disk aren't counted as space you can free. You can show only one kind of file in the results.

**Similar folders:** if two folders hold mostly the same files, DirectStat suggests merging them. You choose which one
stays. Files it doesn't have yet are copied into it and checked, never over another file; only then the other folder goes
to the Trash, as a whole, so you can put it back. This covers all files in the folder, not only photos and videos.

**Stop** ends a long search early and keeps the matches found so far. Files are read in order of their names, so copies
with similar names are found early.

**All Files** leaves out files under 10 KB and places where a program needs its copies: apps and other packages, hidden
files, code repositories, `node_modules` and similar folders, Ableton projects, and system folders. A project you pick
yourself is searched. Still check that nothing needs a file exactly where it is.

**How similar photos and videos are matched**

- **Photos**: by a perceptual hash, confirmed with Apple's Vision framework
- **Videos**: by ten frames, length and proportions

**Good to know**

- **Check before deleting**: burst shots, fixed-camera recordings and slideshows can match by mistake. Only copies
  marked "Identical" are the same byte for byte
- **Not found**: cropped or rotated photos, trimmed videos, versions with added black bars
- **Skipped**: files that are only in iCloud, very small pictures, and app data in `~/Library` (except cloud drives).
  The similar search also skips formats macOS can't read, such as MKV and WebM
- **Photos libraries**: their photos are compared, but can only be deleted in the Photos app

## Keyboard shortcuts

| Keys | Action |
|---|---|
| ⇧⌘N, ⇧⌘H, ⌘O | Scan the whole disk, the home folder, or a folder you choose |
| ⌘R, ⌘[ | Scan again, go back |
| Delete, ⌥⌘⌫ | Move the selection to the Trash, delete it permanently |
| ⌘+, ⌘-, ⌘↑ | Zoom the treemap in or out, select the parent folder |
| ↑, ↓, Space | Duplicates: select a file, compare its group side by side |
| ←, →, Esc | Compare: previous or next group, back to the list |

## Command line

`directstat-cli` isn't part of the download. Run it from a copy of this repository; it needs Xcode 16 or later, or the
Swift 6 toolchain. It never changes or deletes your files.

```sh
swift run -c release directstat-cli ~ --top 10 --depth 2 --png treemap.png
```

Prints the largest folders, largest files, file types and cleanup suggestions, and saves the treemap as a picture.

```sh
swift run -c release directstat-cli similar ~/Pictures /Volumes/Backup            # photos
swift run -c release directstat-cli similar --videos ~/Movies /Volumes/Backup     # videos
swift run -c release directstat-cli similar --identical ~/Pictures                # exact copies only
swift run -c release directstat-cli similar --all-files ~/Documents ~/Downloads   # exact copies of any file
```

Runs the same search as the app. `--show-skipped` lists files it couldn't read, with the reason. For a hard disk, try
`--threads 2`. `similar --help` shows all options, including the match limits.

## Development

### Build and run

```sh
./scripts/build-app.sh          # creates build/DirectStat.app
open build/DirectStat.app
swift test
```

Needs macOS 15 and Xcode 16 or later (or the Swift 6 toolchain). To scan everything, add `build/DirectStat.app` to
Full Disk Access. macOS forgets it after a rebuild, because the app is ad-hoc signed. With a certificate from Apple it
stays: `SIGN_ID="Developer ID Application" ./scripts/build-app.sh`.

Debug builds (`swift build`, then `.build/debug/DirectStat`) have two extra flags: `--scan <path>` starts a scan on
launch, and `--snapshot out.png --snapshot-after 10` saves a picture of the window and quits.

### Layout

| Path | What |
|---|---|
| `Sources/DirectStatCore` | Scanner, tree model, treemap layout/renderer, cleanup rules, similar photo/video search |
| `Sources/DirectStat` | The Mac app (SwiftUI, with an `NSOutlineView` for the tree) |
| `Sources/directstat-cli` | Command-line version |
| `Tests/DirectStatCoreTests` | Unit tests |
| `site` | The website, published by a push to `main`. Preview: `python3 scripts/build-site.py build/site && open build/site/index.html` |

### Releasing

The `VERSION` file holds the version being developed: the next one to be released.

1. If there are new features, raise the middle number in `VERSION` (for example `0.3.1` → `0.4.0`).
2. In [CHANGELOG.md](CHANGELOG.md), rename `## [Unreleased]` to `## [<version>] - <date>`, open a new empty
   `## [Unreleased]` above it, and update the compare links at the bottom.
3. Push `main` and wait for the CI workflow to pass. It runs the tests and builds the disk image.
4. Tag that commit and push the tag:

   ```sh
   git tag "v$(cat VERSION)"
   git push origin "v$(cat VERSION)"
   ```

   GitHub Actions checks that the tag matches `VERSION` and has a changelog section, runs the tests, builds a
   universal (Apple Silicon + Intel) app, signs it, has Apple notarize it, and publishes a release with `DirectStat-x.y.z.dmg` and its SHA-256.
   The release notes are the changelog section, the install steps and the commits since the previous tag;
   `scripts/release-notes.sh v<version>` prints the first and last part.
5. Set `VERSION` to the next version (for example `0.4.0` → `0.4.1`), so development builds carry the new number.
   Update both versions in the "Status" line at the top of this file, and commit.

To build the same disk image locally: `./scripts/package-release.sh` (output in `dist/`). It is signed and notarized
only if `SIGN_ID` and `NOTARY_PROFILE` are set, as explained at the top of the script.

Signing on GitHub needs five repository secrets (Settings › Secrets and variables › Actions). Without them a release
stops before it builds anything.

| Secret | What |
|---|---|
| `DEVELOPER_ID_APP_P12_BASE64` | "Developer ID Application" certificate with its key, exported as `.p12`, in Base64 |
| `P12_PASSWORD` | The password of that file |
| `NOTARY_KEY_P8_BASE64` | App Store Connect API key (`.p8`), in Base64 |
| `NOTARY_KEY_ID`, `NOTARY_ISSUER` | The key's ID and its issuer |

## License

MIT. See [LICENSE](LICENSE).
