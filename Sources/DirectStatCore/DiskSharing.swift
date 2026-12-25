import Darwin

/// How much of a file's data is shared with other files on the same disk.
/// Finder's Duplicate makes such clones: they take no extra space until one of
/// them is edited, so deleting one frees nothing.
public struct DiskSharing: Sendable, Equatable {
    struct CloneID: Hashable, Sendable { let device: dev_t; let id: UInt64 }

    /// The same for all files that share all their data.
    let clone: CloneID
    /// Files with this clone ID, on the whole disk.
    let count: Int
    /// Bytes no other file uses.
    let privateBytes: Int64

    init(clone: CloneID, count: Int, privateBytes: Int64) {
        self.clone = clone
        self.count = count
        self.privateBytes = privateBytes
    }

    /// Nil if the disk's format doesn't support clones.
    init?(path: String) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        let wanted = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE) | attrgroup_t(ATTR_CMNEXT_CLONEID)
            | attrgroup_t(ATTR_CMNEXT_CLONE_REFCNT)
        var list = attrlist()
        list.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        list.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
        list.forkattr = wanted
        // Length (4), returned attributes (5 x 4), then the values in the order above.
        var buffer = [UInt8](repeating: 0, count: 64)
        let options = UInt32(FSOPT_ATTR_CMN_EXTENDED) | UInt32(FSOPT_NOFOLLOW)
        let ok = buffer.withUnsafeMutableBytes { getattrlist(path, &list, $0.baseAddress!, $0.count, options) == 0 }
        guard ok else { return nil }
        let read = buffer.withUnsafeBytes { raw -> DiskSharing? in
            guard raw.loadUnaligned(fromByteOffset: 20, as: UInt32.self) & wanted == wanted else { return nil }
            return DiskSharing(
                clone: CloneID(device: st.st_dev, id: raw.loadUnaligned(fromByteOffset: 32, as: UInt64.self)),
                count: Int(raw.loadUnaligned(fromByteOffset: 40, as: UInt32.self)),
                privateBytes: raw.loadUnaligned(fromByteOffset: 24, as: Int64.self))
        }
        guard let read else { return nil }
        self = read
    }

    /// Space that deleting all of `files` gives back.
    public static func freedBytes(deleting files: some Sequence<MediaFile>) -> Int64 {
        var total: Int64 = 0
        var clones: [CloneID: (deleted: Int, count: Int, bytes: Int64)] = [:]
        for f in files {
            guard let s = f.sharing else { total += f.allocated; continue }
            if s.count <= 1 { total += min(s.privateBytes, f.allocated); continue }
            clones[s.clone, default: (0, s.count, f.allocated)].deleted += 1
        }
        // Shared data goes only with the last file that uses it.
        for c in clones.values where c.deleted >= c.count { total += c.bytes }
        return total
    }
}
