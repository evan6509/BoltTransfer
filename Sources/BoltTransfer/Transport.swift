import Foundation
import Network
import Security
import CryptoKit

struct BoltError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// A v1 failure frame is an explicit rejection, distinct from losing the connection.
struct PeerFailure: LocalizedError {
    let errorDescription: String?
}

// The certificate is ephemeral. Both operators must authenticate the actual
// TLS session by comparing its exporter code before any manifest is shared.
enum SecureLink {
    static func identity() throws -> sec_identity_t {
        let key = P256.Signing.PrivateKey()
        let publicBytes = key.publicKey.x963Representation
        let attributes: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate
        ]
        guard let privateKey = SecKeyCreateWithData((publicBytes + key.rawRepresentation) as CFData,
                                                    attributes as CFDictionary, nil) else {
            throw BoltError("Couldn’t create a session key.")
        }

        // Minimal X.509 v3, ECDSA with SHA-256, prime256v1.
        func der(_ tag: UInt8, _ body: Data) -> Data {
            let n = body.count
            let length: [UInt8] = n < 128 ? [UInt8(n)] : n < 256 ? [129, UInt8(n)] :
                [130, UInt8(n >> 8), UInt8(n & 255)]
            return Data([tag] + length) + body
        }
        func sequence(_ parts: Data...) -> Data { der(0x30, parts.reduce(Data(), +)) }
        let algorithm = sequence(der(6, Data([42,134,72,206,61,4,3,2])))
        let name = sequence(der(49, sequence(der(6, Data([85,4,3])), der(12, Data("BoltTransfer".utf8)))))
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "yyMMddHHmmss'Z'"
        let validity = sequence(der(23, Data(format.string(from: Date().addingTimeInterval(-86400)).utf8)),
                                der(23, Data(format.string(from: Date().addingTimeInterval(86400 * 30)).utf8)))
        let curve = sequence(der(6, Data([42,134,72,206,61,2,1])), der(6, Data([42,134,72,206,61,3,1,7])))
        let serial = Data([1]) + SHA256.hash(data: publicBytes).prefix(15)
        let body = sequence(der(160, Data([2,1,2])), der(2, serial), algorithm, name, validity, name,
                            sequence(curve, der(3, Data([0]) + publicBytes)))
        let signature = try key.signature(for: body).derRepresentation
        let cert = sequence(body, algorithm, der(3, Data([0]) + signature))
        guard let certificate = SecCertificateCreateWithData(nil, cert as CFData),
              let identity = SecIdentityCreate(nil, certificate, privateKey),
              let result = sec_identity_create(identity) else {
            throw BoltError("Couldn’t create a TLS identity.")
        }
        return result
    }

    static func parameters(interface: NWInterface, identity: sec_identity_t? = nil) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv13)
        sec_protocol_options_set_tls_resumption_enabled(options, false)
        if let identity {
            sec_protocol_options_set_local_identity(options, identity)
            sec_protocol_options_set_peer_authentication_required(options, false)
        } else {
            // No CA or permanent device identity. Trust is only established
            // at the pairing gate in Session, on every new connection.
            sec_protocol_options_set_verify_block(options, { _, _, finish in finish(true) }, .global())
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 3
        tcp.keepaliveCount = 3
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.requiredInterface = interface
        parameters.prohibitedInterfaceTypes = [.wifi, .cellular]
        parameters.includePeerToPeer = false
        parameters.multipathServiceType = .disabled
        return parameters
    }

    static func code(for connection: NWConnection) throws -> String {
        let label = "EXPORTER-BoltTransfer-pairing-v1"
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              let bytes = sec_protocol_metadata_create_secret(tls.securityProtocolMetadata, label.utf8.count, label, 8) else {
            throw BoltError("Couldn’t authenticate this connection.")
        }
        let number = Data(bytes as DispatchData).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) } % 100_000_000
        return String(format: "%04llu %04llu", number / 10000, number % 10000)
    }
}

enum Frame: UInt8 {
    case hello = 1, paired, offer, accept, offset, payload, digest, verified, done, failure, receipt

    fileprivate func header(length: Int) -> Data {
        Data([0x42, 0x54, 1, rawValue]) + withUnsafeBytes(of: UInt32(length).bigEndian) { Data($0) }
    }

    var readTimeout: Int { self == .hello || self == .receipt ? 20 : 900 }

    // v1 has no progress frames during hashing. Budget one pass at 32 MiB/s,
    // with the normal read timeout as a floor and a day as a hard ceiling.
    func headerTimeout(afterHashing bytes: Int64) -> Int {
        guard bytes > 0 else { return readTimeout }
        guard self == .payload || self == .digest || self == .verified || self == .done else { return readTimeout }
        let seconds = 1 + (bytes - 1) / (32 * 1024 * 1024)
        return max(readTimeout, min(24 * 60 * 60, Int(seconds)))
    }
}

protocol Wire: AnyObject {
    func start() throws -> String
    func send(_ frame: Frame, _ data: Data) throws
    func read(_ expected: Frame) throws -> Data
    func read(_ expected: Frame, afterHashing bytes: Int64) throws -> Data
    func cancel()
    func check() throws
}

extension Wire {
    // Wires without read deadlines need no special handling for a silent peer.
    func read(_ expected: Frame, afterHashing bytes: Int64) throws -> Data {
        try read(expected)
    }

    func put<T: Encodable>(_ frame: Frame, _ value: T) throws {
        try send(frame, JSONEncoder().encode(value))
    }

    func get<T: Decodable>(_ frame: Frame) throws -> T {
        try JSONDecoder().decode(T.self, from: read(frame))
    }

    func signal(_ frame: Frame) throws { try send(frame, Data()) }
    func expect(_ frame: Frame, afterHashing bytes: Int64 = 0) throws {
        guard try read(frame, afterHashing: bytes).isEmpty else { throw BoltError("Unexpected control message.") }
    }
}

final class Completion<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private var result: Result<Value, Error>?
    var isFinished: Bool { lock.withLock { result != nil } }

    @discardableResult
    func finish(_ value: Result<Value, Error>) -> Bool {
        lock.withLock {
            guard result == nil else { return false }
            result = value
            ready.signal()
            return true
        }
    }

    func wait(until deadline: DispatchTime,
              timeoutMessage: String = "The other Mac stopped responding. Check the cable and retry.",
              onTimeout: () -> Void = {}) throws -> Value {
        // A callback can win the race between the semaphore deadline and finish().
        if ready.wait(timeout: deadline) == .timedOut, finish(.failure(BoltError(timeoutMessage))) {
            onTimeout()
        }
        return try lock.withLock { try result!.get() }
    }
}

// Blocking operations run only on a session worker. Network callbacks have
// their own queue. At most one bounded data frame is submitted at a time.
final class TCPWire: Wire, @unchecked Sendable {
    static let chunk = 2 * 1024 * 1024
    static let controlLimit = 8 * 1024 * 1024

    struct Timeouts {
        var start: TimeInterval = 20
        var send: TimeInterval = 120
        var readDeadline: (Int) -> DispatchTime = { .now() + .seconds($0) }
    }

    private let connection: NWConnection
    private let interface: NWInterface
    private let timeouts: Timeouts
    private let queue = DispatchQueue(label: "BoltTransfer.network", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    private var interruptConsent: (() -> Void)?
    private var headers: [Completion<Data>] = [] // At most an early .paired and one pending header.
    private var code: String?
    private var greeting: Data?

    // Network.framework may race multiple addresses for one Bonjour name.
    // Only admit a valid greeting and replay its original bytes to Session.
    func prepareIncoming() throws {
        _ = try start()
        let data = try read(.hello)
        _ = try Hello.decode(data)
        greeting = data
    }

    init(_ connection: NWConnection, interface: NWInterface, timeouts: Timeouts = Timeouts()) {
        self.connection = connection
        self.interface = interface
        self.timeouts = timeouts
    }

    func start() throws -> String {
        try check()
        if let code { return code }
        let gate = Completion<Void>()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                guard let path = self.connection.currentPath, self.valid(path) else {
                    gate.finish(.failure(BoltError("Couldn’t confirm the wired route.")))
                    self.cancel()
                    return
                }
                gate.finish(.success(()))
            case .failed(let error), .waiting(let error):
                gate.finish(.failure(error))
                self.cancel()
            case .cancelled:
                gate.finish(.failure(BoltError("Connection closed.")))
                self.cancel()
            default: break
            }
        }
        connection.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied else { return }
            if !self.valid(path) { self.cancel() }
        }
        connection.viabilityUpdateHandler = { [weak self] viable in
            if !viable { self?.cancel() }
        }
        connection.start(queue: queue)
        try wait(gate, until: .now() + timeouts.start)
        let value = try SecureLink.code(for: connection)
        code = value
        return value
    }

    // The required interface pins listener and client. Check the negotiated
    // path independently before permitting the session to start.
    private func valid(_ path: NWPath) -> Bool {
        return !path.usesInterfaceType(.wifi) && !path.usesInterfaceType(.cellular)
            && path.availableInterfaces.contains(interface) && path.usesInterfaceType(interface.type)
    }

    func check() throws {
        if lock.withLock({ stopped }) { throw BoltError("The wired connection closed.") }
    }

    func cancel() {
        lock.withLock { stopLocked() }
    }

    private func wait<T>(_ gate: Completion<T>, until deadline: DispatchTime) throws -> T {
        try gate.wait(until: deadline) {
            // Pending I/O can still consume or emit bytes. Abandon the stream before unwinding.
            lock.withLock { stopLocked(force: true) }
        }
    }

    private func stopLocked(force: Bool = false) {
        guard !stopped else { return }
        stopped = true
        interruptConsent?()
        headers.removeAll()
        if force { connection.forceCancel() }
        else { connection.cancel() }
    }

    // The session worker owns the stream. While it's waiting on the UI, lend
    // the next header read to the prompt, then hand it back to read(_:).
    func withConsent<T>(pairing: Bool, decision: Completion<T>, wait: () throws -> T) rethrows -> T {
        lock.withLock {
            interruptConsent = {
                decision.finish(.failure(BoltError("The other Mac disconnected or cancelled.")))
            }
            // A link-test prompt can inherit the read following an early .paired.
            if stopped { interruptConsent?() }
            else if headers.first?.isFinished == true { stopLocked() }
            else if headers.isEmpty { watchHeader(pairing: pairing) }
        }
        defer { lock.withLock { interruptConsent = nil } }
        return try wait()
    }

    // Called under lock. Only an empty .paired is legal before local consent.
    // Keep watching after it so a subsequent cancellation also wakes the UI.
    private func watchHeader(pairing: Bool) {
        let gate = Completion<Data>()
        headers.append(gate)
        connection.receive(minimumIncompleteLength: 8, maximumLength: 8) { [weak self] data, _, complete, error in
            guard let self else { return }
            self.lock.withLock {
                if let data, data.count == 8 {
                    gate.finish(.success(data))
                } else {
                    gate.finish(.failure(error ?? BoltError("The other Mac disconnected.")))
                }
                guard !self.stopped, self.interruptConsent != nil else { return }
                if pairing, !complete, error == nil, data == Frame.paired.header(length: 0) {
                    self.watchHeader(pairing: false)
                } else {
                    self.stopLocked()
                }
            }
        }
    }

    func send(_ frame: Frame, _ data: Data) throws {
        try check()
        guard data.count <= (frame == .payload ? Self.chunk : Self.controlLimit) else {
            throw BoltError("Too many items in this transfer. Try a smaller selection.")
        }
        let header = frame.header(length: data.count)
        let gate = Completion<Void>()
        connection.batch {
            if !data.isEmpty { connection.send(content: header, completion: .idempotent) }
            connection.send(content: data.isEmpty ? header : data, completion: .contentProcessed { error in
                if let error { gate.finish(.failure(error)) } else { gate.finish(.success(())) }
            })
        }
        try wait(gate, until: .now() + timeouts.send)
    }

    private func exact(_ count: Int, timeout: Int) throws -> Data {
        // Share a single deadline across all fragments of this header or body.
        lazy var deadline = timeouts.readDeadline(timeout)
        var buffer = Data()
        while buffer.count < count {
            try check()
            let gate = Completion<Data>()
            let remaining = count - buffer.count
            connection.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { data, _, _, error in
                if let data, !data.isEmpty { gate.finish(.success(data)) }
                else { gate.finish(.failure(error ?? BoltError("The other Mac disconnected."))) }
            }
            let part = try wait(gate, until: deadline)
            if part.count == count { return part }
            buffer.append(part)
        }
        return buffer
    }

    func read(_ expected: Frame) throws -> Data {
        try read(expected, afterHashing: 0)
    }

    func read(_ expected: Frame, afterHashing bytes: Int64) throws -> Data {
        try check()
        if expected == .hello, let data = greeting {
            greeting = nil
            return data
        }
        let timeout = expected.headerTimeout(afterHashing: bytes)
        let pending = lock.withLock { headers.isEmpty ? nil : headers.removeFirst() }
        let headerData = try pending.map { try wait($0, until: timeouts.readDeadline(timeout)) }
            ?? exact(8, timeout: timeout)
        let header = [UInt8](headerData)
        let length = header.suffix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard header.prefix(3) == [0x42, 0x54, 1], let type = Frame(rawValue: header[3]),
              type == expected || type == .failure,
              length <= (type == .payload ? Self.chunk : type == .failure || type == .hello ? 2048 : Self.controlLimit) else {
            throw BoltError("Invalid or incompatible transfer message.")
        }
        let data = try exact(length, timeout: expected.readTimeout)
        if type == .failure { throw PeerFailure(errorDescription: String(decoding: data, as: UTF8.self)) }
        return data
    }
}
