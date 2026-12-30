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
    var roots: [Entry] { entries.filter { !$0.path.contains("/") } }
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

    func validate() throws {
        guard !entries.isEmpty, entries.count <= Self.maxEntries else {
            throw BoltError("Select between 1 and 50,000 files and folders.")
        }
        var seen = Set<String>()
        var directories = Set<String>()
        var bytes: Int64 = 0
        for item in entries {
            let parts = item.path.components(separatedBy: "/")
            guard item.path.utf8.count <= 900, parts.count <= 64,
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
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255 &&
        !name.contains(":") && !name.contains("/") && !name.contains("\\") &&
        name.rangeOfCharacter(from: .controlCharacters) == nil &&
        name.rangeOfCharacter(from: CharacterSet(charactersIn: "\u{202A}"..."\u{202E}")) == nil
    }
}

struct Selection {
    let manifest: Manifest
    let urls: [String: URL]

    static func scan(_ roots: [URL], check: () throws -> Void = {}) throws -> Selection {
        var entries = [Entry]()
        var urls = [String: URL]()
        func add(_ url: URL, path: String) throws {
            try check()
            guard Manifest.safeName(url.lastPathComponent) else {
                throw BoltError("This item has an unsupported name.")
            }
            guard entries.count < Manifest.maxEntries, path.utf8.count <= 900 else {
                throw BoltError("The selection is too large or deeply nested.")
            }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let kind = info.st_mode & S_IFMT
            guard kind == S_IFDIR || kind == S_IFREG else {
                throw BoltError("Links and special files can’t be sent. Remove “\(url.lastPathComponent)” and try again.")
            }
            let directory = kind == S_IFDIR
            entries.append(Entry(path: path, size: directory ? 0 : info.st_size, directory: directory,
                                 modified: modification(info)))
            if directory {
                let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    try add(child, path: path + "/" + child.lastPathComponent)
                }
            } else {
                urls[path] = url
            }
        }
        for url in roots.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            try add(url, path: url.lastPathComponent)
        }
        let manifest = Manifest(entries: entries)
        try manifest.validate()
        return Selection(manifest: manifest, urls: urls)
    }

    static func modification(_ info: stat) -> Double {
        Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
    }

    func source(_ item: Entry) throws -> FileHandle {
        guard let url = urls[item.path] else { throw BoltError("Missing source file.") }
        let handle = try openFile(url, writing: false)
        try verifySource(handle, item)
        return handle
    }

    func verifySource(_ handle: FileHandle, _ item: Entry) throws {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size == item.size,
              Self.modification(info) == item.modified else {
            throw BoltError("“\(item.path)” changed while sending. Select it again.")
        }
    }
}

private func openFile(_ url: URL, writing: Bool) throws -> FileHandle {
    let flags = (writing ? O_RDWR | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
    let fd = Darwin.open(url.path, flags, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          !writing || (info.st_nlink == 1 && info.st_uid == geteuid()) else {
        Darwin.close(fd)
        throw BoltError("A transfer file is unsafe to open.")
    }
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

final class Destination {
    let manifest: Manifest
    let folder: URL
    let stage: URL
    let payload: URL
    let single: Bool
    let offsets: [String: Int64]
    private let stageLock: FileHandle
    private weak var writer: FileHandle?

    init(_ manifest: Manifest, in folder: URL, capacity: Int64? = nil) throws {
        try manifest.validate()
        self.manifest = manifest
        self.folder = folder.resolvingSymlinksInPath()
        let stage = self.folder.appendingPathComponent(".bolttransfer-" + (try manifest.transferID()) + ".partial")
        self.stage = stage
        let payload = stage.appendingPathComponent("contents")
        self.payload = payload
        stageLock = try Self.lockStage(stage)
        let single = manifest.roots.count == 1
        self.single = single
        try Self.ensureFolder(stage)
        if !single { try Self.ensureFolder(payload) }
        var offsets: [String: Int64] = [:]
        for entry in manifest.entries {
            let target = Self.location(entry, payload: payload, single: single)
            if entry.directory {
                try Self.ensureFolder(target)
            } else {
                var info = stat()
                if lstat(target.path, &info) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
                          info.st_size <= entry.size else { throw BoltError("An unsafe partial file was found.") }
                    offsets[entry.path] = info.st_size
                } else if errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
        }
        self.offsets = offsets
        let needed = manifest.total - offsets.values.reduce(0, +)
        let available = try capacity ?? self.folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity.map(Int64.init)
        guard let available, available >= needed else {
            throw BoltError("Insufficient free space. Choose a disk with at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) available.")
        }
    }

    // Lock the directory itself before inspecting or creating any payload.
    // Closing the descriptor (including on failed init or process exit) releases it.
    private static func lockStage(_ url: URL) throws -> FileHandle {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
        var fd = Darwin.open(url.path, flags)
        if fd < 0 && errno == ENOENT {
            try ensureFolder(url)
            fd = Darwin.open(url.path, flags)
        }
        guard fd >= 0 else {
            if errno == EWOULDBLOCK {
                throw BoltError("Another session is already receiving these files here. Wait for it to finish and retry.")
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try checkStage(url, lock: lock)
        return lock
    }

    // A previous receiver must not act on a new stage at the same path.
    private static func checkStage(_ url: URL, lock: FileHandle) throws {
        var locked = stat(), current = stat()
        guard fstat(lock.fileDescriptor, &locked) == 0, locked.st_uid == geteuid(),
              locked.st_mode & 0o022 == 0, lstat(url.path, &current) == 0,
              locked.st_dev == current.st_dev, locked.st_ino == current.st_ino else {
            throw BoltError("The staging folder was replaced.")
        }
    }

    deinit {
        // A retained writer must never outlive our exclusive access to its stage.
        try? writer?.close()
    }

    private static func location(_ item: Entry, payload: URL, single: Bool) -> URL {
        let relative = item.path.split(separator: "/").dropFirst(single ? 1 : 0).joined(separator: "/")
        return relative.isEmpty ? payload : payload.appendingPathComponent(relative)
    }

    private static func ensureFolder(_ url: URL) throws {
        if mkdir(url.path, 0o700) != 0 && errno != EEXIST {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid(),
              info.st_mode & 0o022 == 0 else { throw BoltError("An unsafe staging folder was found.") }
    }

    func partial(_ item: Entry) throws -> FileHandle {
        try writer?.close()
        try Self.checkStage(stage, lock: stageLock)
        let handle = try openFile(Self.location(item, payload: payload, single: single), writing: true)
        let offset = try handle.seekToEnd()
        guard offset == UInt64(offsets[item.path, default: 0]) else {
            throw BoltError("The partial file changed. Retry this transfer.")
        }
        let remaining = item.size - Int64(offset)
        if remaining > 0 {
            // Reserve blocks where the volume supports it. Never extend EOF
            // until bytes arrive, because EOF is the restart checkpoint.
            var allocation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                      fst_offset: 0, fst_length: remaining, fst_bytesalloc: 0)
            if fcntl(handle.fileDescriptor, F_PREALLOCATE, &allocation) != 0 && errno == ENOSPC {
                throw BoltError("The destination disk is full.")
            }
        }
        writer = handle
        return handle
    }

    func publish() throws -> URL {
        defer { withExtendedLifetime(stageLock) {} }
        try writer?.close()
        try Self.checkStage(stage, lock: stageLock)
        let name = single ? manifest.entries[0].path : "BoltTransfer Files"
        let isDirectory = !single || manifest.entries[0].directory
        if isDirectory {
            let actual = try FileManager.default.subpathsOfDirectory(atPath: payload.path)
            let expected = manifest.entries.dropFirst(single ? 1 : 0).map {
                $0.path.split(separator: "/").dropFirst(single ? 1 : 0).joined(separator: "/")
            }
            guard Set(actual) == Set(expected) else {
                throw BoltError("Unexpected files were found in the staging folder.")
            }
        }
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        for index in 1...10000 {
            let suffix = index == 1 ? "" : " \(index)"
            let filename = stem + suffix + (ext.isEmpty ? "" : "." + ext)
            let url = folder.appendingPathComponent(filename)
            if renamex_np(payload.path, url.path, UInt32(RENAME_EXCL)) == 0 {
                _ = rmdir(stage.path)
                return url
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw BoltError("Choose a folder with fewer matching filenames.")
    }
}
