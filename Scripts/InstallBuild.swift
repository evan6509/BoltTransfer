import Foundation

// Run from dist with a private staging directory on the same volume.
let pending = CommandLine.arguments[1]
let app = "BoltTransfer.app"
let zip = "BoltTransfer.zip"
let newApp = "\(pending)/\(app)"

func kind(_ path: String) -> mode_t? {
    var status = stat()
    if lstat(path, &status) == 0 { return status.st_mode & S_IFMT }
    if errno == ENOENT { return nil }
    perror(path)
    exit(1)
}

func bundleID(_ bundle: String) -> String? {
    struct Info: Decodable { let CFBundleIdentifier: String }
    let fd = open("\(bundle)/Contents/Info.plist", O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    var status = stat()
    guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
          let data = try? file.readToEnd() else { return nil }
    return try? PropertyListDecoder().decode(Info.self, from: data).CFBundleIdentifier
}

// The previous signature may be invalid precisely because of stale resources.
let previous = kind(app)
if let previous {
    guard previous == S_IFDIR, let id = bundleID(app), id == bundleID(newApp) else {
        fputs("Refusing to replace an unrecognized or linked \(app)\n", stderr)
        exit(1)
    }
}
if let type = kind(zip), type != S_IFREG {
    fputs("Refusing to replace a non-regular \(zip)\n", stderr)
    exit(1)
}

// A swap keeps the old app in staging until the archive has been installed.
let flags = UInt32(previous == nil ? RENAME_EXCL : RENAME_SWAP)
guard renamex_np(newApp, app, flags) == 0 else {
    perror(app)
    exit(1)
}
if rename("\(pending)/\(zip)", zip) != 0 {
    perror(zip)
    if renamex_np(app, newApp, flags) != 0 {
        perror("Restoring \(app)")
        fputs("Retaining dist/\(pending) for recovery\n", stderr)
        exit(2)
    }
    exit(1)
}
