import Foundation
import CryptoKit

enum Request {
    case pair(name: String, code: String)
    case receive(name: String, manifest: Manifest)
    case benchmark(name: String)
}

enum Decision {
    case allow, save(URL), deny
}

enum TransferOperation {
    case send([URL]), receive, benchmark
    var outgoing: Bool {
        if case .receive = self { return false }
        return true
    }
}

struct Status {
    var label: String
    var completed: Int64 = 0
    var total: Int64 = 0
    var rate: Double = 0
    var detail: String = ""
}

struct DeliveryUnconfirmed: LocalizedError {
    var errorDescription: String? {
        "The receiving Mac may have saved the files. Check its history or destination folder before sending again."
    }
}

enum ReceiptWarning: String, Codable {
    case missing, sendFailed
}

struct Outcome {
    let title: String
    let peer: String
    let bytes: Int64
    let rate: Double
    let elapsed: Double
    let destination: URL?
    let benchmark: Bool
    let resumed: Int64
    var receiptWarning: ReceiptWarning?
}

struct Hello: Codable {
    static let transport = "tcp-tls-1"
    let name: String
    let transports: [String]
    let benchmark: Bool

    static func decode(_ data: Data) throws -> Hello {
        let hello = try JSONDecoder().decode(Hello.self, from: data)
        guard hello.transports.contains(transport) else { throw BoltError("Incompatible transport.") }
        guard Manifest.safeName(hello.name) else { throw BoltError("Invalid device name.") }
        return hello
    }
}

private struct Offer: Codable {
    let id: String
    let manifest: Manifest
}

final class Session {
    static let testSize: Int64 = 1 << 30
    private let wire: Wire
    private let name: String
    private let uptime: () -> TimeInterval
    private let ask: (Request) throws -> Decision
    private let update: (Status) -> Void
    private var peer = ""
    private var start: TimeInterval = 0
    private var last: TimeInterval = 0
    private var activeTime: TimeInterval = 0
    private var resumed: Int64 = 0
    private var now: TimeInterval { uptime() }

    init(wire: Wire, name: String, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         ask: @escaping (Request) throws -> Decision, update: @escaping (Status) -> Void) {
        self.wire = wire
        self.name = name
        self.uptime = uptime
        self.ask = ask
        self.update = update
    }

    func run(_ operation: TransferOperation) throws -> Outcome {
        defer { wire.cancel() }
        do {
            update(Status(label: "Connecting securely…"))
            let code = try wire.start()
            let benchmark: Bool
            if operation.outgoing {
                if case .benchmark = operation { benchmark = true } else { benchmark = false }
                try wire.put(.hello, Hello(name: name, transports: [Hello.transport], benchmark: benchmark))
                let reply = try Hello.decode(wire.read(.hello))
                guard reply.transports == [Hello.transport], reply.benchmark == benchmark else {
                    throw BoltError("Incompatible transport.")
                }
                peer = reply.name
            } else {
                let hello = try Hello.decode(wire.read(.hello))
                peer = hello.name
                benchmark = hello.benchmark
                try wire.put(.hello, Hello(name: name, transports: [Hello.transport], benchmark: benchmark))
            }
            guard case .allow = try ask(.pair(name: peer, code: code)) else {
                throw BoltError("Pairing declined.")
            }
            update(Status(label: "Waiting for \(peer) to confirm…"))
            try wire.signal(.paired)
            try wire.expect(.paired)
            start = now
            if benchmark { return try measure(sending: operation.outgoing) }
            if case .send(let urls) = operation {
                update(Status(label: "Preparing files…"))
                let selection = try Selection.scan(urls, check: wire.check)
                let manifest = selection.manifest
                try sendOffer(manifest)
                return try transfer(manifest, selection: selection, destination: nil)
            }
            update(Status(label: "Waiting for file list…"))
            let offer: Offer = try wire.get(.offer)
            try offer.manifest.validate(check: wire.check)
            guard try offer.id == offer.manifest.transferID() else { throw BoltError("File list mismatch.") }
            try wire.check()
            guard case .save(let folder) = try ask(.receive(name: peer, manifest: offer.manifest)) else {
                throw BoltError("Transfer declined.")
            }
            try wire.check()
            update(Status(label: "Checking destination…"))
            let destination = try Destination(offer.manifest, in: folder, check: wire.check)
            try wire.signal(.accept)
            return try transfer(offer.manifest, selection: nil, destination: destination)
        } catch {
            if error is DeliveryUnconfirmed || error is PeerFailure { throw error }
            // A transport timeout already closed the wire. Don't start another send.
            guard (try? wire.check()) != nil else { throw error }
            let message = (error as? BoltError)?.message ?? "The other Mac couldn’t complete the transfer."
            try? wire.send(.failure, Data(message.utf8.prefix(1024)))
            throw error
        }
    }

    // The receiver needs no more input after a directory-only offer or the last digest.
    // Even a failed send completion can't rule out delivery of that frame.
    private func exchange(canPublish: Bool, _ operation: () throws -> Void) throws {
        do { try operation() }
        catch {
            guard canPublish, !(error is PeerFailure) else { throw error }
            throw DeliveryUnconfirmed()
        }
    }

    private func sendOffer(_ manifest: Manifest) throws {
        // Encoding and the local control-frame limit can fail before any bytes are submitted.
        let data = try JSONEncoder().encode(Offer(id: manifest.transferID(), manifest: manifest))
        guard data.count <= TCPWire.controlLimit else {
            throw BoltError("Too many items in this transfer. Try a smaller selection.")
        }
        try wire.check()
        try exchange(canPublish: manifest.entries.allSatisfy(\.directory)) {
            try wire.send(.offer, data)
            update(Status(label: "Waiting for approval…", total: manifest.total, detail: manifest.title))
            try wire.expect(.accept)
        }
    }

    private func transfer(_ manifest: Manifest, selection: Selection?, destination: Destination?) throws -> Outcome {
        start = now
        var completed: Int64 = 0
        let total = manifest.total
        update(Status(label: "Starting transfer…", total: total))
        let files = manifest.files
        for (index, item) in files.enumerated() {
            try wire.check()
            if let selection {
                try sendFile(item, selection: selection, completed: completed, total: total, isLast: index == files.count - 1)
            } else if let destination {
                try receiveFile(item, destination: destination, completed: completed, total: total)
            }
            completed += item.size
        }
        var result: URL?
        var receiptWarning: ReceiptWarning?
        // Once publish() succeeds or the sender receives .done, a lost
        // acknowledgment must never prompt a retry of the saved files.
        if let destination {
            try wire.check()
            result = try destination.publish(beforeRename: wire.check, rehash: stagedDigest)
            do {
                try wire.signal(.done)
                try wire.expect(.receipt)
            } catch {
                receiptWarning = .missing
            }
        } else {
            try exchange(canPublish: true) {
                try wire.check()
                // Publication can require rehashing every file on volumes without write generations.
                try wire.expect(.done, afterHashing: total)
            }
            do { try wire.signal(.receipt) }
            catch { receiptWarning = .sendFailed }
        }
        return Outcome(title: manifest.title, peer: peer, bytes: total,
                       rate: Double(total - resumed) / max(0.001, activeTime),
                       elapsed: now - start, destination: result, benchmark: false, resumed: resumed,
                       receiptWarning: receiptWarning)
    }

    private func sendFile(_ item: Entry, selection: Selection, completed: Int64, total: Int64, isLast: Bool) throws {
        let file = try selection.source(item)
        defer { try? file.close() }
        let offset: Int64 = try wire.get(.offset)
        guard (0...item.size).contains(offset) else { throw BoltError("Invalid resume position.") }
        resumed += offset
        var hash = SHA256()
        if offset > 0 {
            try hashBytes(file, count: offset, hash: &hash, label: "Checking previous data…", detail: item.path)
        }
        let began = now
        var position = offset
        while position < item.size {
            try wire.check()
            try autoreleasepool {
                let data = try readBlock(file, remaining: item.size - position)
                hash.update(data: data)
                try wire.send(.payload, data)
                position += Int64(data.count)
            }
            report("Sending", completed + position, total, began, item.path)
        }
        activeTime += now - began
        try selection.verifySource(file, item)
        try wire.check()
        try exchange(canPublish: isLast) {
            try wire.send(.digest, Data(hash.finalize()))
            update(Status(label: "Verifying on \(peer)…", completed: completed + item.size, total: total, detail: item.path))
            try wire.expect(.verified, afterHashing: item.size)
        }
    }

    private func receiveFile(_ item: Entry, destination: Destination, completed: Int64, total: Int64) throws {
        let file = try destination.partial(item)
        defer { try? file.close() }
        let offset = destination.offsets[item.path, default: 0]
        resumed += offset
        try wire.put(.offset, offset)
        if offset > 0 {
            update(Status(label: "Resuming…", completed: completed + offset, total: total, detail: item.path))
        }
        // Only the first frame follows the sender's prefix hash. With a full
        // checkpoint that's the digest, with no intervening payload.
        var prefixToHash = offset
        let began = now
        var position = offset
        while position < item.size {
            try autoreleasepool {
                let block = try wire.read(.payload, afterHashing: prefixToHash)
                prefixToHash = 0
                guard !block.isEmpty, block.count <= item.size - position else { throw BoltError("Invalid data length.") }
                try file.write(contentsOf: block)
                position += Int64(block.count)
            }
            report("Receiving", completed + position, total, began, item.path)
        }
        if offset < item.size { activeTime += now - began }
        let expected = try wire.read(.digest, afterHashing: prefixToHash)
        try destination.verify(file, item: item, expected: expected, digest: stagedDigest)
        try wire.signal(.verified)
    }

    private func stagedDigest(_ file: FileHandle, _ item: Entry) throws -> Data {
        var hash = SHA256()
        try hashBytes(file, count: item.size, hash: &hash, label: "Verifying SHA-256…", detail: item.path)
        return Data(hash.finalize())
    }

    private func hashBytes(_ file: FileHandle, count: Int64, hash: inout SHA256, label: String, detail: String) throws {
        var position: Int64 = 0
        let began = now
        while position < count {
            try wire.check()
            try autoreleasepool {
                let block = try readBlock(file, remaining: count - position)
                hash.update(data: block)
                position += Int64(block.count)
            }
            if now - last > 0.1 {
                last = now
                update(Status(label: label, completed: position, total: count,
                              rate: Double(position) / max(0.001, now - began), detail: detail))
            }
        }
    }

    private func readBlock(_ file: FileHandle, remaining: Int64) throws -> Data {
        guard let block = try file.read(upToCount: min(TCPWire.chunk, Int(remaining))), !block.isEmpty else {
            throw BoltError("The file ended unexpectedly.")
        }
        return block
    }

    private func report(_ label: String, _ completed: Int64, _ total: Int64, _ began: TimeInterval, _ detail: String) {
        guard now - last > 0.1 || completed == total else { return }
        last = now
        let rate = Double(completed - resumed) / max(0.001, activeTime + now - began)
        update(Status(label: label, completed: completed, total: total, rate: rate, detail: detail))
    }

    private func measure(sending: Bool) throws -> Outcome {
        if sending {
            update(Status(label: "Waiting for approval…"))
            try wire.expect(.accept)
        } else {
            guard case .allow = try ask(.benchmark(name: peer)) else { throw BoltError("Link test declined.") }
            try wire.signal(.accept)
        }
        let block = Data(repeating: 0x5a, count: TCPWire.chunk)
        start = now
        var completed: Int64 = 0
        while completed < Self.testSize {
            try autoreleasepool {
                if sending { try wire.send(.payload, block) }
                else {
                    guard try wire.read(.payload).count == block.count else { throw BoltError("Invalid test block.") }
                }
            }
            completed += Int64(block.count)
            report("Testing link", completed, Self.testSize, start, "TLS 1.3 · One TCP stream")
        }
        if sending {
            try wire.expect(.done)
            try wire.signal(.receipt)
        } else {
            try wire.signal(.done)
            try wire.expect(.receipt)
        }
        let elapsed = now - start
        return Outcome(title: "Link test", peer: peer, bytes: completed, rate: Double(completed) / elapsed,
                       elapsed: elapsed, destination: nil, benchmark: true, resumed: 0)
    }
}
