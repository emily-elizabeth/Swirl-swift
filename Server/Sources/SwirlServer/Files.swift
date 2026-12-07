import Foundation
import Crypto

/// RFC 2 §4.1 file types.
enum FileType: Int {
    case file = 0
    case directory = 1
    case uploads = 2
    case dropBox = 3
}

struct FileEntry {
    let path: String
    let type: FileType
    let size: Int64
    let created: Date
    let modified: Date

    var listingFields: [String] {
        [path, String(type.rawValue), String(size), WiredDate.string(created), WiredDate.string(modified)]
    }
}

/// Maps Wired paths ("/Uploads/foo.zip") onto the files directory, and keeps
/// per-folder metadata (folder type, comments) in hidden `.wired` folders,
/// the way the original server did.
final class FileStore {
    let root: URL
    let showDotFiles: Bool
    private let metadataName = ".wired"

    init(root: URL, showDotFiles: Bool) {
        self.root = root.standardizedFileURL
        self.showDotFiles = showDotFiles
    }

    // MARK: Paths

    /// The components of a path. It is split at every "/" byte, the way the
    /// file system does it. Splitting a String by Character would miss a "/"
    /// that forms one Character with a combining mark next to it, and with it
    /// whatever follows, a ".." for example.
    static func components(of path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/")).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Whether a file name starts with a dot, by its first byte like the file system sees it.
    private static func isDotName(_ name: String) -> Bool {
        name.utf8.first == UInt8(ascii: ".")
    }

    /// The metadata folder, in any case: the volume may not tell them apart.
    private func isMetadataName(_ name: String) -> Bool {
        name.caseInsensitiveCompare(metadataName) == .orderedSame
    }

    /// Code points an HFS+ volume skips when it compares names. With one of
    /// them in front, ".wired" or a dot-file is still found, under a name
    /// that doesn't start with a dot.
    private static let skippedByHFS: [ClosedRange<UInt32>] = [0x200C...0x200F, 0x202A...0x202E, 0x206A...0x206F, 0xFEFF...0xFEFF]

    private static func withoutSkippedCodePoints(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter { scalar in
            !skippedByHFS.contains { $0.contains(scalar.value) }
        }))
    }

    /// Normalizes a client path to "/a/b". Returns nil for paths that try to
    /// climb out of the files directory or reach hidden metadata.
    func normalize(_ path: String) -> String? {
        var components: [String] = []
        for c in Self.components(of: path) {
            if c == "." { continue }
            if c == ".." { return nil }
            let seen = Self.withoutSkippedCodePoints(c)
            if isMetadataName(seen) { return nil }
            if Self.isDotName(seen) && !showDotFiles { return nil }
            if c.utf8.contains(0) { return nil }
            // URL drops a byte order mark from the start of a name, so the
            // name on disk would not be the one that was checked.
            if c.unicodeScalars.contains("\u{FEFF}") { return nil }
            components.append(c)
        }
        return "/" + components.joined(separator: "/")
    }

    func url(for normalizedPath: String) -> URL {
        var url = root
        for c in Self.components(of: normalizedPath) { url.appendPathComponent(c) }
        return url
    }

    /// Normalizes and resolves in one step; throws 520 for unusable paths.
    func resolve(_ path: String) throws -> (path: String, url: URL) {
        guard let p = normalize(path) else { throw WiredError(.fileNotFound) }
        return (p, url(for: p))
    }

    static func parent(of path: String) -> String {
        "/" + components(of: path).dropLast().joined(separator: "/")
    }

    static func name(of path: String) -> String {
        components(of: path).last ?? ""
    }

    static func join(_ dir: String, _ name: String) -> String {
        dir == "/" ? "/" + name : dir + "/" + name
    }

    /// A key that is equal for two URLs that may name the same file in an
    /// existing folder. Symlinks in the folder's path are resolved, and the
    /// result is case-folded and normalized, because a volume can ignore case
    /// and Unicode normalization (the macOS default does both). On a volume
    /// that doesn't, two different files can share a key.
    static func collisionKey(for url: URL) -> String {
        let folder = url.deletingLastPathComponent().resolvingSymlinksInPath().path
        return (folder + "/" + url.lastPathComponent)
            .folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping
    }

    // MARK: Existence

    func exists(_ url: URL) -> (exists: Bool, isDirectory: Bool) {
        var isDir: ObjCBool = false
        let e = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return (e, isDir.boolValue)
    }

    /// Whether two URLs name the same entry of the same folder, as two
    /// spellings of one name do on a volume that ignores case. Two hard links
    /// to one file are the same item but not the same entry. False also when
    /// the volume doesn't tell.
    static func isSameEntry(_ a: URL, _ b: URL) -> Bool {
        func identifier(_ url: URL) -> (any NSCopying & NSSecureCoding & NSObjectProtocol)? {
            try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        }
        func same(_ a: URL, _ b: URL) -> Bool {
            guard let first = identifier(a), let second = identifier(b) else { return false }
            return first.isEqual(second)
        }
        // The name as the folder has it, whichever spelling the URL uses.
        func nameOnDisk(_ url: URL) -> [UInt8]? {
            (try? url.resourceValues(forKeys: [.nameKey]).name).map { Array($0.utf8) }
        }
        guard same(a, b), same(a.deletingLastPathComponent(), b.deletingLastPathComponent()),
              let first = nameOnDisk(a), let second = nameOnDisk(b) else { return false }
        return first == second
    }

    // MARK: Folder types

    func folderType(of url: URL) -> FileType {
        let typeURL = url.appendingPathComponent(metadataName).appendingPathComponent("type")
        guard let s = try? String(contentsOf: typeURL, encoding: .utf8),
              let n = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)),
              let t = FileType(rawValue: n), t != .file else { return .directory }
        return t
    }

    func setFolderType(_ type: FileType, of url: URL) throws {
        let meta = url.appendingPathComponent(metadataName)
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        let typeURL = meta.appendingPathComponent("type")
        if type == .directory {
            try? FileManager.default.removeItem(at: typeURL)
        } else {
            try "\(type.rawValue)\n".write(to: typeURL, atomically: true, encoding: .utf8)
        }
    }

    func type(of url: URL) -> FileType {
        exists(url).isDirectory ? folderType(of: url) : .file
    }

    /// Paths of every folder from the root down to `path` (optionally including it).
    private func ancestors(of path: String, includingSelf: Bool) -> [String] {
        let parts = Self.components(of: path)
        let n = includingSelf ? parts.count : max(0, parts.count - 1)
        return (0..<n).map { "/" + parts[0...$0].joined(separator: "/") }
    }

    /// The outermost drop box that `path` lies inside (or is, when `includingSelf`).
    func dropBox(containing path: String, includingSelf: Bool) -> String? {
        ancestors(of: path, includingSelf: includingSelf).first { folderType(of: url(for: $0)) == .dropBox }
    }

    /// True if `path` lies inside (or is, when `includingSelf`) a drop box.
    func isInDropBox(_ path: String, includingSelf: Bool) -> Bool {
        dropBox(containing: path, includingSelf: includingSelf) != nil
    }

    /// RFC 2 §4.1: "upload" covers uploads and drop box folders (and their
    /// subfolders); "upload-anywhere" is needed everywhere else.
    func canUpload(into dir: String, privileges: Privileges) -> Bool {
        if privileges.has(.uploadAnywhere) { return true }
        guard privileges.has(.upload) else { return false }
        return ancestors(of: dir, includingSelf: true).contains {
            let t = folderType(of: url(for: $0))
            return t == .uploads || t == .dropBox
        }
    }

    // MARK: Comments

    private func commentsURL(forItemAt url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent(metadataName).appendingPathComponent("comments")
    }

    /// The comments of a folder's items are kept in one file, in the original
    /// server's format: `name FS comment GS` for each item. Version 1.0 of
    /// this server ended each record with RS instead. Every writer ends the
    /// last record too, so the file's last byte tells which it is; the other
    /// byte may then be part of a comment.
    private func readComments(_ file: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        let separator = data.last == Wired.RS ? Wired.RS : Wired.GS
        var result: [String: String] = [:]
        for record in data.split(separator: separator) {
            let parts = record.split(separator: Wired.FS, maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            // Version 1.0 could store an FS in a comment. It would be a field of its own in a 402.
            let comment = parts[1].map { $0 == Wired.FS ? Wired.SP : $0 }
            result[String(decoding: parts[0], as: UTF8.self)] = String(decoding: comment, as: UTF8.self)
        }
        return result
    }

    private func writeComments(_ comments: [String: String], to file: URL) throws {
        if comments.isEmpty {
            try? FileManager.default.removeItem(at: file)
            return
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var data = Data()
        for (name, comment) in comments.sorted(by: { $0.key < $1.key }) {
            data.append(contentsOf: Array(name.utf8)); data.append(Wired.FS)
            data.append(contentsOf: Array(comment.utf8)); data.append(Wired.GS)
        }
        try data.write(to: file, options: .atomic)
    }

    func comment(for url: URL) -> String {
        readComments(commentsURL(forItemAt: url))[url.lastPathComponent] ?? ""
    }

    func setComment(_ comment: String, for url: URL) throws {
        let name = url.lastPathComponent
        // A separator in the name can't be stored; one in the comment would
        // end the record early and start another, for some other item. The
        // original server reads the file as C strings, which end at a NUL.
        let unstorable: Set<UInt8> = [Wired.FS, Wired.GS, Wired.RS, 0]
        guard !name.utf8.contains(where: unstorable.contains) else { throw WiredError(.commandFailed) }
        let text = String(decoding: comment.utf8.map { unstorable.contains($0) ? Wired.SP : $0 }, as: UTF8.self)
        let file = commentsURL(forItemAt: url)
        var comments = readComments(file)
        comments[name] = text.isEmpty ? nil : text
        try writeComments(comments, to: file)
    }

    /// Carries a comment along when an item is moved or renamed.
    func moveComment(from: URL, to: URL) {
        let c = comment(for: from)
        guard !c.isEmpty else { return }
        try? setComment("", for: from)
        try? setComment(c, for: to)
    }

    func removeComment(for url: URL) {
        try? setComment("", for: url)
    }

    // MARK: Listings

    private func visibleChildren(of url: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        return names.filter { name in
            if isMetadataName(name) { return false }
            if Self.isDotName(name) && !showDotFiles { return false }
            return true
        }
    }

    /// The attributes of the item at `url`, or of what it points to if it is a
    /// symlink: files and folders linked into the share are served like any
    /// other. A link that can't be followed keeps its own attributes and so
    /// shows up as a file. The original server does both.
    private static func attributes(of url: URL) -> [FileAttributeKey: Any]? {
        // realpath and not URL.resolvingSymlinksInPath, which shortens
        // /private/tmp to /tmp and so ends on a link again.
        guard let target = realpath(url.path, nil) else {
            return try? FileManager.default.attributesOfItem(atPath: url.path)
        }
        defer { free(target) }
        return try? FileManager.default.attributesOfItem(atPath: String(cString: target))
    }

    /// `viewDropBoxes` is false for a client that may not look into drop boxes;
    /// a drop box then counts as holding nothing.
    func entry(path: String, url: URL, viewDropBoxes: Bool) -> FileEntry? {
        guard let attrs = Self.attributes(of: url) else { return nil }
        let modified = attrs[.modificationDate] as? Date ?? Date(timeIntervalSince1970: 0)
        let created = attrs[.creationDate] as? Date ?? modified
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        if isDir {
            let type = folderType(of: url)
            let count = type == .dropBox && !viewDropBoxes ? 0 : visibleChildren(of: url).count
            return FileEntry(path: path, type: type, size: Int64(count), created: created, modified: modified)
        }
        return FileEntry(path: path, type: .file, size: (attrs[.size] as? NSNumber)?.int64Value ?? 0,
                         created: created, modified: modified)
    }

    func list(path: String, viewDropBoxes: Bool) -> [FileEntry] {
        let dirURL = url(for: path)
        return visibleChildren(of: dirURL)
            .compactMap {
                entry(path: FileStore.join(path, $0), url: dirURL.appendingPathComponent($0), viewDropBoxes: viewDropBoxes)
            }
            // RFC 2 §7.4.4 says "sorted by filename, descending"; clients sort
            // for themselves, so we send a stable alphabetical order.
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// How many levels below a folder a recursive listing goes, as on the
    /// original server (WD_FILES_MAX_LEVEL).
    static let maximumListingDepth = 20

    /// Everything below `path`, each folder followed by what is in it. What
    /// is in a drop box is left out unless `includeDropBoxes`.
    func listRecursive(path: String, includeDropBoxes: Bool) -> [FileEntry] {
        var result: [FileEntry] = []
        /// `above` are the folders on the way down to `dir`, by their real paths.
        func walk(_ dir: String, level: Int, above: [String]) {
            for entry in list(path: dir, viewDropBoxes: includeDropBoxes) {
                result.append(entry)
                guard entry.type != .file, level < Self.maximumListingDepth,
                      includeDropBoxes || entry.type != .dropBox else { continue }
                // A folder that a link leads back up to is not gone into again.
                let real = url(for: entry.path).resolvingSymlinksInPath().path
                if above.contains(real) { continue }
                walk(entry.path, level: level + 1, above: above + [real])
            }
        }
        walk(path, level: 1, above: [url(for: path).resolvingSymlinksInPath().path])
        return result
    }

    func search(_ query: String, includeDropBoxes: Bool, limit: Int = 1000) -> [FileEntry] {
        var results: [FileEntry] = []
        var stack: [String] = ["/"]
        while let dir = stack.popLast(), results.count < limit {
            let dirURL = url(for: dir)
            for name in visibleChildren(of: dirURL) {
                let path = FileStore.join(dir, name)
                let childURL = dirURL.appendingPathComponent(name)
                let (_, isDir) = exists(childURL)
                if name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil,
                   let e = entry(path: path, url: childURL, viewDropBoxes: includeDropBoxes) {
                    results.append(e)
                    if results.count >= limit { break }
                }
                if isDir {
                    if !includeDropBoxes && folderType(of: childURL) == .dropBox { continue }
                    // Don't follow symlinked folders, to avoid cycles.
                    if (try? childURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
                    stack.append(path)
                }
            }
        }
        return results
    }

    /// Total number of files and bytes, for the 200 Server Information message.
    func statistics() -> (count: Int, size: Int64) {
        var count = 0
        var size: Int64 = 0
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                     options: [.skipsHiddenFiles]) else { return (0, 0) }
        for case let url as URL in e {
            // What is in a drop box isn't counted, as in the original server:
            // the totals go to everyone, even before login.
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true, folderType(of: url) == .dropBox {
                e.skipDescendants()
                continue
            }
            guard let v = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true else { continue }
            count += 1
            size += Int64(v.fileSize ?? 0)
        }
        return (count, size)
    }

    func freeSpace(at url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    // MARK: Checksums

    /// The "Wired checksum": SHA-1 of the first megabyte, as lowercase hex.
    static func wiredChecksum(of url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = Insecure.SHA1()
        var remaining = Wired.checksumLength
        while remaining > 0 {
            guard let chunk = try? handle.read(upToCount: min(65536, remaining)), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
            remaining -= chunk.count
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func size(of url: URL) -> Int64 {
        (attributes(of: url)?[.size] as? NSNumber)?.int64Value ?? 0
    }
}
