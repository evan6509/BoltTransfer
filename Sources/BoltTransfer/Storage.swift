import Foundation
import CryptoKit
import Darwin

struct Entry: Codable, Equatable {
    let path: String
    let size: Int64
    let directory: Bool
    let modified: Double
}

struct Manifest: Codable, Equatable {
    let entries: [Entry]
    static let maxEntries = 50_000
    static let maxComponents = 64
    static let maxPathBytes = 900
    static let maxNameBytes = 255
    var roots: [Entry] { entries.filter { !$0.path.unicodeScalars.contains("/") } }
    var files: [Entry] { entries.filter { !$0.directory } }
    var total: Int64 { entries.reduce(0) { $0 + $1.size } }
    var title: String { roots.count == 1 ? entries[0].path : "\(roots.count) items" }

    // Stable across restarts when the same files are selected. The ID locates
    // partial bytes only. It is never used as proof of their contents.
    func transferID() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(self)).map { String(format: "%02x", $0) }.joined()
    }

    func validate(check: () throws -> Void = {}) throws {
        guard !entries.isEmpty, entries.count <= Self.maxEntries else {
            throw BoltError("Select between 1 and 50,000 files and folders.")
        }
        var seen = Set<String>()
        var directories = Set<String>()
        var bytes: Int64 = 0
        for item in entries {
            try check()
            // A leading combining mark can share a Swift Character with the preceding
            // slash. Split at the POSIX separator and keep empty components for rejection.
            let parts = item.path.unicodeScalars.split(
                separator: "/", maxSplits: Self.maxComponents, omittingEmptySubsequences: false
            ).map(String.init)
            guard item.path.utf8.count <= Self.maxPathBytes, parts.count <= Self.maxComponents,
                  parts.allSatisfy(Self.safeName), item.size >= 0, item.size <= Int64.max - bytes,
                  !item.directory || item.size == 0, item.modified.isFinite else {
                throw BoltError("The selection includes an unsafe path or invalid file size.")
            }
            if parts.count > 1, !directories.contains(parts.dropLast().joined(separator: "/")) {
                throw BoltError("A file has no matching parent folder.")
            }
            guard seen.insert(item.path.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))).inserted else {
                throw BoltError("Two items have the same name. Rename one before sending.")
            }
            if item.directory { directories.insert(item.path) }
            bytes += item.size
        }
    }

    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= maxNameBytes &&
        !name.unicodeScalars.contains { $0 == ":" || $0 == "/" || $0 == "\\" } &&
        name.rangeOfCharacter(from: .controlCharacters) == nil &&
        name.rangeOfCharacter(from: CharacterSet(charactersIn: "\u{202A}"..."\u{202E}")) == nil
    }
}

struct Selection {
    // Keep filesystem identity and precise timestamps out of the wire manifest and resume ID.
    private struct Source {
        let url: URL
        let entry: Entry
        let device: dev_t
        let inode: ino_t
        let modified: timespec
        let changed: timespec

        func matches(_ info: stat) -> Bool {
            info.st_mode & S_IFMT == S_IFREG && info.st_size == entry.size &&
            info.st_dev == device && info.st_ino == inode &&
            info.st_mtimespec.tv_sec == modified.tv_sec && info.st_mtimespec.tv_nsec == modified.tv_nsec &&
            info.st_ctimespec.tv_sec == changed.tv_sec && info.st_ctimespec.tv_nsec == changed.tv_nsec
        }
    }

    let manifest: Manifest
    private let sources: [String: Source]

    static func scan(_ roots: [URL], maxEntries: Int = Manifest.maxEntries,
                     check: () throws -> Void = {}) throws -> Selection {
        try check()
        let tooLarge = BoltError("The selection is too large or deeply nested.")
        let limit = min(maxEntries, Manifest.maxEntries)
        guard roots.count <= limit else { throw tooLarge }
        // Reserve entries on discovery, including roots and siblings still waiting to be visited.
        var remaining = limit - roots.count
        var entries = [Entry]()
        var sources = [String: Source]()
        func add(_ url: URL, path: String, depth: Int) throws {
            try check()
            guard Manifest.safeName(url.lastPathComponent) else {
                throw BoltError("This item has an unsupported name.")
            }
            guard path.utf8.count <= Manifest.maxPathBytes else { throw tooLarge }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG else {
                throw BoltError("Links and special files can’t be sent. Remove “\(url.lastPathComponent)” and try again.")
            }
            let directory = kind == S_IFDIR
            let entry = Entry(path: path, size: directory ? 0 : info.st_size, directory: directory,
                              modified: modification(info))
            entries.append(entry)
            if directory {
                var names = [String]()
                let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                try forEachChild(in: fd) { name in
                    try check()
                    guard depth < Manifest.maxComponents, remaining > 0 else { throw tooLarge }
                    remaining -= 1
                    names.append(name)
                }
                names.sort()
                for name in names {
                    try add(url.appendingPathComponent(name, isDirectory: false),
                            path: path + "/" + name, depth: depth + 1)
                }
            } else {
                sources[path] = Source(url: url, entry: entry, device: info.st_dev, inode: info.st_ino,
                                       modified: info.st_mtimespec, changed: info.st_ctimespec)
            }
        }
        for url in roots.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try add(url, path: url.lastPathComponent, depth: 1)
        }
        let manifest = Manifest(entries: entries)
        try manifest.validate()
        return Selection(manifest: manifest, sources: sources)
    }

    static func modification(_ info: stat) -> Double {
        Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    func source(_ item: Entry) throws -> FileHandle {
        guard let source = sources[item.path] else { throw BoltError("Missing source file.") }
        let handle = try openFile(source.url.path, access: .read).handle
        try verifySource(handle, item)
        return handle
    }

    func verifySource(_ handle: FileHandle, _ item: Entry) throws {
        // An open descriptor can still refer to the original file after its path is replaced.
        var info = stat()
        guard let source = sources[item.path], source.entry == item,
              fstat(handle.fileDescriptor, &info) == 0, source.matches(info),
              lstat(source.url.path, &info) == 0, source.matches(info) else {
            throw BoltError("“\(item.path)” changed while sending. Select it again.")
        }
    }
}

// Takes ownership of the descriptor. Read one name at a time so checks can stop early.
private func forEachChild(in fd: Int32, visit: (String) throws -> Void) throws {
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard let directory = fdopendir(fd) else {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        Darwin.close(fd)
        throw error
    }
    defer { closedir(directory) }
    while true {
        errno = 0
        guard let entry = readdir(directory) else {
            if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        let length = Int(entry.pointee.d_namlen)
        let name = withUnsafeBytes(of: &entry.pointee.d_name) {
            String(bytes: $0.prefix(length), encoding: .utf8)
        }
        guard let name else { throw BoltError("This item has an unsupported name.") }
        if name != "." && name != ".." { try visit(name) }
    }
}

private enum FileAccess { case read, resume, create }
private let partialChanged = BoltError("The partial file changed. Retry this transfer.")

private func openFile(_ path: String, in directory: Int32 = AT_FDCWD, access: FileAccess) throws -> (handle: FileHandle, info: stat) {
    let noFollow = directory == AT_FDCWD ? O_NOFOLLOW : O_NOFOLLOW_ANY
    var flags = noFollow | O_CLOEXEC | O_NONBLOCK
    switch access {
    case .read: flags |= O_RDONLY
    case .resume: flags |= O_RDWR
    case .create: flags |= O_RDWR | O_CREAT | O_EXCL
    }
    let fd = Darwin.openat(directory, path, flags, 0o600)
    guard fd >= 0 else {
        if (access == .resume && errno == ENOENT) || (access == .create && errno == EEXIST) {
            throw partialChanged
        }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          access == .read || (info.st_nlink == 1 && info.st_uid == geteuid()) else {
        Darwin.close(fd)
        throw BoltError("A transfer file is unsafe to open.")
    }
    return (FileHandle(fileDescriptor: fd, closeOnDealloc: true), info)
}

private struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    func matchesRegularFile(_ path: String, in directory: Int32) -> Bool {
        var info = stat()
        return fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 &&
            info.st_mode & S_IFMT == S_IFREG && Self(info) == self
    }
}

private struct StagedVersion: Equatable {
    let identity: FileIdentity
    let mode: mode_t
    let owner: uid_t
    let links: nlink_t
    let size: off_t
    let modified: Int
    let modifiedNanos: Int
    let changed: Int
    let changedNanos: Int
    let generation: UInt32?

    init(_ file: FileHandle, item: Entry) throws {
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_size == item.size else {
            throw BoltError("An unsafe or incomplete staged file was found.")
        }
        self.init(fd: file.fileDescriptor, info: info)
    }

    init(fd: Int32, info: stat) {
        self.init(info, generation: Self.writeGeneration(fd))
    }

    private init(_ info: stat, generation: UInt32?) {
        identity = FileIdentity(info)
        mode = info.st_mode
        owner = info.st_uid
        links = info.st_nlink
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNanos = info.st_mtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNanos = info.st_ctimespec.tv_nsec
        self.generation = generation
    }

    func matches(_ path: String, in directory: Int32) -> Bool {
        var info = stat()
        guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return false }
        return Self(info, generation: Self.writeGeneration(directory, path: path)) == self
    }

    // Unlike st_gen, this counts data changes. A missing or zero value (e.g.
    // a mapped file) cannot establish that the verified bytes are unchanged.
    private static func writeGeneration(_ fd: Int32, path: String? = nil) -> UInt32? {
        var attrs = attrlist()
        attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_GEN_COUNT)
        var result = (length: UInt32(0), returned: attribute_set_t(), generation: UInt32(0))
        let size = MemoryLayout.size(ofValue: result)
        let status: Int32
        if let path {
            status = getattrlistat(fd, path, &attrs, &result, size, UInt(FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW_ANY))
        } else {
            status = fgetattrlist(fd, &attrs, &result, size, UInt32(FSOPT_ATTR_CMN_EXTENDED))
        }
        guard status == 0, result.returned.commonattr & UInt32(ATTR_CMN_GEN_COUNT) != 0,
              result.generation != 0 else { return nil }
        return result.generation
    }
}

final class Destination {
    private static let payloadName = "contents"
    let manifest: Manifest
    let folder: URL
    let stage: URL
    let payload: URL
    let single: Bool
    let offsets: [String: Int64]
    private let checkpoints: [String: StagedVersion]
    private let folderHandle: FileHandle
    private let resolvedFolderPath: String
    private let stageLock: (handle: FileHandle, identity: FileIdentity)
    private let check: () throws -> Void
    private weak var writer: FileHandle?
    private var directories = [String: FileIdentity]()
    private var verified = [String: (version: StagedVersion, digest: Data)]()

    init(_ manifest: Manifest, in folder: URL, capacity: Int64? = nil, check: @escaping () throws -> Void = {}) throws {
        try manifest.validate(check: check)
        self.check = check
        self.manifest = manifest
        self.folder = folder.resolvingSymlinksInPath()
        // Foundation can retain /var and /tmp aliases in the user-facing URL.
        // Resolve them once before requiring link-free lookups of the chosen folder.
        guard let resolved = realpath(self.folder.path, nil) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { free(resolved) }
        self.resolvedFolderPath = String(cString: resolved)
        let folderFD = Darwin.open(resolved, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard folderFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        self.folderHandle = FileHandle(fileDescriptor: folderFD, closeOnDealloc: true)
        let single = manifest.roots.count == 1
        self.single = single
        // The first validated entry is a root. Older receivers treated any further path
        // without a standalone slash Character as another root and staged the whole batch.
        // Keep that incompatible tree untouched, even if a previous retry added files.
        let changedLayout = single && manifest.entries.dropFirst().contains { !$0.path.contains("/" as Character) }
        let suffix = changedLayout ? "-unicode" : ""
        let stageName = ".bolttransfer-\(try manifest.transferID())\(suffix).partial"
        self.stage = self.folder.appendingPathComponent(stageName, isDirectory: true)
        let payloadIsDirectory = !single || manifest.entries[0].directory
        self.payload = stage.appendingPathComponent(Self.payloadName, isDirectory: payloadIsDirectory)
        try check()
        let available = try capacity ?? self.folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity.map(Int64.init)
        func requireSpace(_ needed: Int64) throws {
            guard let available, available >= needed else {
                throw BoltError("Insufficient free space. Choose a disk with at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) available.")
            }
        }
        var needed = manifest.total
        // Reject an undersized fresh destination before creating its lock directory.
        if try Self.folderIdentity(stageName, in: folderFD) == nil { try requireSpace(needed) }
        try check()
        let stageLock = try Self.lockStage(stageName, in: folderFD)
        let stageFD = stageLock.handle.fileDescriptor
        self.stageLock = stageLock
        var checkpoints = [String: StagedVersion]()
        // Another receiver may have saved a checkpoint since the space check.
        // Inspect the locked payload, skipping the tree only if its root folder is absent.
        if try !payloadIsDirectory || Self.folderIdentity(Self.payloadName, in: stageFD) != nil {
            for entry in manifest.entries {
                try check()
                let target = Self.location(entry, single: single)
                if entry.directory {
                    _ = try Self.folderIdentity(target, in: stageFD)
                    continue
                }
                var info = stat()
                if fstatat(stageFD, target, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
                          info.st_size <= entry.size else { throw BoltError("An unsafe partial file was found.") }
                    // Read the write generation from the inspected inode and close
                    // the descriptor before inspecting the next checkpoint.
                    let (file, opened) = try openFile(target, in: stageFD, access: .read)
                    defer { try? file.close() }
                    guard FileIdentity(opened) == FileIdentity(info) else { throw partialChanged }
                    checkpoints[entry.path] = StagedVersion(fd: file.fileDescriptor, info: info)
                    needed -= min(entry.size, Self.allocatedBytes(info) ?? info.st_size)
                } else if errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        self.checkpoints = checkpoints
        self.offsets = checkpoints.mapValues(\.size)
        try check()
        try requireSpace(needed)
        try checkStage()
        if !single { try createDirectory(Self.payloadName) }
        for entry in manifest.entries where entry.directory {
            try check()
            try createDirectory(Self.location(entry, single: single))
        }
        try check()
    }

    // Lock the directory itself before inspecting or creating any payload.
    // Closing the descriptor (including on failed init or process exit) releases it.
    private static func lockStage(_ name: String, in folder: Int32) throws -> (handle: FileHandle, identity: FileIdentity) {
        let identity = try ensureFolder(name, in: folder)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
        let fd = Darwin.openat(folder, name, flags)
        guard fd >= 0 else {
            if errno == EWOULDBLOCK {
                throw BoltError("Another session is already receiving these files here. Wait for it to finish and retry.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, FileIdentity(info) == identity, try folderIdentity(name, in: folder) == identity else {
            throw BoltError("A staging folder was replaced.")
        }
        return (lock, identity)
    }

    deinit {
        // A retained writer must never outlive our exclusive access to its stage.
        try? writer?.close()
    }

    private static func allocatedBytes(_ info: stat) -> Int64? {
        // Darwin counts allocated blocks in 512-byte units, including reservations past EOF.
        // If the count falls short of EOF, holes can hide reservations. Budget for
        // the unwritten suffix and let writes allocate it to avoid duplicate reservations.
        let (bytes, overflow) = info.st_blocks.multipliedReportingOverflow(by: Int64(S_BLKSIZE))
        guard !overflow, bytes >= info.st_size else { return nil }
        return bytes
    }

    private static func location(_ item: Entry, single: Bool) -> String {
        guard single else { return payloadName + "/" + item.path }
        // Replace only the root name, preserving the first slash and everything after it.
        return payloadName + String(item.path.unicodeScalars.drop(while: { $0 != "/" }))
    }

    private static func folderIdentity(_ path: String, in directory: Int32) throws -> FileIdentity? {
        var info = stat()
        guard fstatat(directory, path, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return try checkedFolder(info)
    }

    private static func checkedFolder(_ info: stat) throws -> FileIdentity {
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0 else { throw BoltError("An unsafe staging folder was found.") }
        return FileIdentity(info)
    }

    private static func ensureFolder(_ name: String, in directory: Int32) throws -> FileIdentity {
        if mkdirat(directory, name, 0o700) != 0 && errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard let identity = try folderIdentity(name, in: directory) else { throw POSIXError(.ENOENT) }
        return identity
    }

    private func checkStage() throws {
        var current = stat(), original = stat()
        guard fstatat(AT_FDCWD, resolvedFolderPath, &current, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              fstat(folderHandle.fileDescriptor, &original) == 0,
              FileIdentity(current) == FileIdentity(original),
              try Self.folderIdentity(stage.lastPathComponent, in: folderHandle.fileDescriptor) == stageLock.identity else {
            throw BoltError("A staging folder was replaced.")
        }
    }

    // Pin the checked parent until the operation finishes. O_NOFOLLOW_ANY rejects
    // links anywhere between the locked stage and that parent in the open itself.
    private func openDirectory(_ path: String) throws -> (fd: Int32, info: stat) {
        guard let identity = directories[path] else { throw BoltError("A staging folder is missing.") }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        let fd = Darwin.openat(stageLock.handle.fileDescriptor, path, flags)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var info = stat()
        guard fstat(fd, &info) == 0, (try? Self.checkedFolder(info)) == identity else {
            Darwin.close(fd)
            throw BoltError("A staging folder was replaced.")
        }
        return (fd, info)
    }

    private func withParent<T>(of path: String, _ body: (Int32, String) throws -> T) throws -> T {
        // POSIX treats every slash as a separator, even inside a grapheme cluster.
        let scalars = path.unicodeScalars
        guard let slash = scalars.lastIndex(of: "/") else {
            return try body(stageLock.handle.fileDescriptor, path)
        }
        let fd = try openDirectory(String(scalars[..<slash])).fd
        defer { Darwin.close(fd) }
        return try body(fd, String(scalars[scalars.index(after: slash)...]))
    }

    private func createDirectory(_ path: String) throws {
        let identity = try withParent(of: path) { parent, name in try Self.ensureFolder(name, in: parent) }
        directories[path] = identity
    }

    func partial(_ item: Entry) throws -> FileHandle {
        try writer?.close()
        try checkStage()
        try check()
        let path = Self.location(item, single: single)
        // An inspected zero-byte checkpoint is distinct from a missing file.
        let checkpoint = checkpoints[item.path]
        let (handle, info) = try withParent(of: path) { parent, name in
            try openFile(name, in: parent, access: checkpoint == nil ? .create : .resume)
        }
        let offset = try handle.seekToEnd()
        guard offset == (checkpoint?.size ?? 0), offset == info.st_size,
              checkpoint == nil || StagedVersion(fd: handle.fileDescriptor, info: info) == checkpoint,
              FileIdentity(info).matchesRegularFile(path, in: stageLock.handle.fileDescriptor) else {
            throw partialChanged
        }
        if let allocated = Self.allocatedBytes(info), allocated < item.size {
            try check()
            // F_PEOFPOSMODE appends to the physical allocation. Logical EOF stays the checkpoint.
            var allocation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                      fst_offset: 0, fst_length: item.size - allocated, fst_bytesalloc: 0)
            if fcntl(handle.fileDescriptor, F_PREALLOCATE, &allocation) != 0 && errno == ENOSPC {
                throw BoltError("The destination disk is full.")
            }
        }
        writer = handle
        return handle
    }

    func verify(_ file: FileHandle, item: Entry, expected: Data, digest: (FileHandle, Entry) throws -> Data) throws {
        try check()
        try file.synchronize()
        try check()
        let version = try StagedVersion(file, item: item)
        try file.seek(toOffset: 0)
        let actual = try digest(file, item)
        try check()
        let target = Self.location(item, single: single)
        try checkStage()
        guard try StagedVersion(file, item: item) == version,
              version.identity.matchesRegularFile(target, in: stageLock.handle.fileDescriptor) else {
            throw BoltError("A staged file changed during verification.")
        }
        guard actual == expected else {
            try file.truncate(atOffset: 0)
            throw BoltError("SHA-256 verification failed. Retry to resend the damaged file.")
        }
        verified[item.path] = (version, actual)
    }

    private func reopenVerified(_ item: Entry) throws -> FileHandle {
        let target = Self.location(item, single: single)
        let stageFD = stageLock.handle.fileDescriptor
        guard let proof = verified[item.path], proof.version.identity.matchesRegularFile(target, in: stageFD) else {
            throw BoltError("A verified file is missing or was replaced.")
        }
        let file = try openFile(target, in: stageFD, access: .read).handle
        guard try StagedVersion(file, item: item) == proof.version else {
            throw BoltError("A staged file changed after verification.")
        }
        return file
    }

    private struct CheckedTree {
        let files: [Entry]
        var folders = [(path: String, version: StagedVersion)]()
    }

    private func validatePayload(rehash: (FileHandle, Entry) throws -> Data) throws -> CheckedTree {
        var tree = CheckedTree(files: manifest.files)
        // Finish any slow fallback reads before the final tree and version
        // checks. Never hold open more than one payload file at a time.
        for item in tree.files {
            try check()
            guard verified[item.path]?.version.generation == nil else { continue }
            let file = try reopenVerified(item)
            defer { try? file.close() }
            guard try rehash(file, item) == verified[item.path]?.digest else {
                throw BoltError("A staged file changed after verification.")
            }
        }
        // Enumerate only the directories we created or accepted, without following
        // replacements or recursing into unexpected entries.
        try check()
        try checkStage()
        let unexpected = BoltError("Unexpected files were found in the staging folder.")
        var expected = Set<String>()
        for item in manifest.entries.dropFirst(single ? 1 : 0) {
            try check()
            guard expected.insert(Self.location(item, single: single)).inserted else { throw unexpected }
        }
        func enumerate(_ path: String) throws {
            try check()
            let (fd, info) = try openDirectory(path)
            tree.folders.append((path, StagedVersion(fd: fd, info: info)))
            do { try check() } catch { Darwin.close(fd); throw error }
            try forEachChild(in: fd) { name in
                try check()
                guard expected.remove(path + "/" + name) != nil else { throw unexpected }
            }
        }
        // Check the payload root first so it will be revisited last.
        if !single || manifest.entries[0].directory { try enumerate(Self.payloadName) }
        for path in directories.keys where path != Self.payloadName { try enumerate(path) }
        guard expected.isEmpty else { throw unexpected }
        for item in tree.files {
            try check()
            try reopenVerified(item).close()
        }
        return tree
    }

    private func recheckVersions(_ tree: CheckedTree) throws {
        // Revisit the earliest files and listings last, even when the manifest
        // groups them separately. Rename cannot snapshot a whole tree, so a
        // local writer can still race an entry's last metadata lookup.
        let stageFD = stageLock.handle.fileDescriptor
        let changed = BoltError("The staged files changed before publication.")
        let count = max(tree.files.count, tree.folders.count)
        // Poll in batches and again before the final file and root lookups.
        let batchSize = 8
        for index in (0..<count).reversed() {
            if index == count - 1 || index == 0 || (index + 1).isMultiple(of: batchSize) { try check() }
            if index < tree.files.count {
                let item = tree.files[index]
                let path = Self.location(item, single: single)
                guard verified[item.path]?.version.matches(path, in: stageFD) == true else { throw changed }
            }
            if index < tree.folders.count {
                let (path, version) = tree.folders[index]
                guard version.matches(path, in: stageFD) else { throw changed }
            }
        }
    }

    private static func collisionName(_ name: String, isDirectory: Bool, index: Int) -> String {
        let suffix = " \(index)"
        let budget = Manifest.maxNameBytes - suffix.utf8.count
        var ext = isDirectory ? "" : (name as NSString).pathExtension
        var stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension

        // Keep the extension unless it crowds out the last whole character of the stem.
        let stemLimit = budget - (ext.isEmpty ? 0 : 1 + ext.utf8.count)
        while stem.utf8.count > stemLimit && stem.count > 1 { stem.removeLast() }
        if stem.utf8.count > budget { stem = isDirectory ? "Folder" : "File" }
        let extensionLimit = max(0, budget - stem.utf8.count - 1)
        while ext.utf8.count > extensionLimit { ext.removeLast() }
        return stem + suffix + (ext.isEmpty ? "" : "." + ext)
    }

    func publish(beforeRename: () throws -> Void = {}, rehash: (FileHandle, Entry) throws -> Data) throws -> URL {
        defer { withExtendedLifetime(self) {} }
        try writer?.close()
        let name = single ? manifest.entries[0].path : "BoltTransfer Files"
        guard !name.unicodeScalars.contains("/") else { throw BoltError("The destination name is unsafe.") }
        let isDirectory = !single || manifest.entries[0].directory
        let folderFD = folderHandle.fileDescriptor
        for index in 1...10000 {
            try check()
            let filename = index == 1 ? name : Self.collisionName(name, isDirectory: isDirectory, index: index)
            // Skip known collisions cheaply. RENAME_EXCL still decides races.
            var info = stat()
            if fstatat(folderFD, filename, &info, AT_SYMLINK_NOFOLLOW) == 0 { continue }
            let tree = try validatePayload(rehash: rehash)
            // Release the potentially large arrays after the rename attempt.
            defer { withExtendedLifetime(tree) {} }
            try recheckVersions(tree)
            try checkStage()
            try beforeRename()
            // An exclusive rename commits the transfer, even if cancellation follows.
            if renameatx_np(stageLock.handle.fileDescriptor, Self.payloadName, folderFD, filename, UInt32(RENAME_EXCL)) == 0 {
                let stageName = stage.lastPathComponent
                if (try? Self.folderIdentity(stageName, in: folderFD)) == stageLock.identity {
                    _ = unlinkat(folderFD, stageName, AT_REMOVEDIR)
                }
                return folder.appendingPathComponent(filename, isDirectory: isDirectory)
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw BoltError("Choose a folder with fewer matching filenames.")
    }
}
