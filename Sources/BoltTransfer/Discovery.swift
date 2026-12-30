import Foundation
import SystemConfiguration
import Network
import IOKit

struct Peer: Identifiable, Hashable {
    let id: String
    let name: String
    let endpoint: NWEndpoint
}

enum Route: String, CaseIterable {
    case thunderbolt = "Thunderbolt Bridge"
    case ethernet = "Ethernet"
}

enum Hardware {
    static func isThunderboltPort(_ name: String) -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, name))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        var parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(parent) }
        return IOObjectConformsTo(parent, "AppleThunderboltIPPort") != 0
    }

    static func bridges() -> [String] {
        guard let preferences = SCPreferencesCreate(nil, "BoltTransfer" as CFString, nil),
              let virtual = SCPreferencesGetValue(preferences, "VirtualNetworkInterfaces" as CFString) as? [String: Any],
              let bridges = virtual["Bridge"] as? [String: [String: Any]] else { return [] }
        return bridges.compactMap { name, configuration in
            guard let members = configuration["Interfaces"] as? [String],
                  !members.isEmpty, members.allSatisfy(isThunderboltPort) else { return nil }
            return name
        }.sorted()
    }

    // A direct link can have only link-local addresses and no default route.
    // NWPathMonitor may omit it even from a wired-only monitor. Parsing a
    // scoped address obtains the corresponding NWInterface without a socket.
    static func activeInterface(named name: String, read: (String) -> [String: Any]? = {
        SCDynamicStoreCopyValue(nil, $0 as CFString) as? [String: Any]
    }) -> NWInterface? {
        let prefix = "State:/Network/Interface/\(name)"
        guard read("\(prefix)/Link")?["Active"] as? Bool == true else { return nil }
        for family in ["IPv4", "IPv6"] {
            guard let addresses = read("\(prefix)/\(family)")?["Addresses"] as? [String] else { continue }
            for address in addresses {
                let scoped = "\(address)%\(name)"
                let interface = IPv4Address(scoped)?.interface ?? IPv6Address(scoped)?.interface
                if let interface, interface.name == name { return interface }
            }
        }
        return nil
    }

    static func candidates(_ route: Route, interfaces: [NWInterface], verifiedBridges: [String] = bridges()) -> [NWInterface] {
        switch route {
        case .thunderbolt:
            return interfaces.filter { verifiedBridges.contains($0.name) && ($0.type == .wiredEthernet || $0.type == .other) }
        case .ethernet:
            return interfaces.filter {
                $0.type == .wiredEthernet && $0.name.hasPrefix("en") && !isThunderboltPort($0.name)
            }
        }
    }

    static var computerName: String? {
        SCDynamicStoreCopyComputerName(nil, nil) as String?
    }
}

// All NWBrowser, listener and monitor callbacks are delivered on main.
final class Discovery: ObservableObject {
    static let service = "_bolttransfer._tcp"
    let name: String
    let id = UUID().uuidString
    @Published var route = Route.thunderbolt {
        didSet { restart() }
    }
    @Published private(set) var peers = [Peer]()
    @Published private(set) var active: NWInterface?
    @Published private(set) var configured = false
    @Published private var listenerIssue: String?
    @Published private var browserIssue: String?
    var problem: String? { listenerIssue ?? browserIssue }
    @Published private(set) var ready = false
    var incoming: ((TCPWire) -> Void)?
    var disconnected: (() -> Void)?
    private let environment: Environment
    private let monitor = NWPathMonitor()
    private let wired = NWPathMonitor(requiredInterfaceType: .wiredEthernet)
    private var browser: NWBrowser?
    private var listener: NWListener?
    private var timer: Timer?
    private var pending: [UUID: TCPWire] = [:]

    struct Environment {
        var interfaces: (Route, [NWPathMonitor]) -> (configured: Bool, available: [NWInterface]) = { route, monitors in
            let bridges = route == .thunderbolt ? Hardware.bridges() : []
            let interfaces = route == .thunderbolt
                ? bridges.compactMap { Hardware.activeInterface(named: $0) }
                : monitors.flatMap { $0.currentPath.availableInterfaces }
            let available = Hardware.candidates(route, interfaces: interfaces, verifiedBridges: bridges)
            return (route == .ethernet || !bridges.isEmpty, available)
        }
        var makeListener: (NWParameters) throws -> NWListener = { try NWListener(using: $0) }
        var startListener: (NWListener) -> Void = { $0.start(queue: .main) }
        var startBrowser: (NWBrowser) -> Void = { $0.start(queue: .main) }
    }

    init(environment: Environment = Environment(), computerName: String? = Hardware.computerName) {
        self.environment = environment
        guard var candidate = computerName, Manifest.safeName(candidate) else {
            name = "Mac"
            return
        }
        // NWTXTRecord drops the entire "name=" entry above 249 value bytes.
        // Shorten once for Bonjour, the local display and both hello messages.
        while candidate.utf8.count > 249 { candidate.removeLast() }
        let usable = Manifest.safeName(candidate) && !candidate.allSatisfy(\.isWhitespace)
        name = usable ? candidate : "Mac"
    }

    var txtRecord: NWTXTRecord {
        NWTXTRecord(["v": "1", "id": id, "name": name, "mode": "tcp-tls-1"])
    }

    func start() {
        guard timer == nil else { return }
        for source in [monitor, wired] {
            source.pathUpdateHandler = { [weak self] _ in self?.refresh() }
            source.start(queue: .main)
        }
        timer = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in
            self?.refresh(retryFailed: true)
        }
        refresh()
    }

    func refresh(retryFailed: Bool = false) {
        let (configured, available) = environment.interfaces(route, [wired, monitor])
        if configured != self.configured { self.configured = configured }
        if let active, !available.contains(active) { stop() }

        // Only the four-second poll retries on the same link. Path updates can
        // arrive in bursts, and Network.framework recovers .waiting in place.
        if active != nil && !retryFailed { return }
        guard let interface = active ?? available.first else { return }
        if active == nil { active = interface }
        if listener == nil { startListener(on: interface) }
        if browser == nil { startBrowser(on: interface) }
    }

    private func startListener(on interface: NWInterface) {
        do {
            let parameters = SecureLink.parameters(interface: interface, identity: try SecureLink.identity())
            let listener = try environment.makeListener(parameters)
            self.listener = listener
            listener.service = NWListener.Service(name: "Bolt-" + String(id.prefix(12)), type: Self.service,
                                                  domain: nil, txtRecord: txtRecord)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, self.listener === listener else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.listenerIssue = nil
                case .failed(let error), .waiting(let error):
                    if case .failed = state { self.stopListener() }
                    self.ready = false
                    self.listenerIssue = error.localizedDescription
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self, let listener, self.listener === listener,
                      self.active == interface, self.pending.count < 4 else {
                    connection.cancel()
                    return
                }
                let wire = TCPWire(connection, interface: interface)
                let attempt = UUID()
                self.pending[attempt] = wire
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let prepared = (try? wire.prepareIncoming()) != nil
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.pending.removeValue(forKey: attempt) != nil, prepared,
                              let incoming = self.incoming else { wire.cancel(); return }
                        incoming(wire)
                    }
                }
            }
            environment.startListener(listener)
        } catch {
            listenerIssue = error.localizedDescription
        }
    }

    private func startBrowser(on interface: NWInterface) {
        let browseParameters = NWParameters()
        browseParameters.requiredInterface = interface
        browseParameters.prohibitedInterfaceTypes = [.wifi, .cellular]
        browseParameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: nil), using: browseParameters)
        self.browser = browser
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            switch state {
            case .ready: self.browserIssue = nil
            case .failed(let error), .waiting(let error):
                if case .failed = state { self.stopBrowser() }
                self.peers = []
                self.browserIssue = error.localizedDescription
            default: break
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser else { return }
            var seen = Set<String>()
            self.peers = results.compactMap { result -> Peer? in
                guard result.interfaces.contains(interface),
                      case .bonjour(let record) = result.metadata else { return nil }
                let txt = record.dictionary
                guard txt["v"] == "1", txt["mode"] == "tcp-tls-1",
                      let id = txt["id"], id != self.id, UUID(uuidString: id) != nil,
                      let name = txt["name"], Manifest.safeName(name), seen.insert(id).inserted else { return nil }
                return Peer(id: id, name: name, endpoint: result.endpoint)
            }.sorted { $0.name < $1.name }
        }
        environment.startBrowser(browser)
    }

    func connect(to peer: Peer) -> TCPWire? {
        guard let active, peers.contains(peer),
              Hardware.candidates(route, interfaces: [active]).contains(active) else { return nil }
        let connection = NWConnection(to: peer.endpoint, using: SecureLink.parameters(interface: active))
        return TCPWire(connection, interface: active)
    }

    func restart() {
        stop()
        refresh()
    }

    private func stopListener() {
        listener?.cancel()
        listener = nil
        // Cancel only unfinished handshakes. The session owns any wire
        // already handed off to an active transfer.
        pending.values.forEach { $0.cancel() }
        pending.removeAll()
    }

    private func stopBrowser() {
        browser?.cancel()
        browser = nil
    }

    private func stop() {
        disconnected?()
        stopListener()
        stopBrowser()
        active = nil
        peers = []
        browserIssue = nil
        listenerIssue = nil
        ready = false
    }
}
