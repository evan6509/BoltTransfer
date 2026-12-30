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

    func validate(check: () throws -> Void = {}) throws {
        guard !entries.isEmpty, entries.count <= Self.maxEntries else {
            throw BoltError("Select between 1 and 50,000 files and folders.")
        }
        var seen = Set<String>()
        var directories = Set<String>()
        var bytes: Int64 = 0
        for item in entries {
            try check()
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

struct Destination {
    let manifest: Manifest
    let folder: URL
    let stage: URL
    let payload: URL
    let single: Bool
    let offsets: [String: Int64]
    private let check: () throws -> Void

    init(_ manifest: Manifest, in folder: URL, capacity: Int64? = nil, check: @escaping () throws -> Void = {}) throws {
        try manifest.validate(check: check)
        self.check = check
        self.manifest = manifest
        self.folder = folder.resolvingSymlinksInPath()
        let stage = self.folder.appendingPathComponent(".bolttransfer-" + (try manifest.transferID()) + ".partial")
        self.stage = stage
        let payload = stage.appendingPathComponent("contents")
        self.payload = payload
        let single = manifest.roots.count == 1
        self.single = single
        try check()
        try Self.ensureFolder(stage)
        if !single {
            try check()
            try Self.ensureFolder(payload)
        }
        var offsets: [String: Int64] = [:]
        for entry in manifest.entries {
            try check()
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
        try check()
        let needed = manifest.total - offsets.values.reduce(0, +)
        let available = try capacity ?? self.folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity.map(Int64.init)
        guard let available, available >= needed else {
            throw BoltError("Insufficient free space. Choose a disk with at least \(ByteCountFormatter.string(fromByteCount: needed, countStyle: .file)) available.")
        }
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
        try check()
        let handle = try openFile(Self.location(item, payload: payload, single: single), writing: true)
        let offset = try handle.seekToEnd()
        guard offset == UInt64(offsets[item.path, default: 0]) else {
            throw BoltError("The partial file changed. Retry this transfer.")
        }
        let remaining = item.size - Int64(offset)
        if remaining > 0 {
            try check()
            // Reserve blocks where the volume supports it. Never extend EOF
            // until bytes arrive, because EOF is the restart checkpoint.
            var allocation = fstore_t(fst_flags: UInt32(F_ALLOCATEALL), fst_posmode: F_PEOFPOSMODE,
                                      fst_offset: 0, fst_length: remaining, fst_bytesalloc: 0)
            if fcntl(handle.fileDescriptor, F_PREALLOCATE, &allocation) != 0 && errno == ENOSPC {
                throw BoltError("The destination disk is full.")
            }
        }
        return handle
    }

    private func validatePayload() throws {
        let unexpected = BoltError("Unexpected files were found in the staging folder.")
        var expected = Set<String>()
        var directories = [payload]
        for item in manifest.entries.dropFirst(single ? 1 : 0) {
            try check()
            let url = Self.location(item, payload: payload, single: single)
            guard expected.insert(url.path).inserted else { throw unexpected }
            if item.directory { directories.append(url) }
        }

        // Read one name at a time so even a single wide folder can be interrupted.
        // Only descend into directories listed in the manifest.
        for url in directories {
            try check()
            let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard let directory = fdopendir(fd) else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                Darwin.close(fd)
                throw error
            }
            defer { closedir(directory) }
            let prefix = url.path + "/"
            while true {
                errno = 0
                guard let entry = readdir(directory) else {
                    if errno != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    break
                }
                let length = Int(entry.pointee.d_namlen)
                let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                    String(bytes: $0.prefix(length), encoding: .utf8)
                }
                guard let name else { throw unexpected }
                if name == "." || name == ".." { continue }
                try check()
                guard expected.remove(prefix + name) != nil else { throw unexpected }
            }
        }
        guard expected.isEmpty else { throw unexpected }
    }

    func publish() throws -> URL {
        try check()
        let name = single ? manifest.entries[0].path : "BoltTransfer Files"
        let isDirectory = !single || manifest.entries[0].directory
        if isDirectory { try validatePayload() }
        let ext = isDirectory ? "" : (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        for index in 1...10000 {
            let suffix = index == 1 ? "" : " \(index)"
            let filename = stem + suffix + (ext.isEmpty ? "" : "." + ext)
            let url = folder.appendingPathComponent(filename)
            try check()
            if renamex_np(payload.path, url.path, UInt32(RENAME_EXCL)) == 0 {
                _ = rmdir(stage.path)
                return url
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        throw BoltError("Choose a folder with fewer matching filenames.")
    }
}
