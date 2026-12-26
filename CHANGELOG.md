# Changelog

What changed in each release of DirectStat. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/). Each release's page on GitHub
carries its section from here plus the list of its commits. Releases before
0.3.0 are described on the [Releases](https://github.com/Scannou/directstat-mac/releases)
page only.

## [Unreleased]

## [0.4.0] - 2026-12-26

Finds duplicates of any file, merges folders with the same files, and is now signed and notarized by Apple.

### Added

- Duplicates of any file: "All Files" finds identical copies of everything, not only
  photos and videos. It leaves out files under 10 KB and places where copies are needed:
  apps, code and Ableton projects, and system folders. A warning above the results
  reminds you that other programs may need theirs too. On the command line:
  `directstat-cli similar --all-files`.
- Similar photos and videos: choose to look for only photos, only videos or both.
- Similar photos and videos: "Identical Only" finds just byte-for-byte copies.
  It is usually much faster, and also covers video formats macOS can't play. On the
  command line: `directstat-cli similar --identical`.
- Similar photos and videos: click a preview, or press Space, to compare the files
  of a group side by side. The arrow keys move between groups.
- Similar photos and videos: a progress bar for the whole search. "Stop" ends it
  early and shows the matches found so far.
- Similar photos and videos: show only photos or only videos in the results. Buttons
  and "Move to Trash" act only on what is shown.
- A notification when a scan or search finishes while you are in another app. Turn it
  off on the progress screen or in the DirectStat menu.
- Similar photos and videos: suggests folders that hold mostly the same files, and
  merges them into the one you choose. Files are never overwritten, and the other
  folder goes to the Trash as a whole.
- About DirectStat shows when it was built, the license, and links to the website and
  to Ko-fi.
- "Remove All" clears the list of folders to compare.

### Changed

- DirectStat is now signed and notarized by Apple: it opens without a detour through
  System Settings, and keeps Full Disk Access after an update. When coming from an
  older version, remove it from the Full Disk Access list once and add it again.
- Similar photos and videos: results are a compact list with aligned columns
  and each file's last-modified date. Locations start with the drive's name.

### Fixed

- Similar photos and videos: copies that share their data on disk, such as those
  made with Finder's Duplicate, no longer count as space you can free. All sizes
  are now the size on disk.

## [0.3.0] - 2026-12-25

Finds similar photos and videos, and has a new start screen that keeps
everything in one window.

### Added

- Similar photos and videos: finds copies that look the same in another size,
  quality or format, across folders and drives. Compare them side by side, tick
  the extra ones and move them to the Trash. One file of every group always
  stays, and files in a Photos library can't be ticked.
- Buttons to tick all identical or all similar copies. Look through the similar
  ones first: burst shots and recordings from a fixed camera can match too.
- Command line: `directstat-cli similar` runs the same search for photos, or for
  videos with `--videos`. `--show-skipped` lists the files it couldn't read.
- Start screen: shows free space, says when Full Disk Access is missing, and
  scans a folder dropped on it.
- Results stay in memory until you quit: go back and open them again without a
  rescan.

### Changed

- Everything happens in one window. Folder pickers and confirmations are attached
  to it.
- A whole-disk scan shows a progress bar.
- Closing the window no longer quits the app: click the Dock icon to bring it
  back, or press ⌘Q to quit.
- "Rescan" is now called "Scan Again" (⌘R).

[Unreleased]: https://github.com/Scannou/directstat-mac/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/Scannou/directstat-mac/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/Scannou/directstat-mac/compare/v0.2.1...v0.3.0
