import SwiftUI
import AppKit

enum Page: String, CaseIterable, Identifiable {
    case send = "Send", receive = "Receive", benchmark = "Link Test", history = "History"
    var id: Self { self }
    var symbol: String {
        switch self {
        case .send: return "paperplane"
        case .receive: return "tray.and.arrow.down"
        case .benchmark: return "speedometer"
        case .history: return "clock.arrow.circlepath"
        }
    }
    var title: String {
        switch self {
        case .send: return "Send Files"
        case .receive: return "Receive Files"
        case .benchmark: return "Link Test"
        case .history: return "History"
        }
    }
}

func sizeText(_ count: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
}

func speedText(_ bytes: Double) -> String {
    if bytes >= 1e9 { return String(format: "%.2f GB/s", bytes / 1e9) }
    if bytes >= 1e6 { return String(format: "%.1f MB/s", bytes / 1e6) }
    return sizeText(Int64(max(0, min(bytes, 1e6)))) + "/s"
}

func durationText(_ seconds: Double) -> String {
    let whole = Int(min(1e9, max(0, seconds.rounded())))
    return whole >= 60 ? "\(whole / 60)m \(whole % 60)s" : String(format: "%.1f s", seconds)
}

struct Record: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    let title: String
    let peer: String
    let sent: Bool
    let benchmark: Bool
    let route: String
    let bytes: Int64
    let rate: Double
    let elapsed: Double
    let destination: URL?
    let resumed: Int64
    var receiptWarning: ReceiptWarning?
    var symbol: String { benchmark ? Page.benchmark.symbol : sent ? Page.send.symbol : Page.receive.symbol }
    var direction: String { sent ? "To " + peer : "From " + peer }
    var summary: String { "\(sizeText(bytes)) · \(speedText(rate)) · \(durationText(elapsed))" }
}

enum RecipientSelection: Equatable {
    case awaitingDiscovery
    case unselected
    case selected(Peer.ID)

    mutating func update(for peers: [Peer]) {
        // Only the first nonempty discovery can choose a recipient. Keep its ID across outages.
        guard self == .awaitingDiscovery, !peers.isEmpty else { return }
        self = peers.count == 1 ? .selected(peers[0].id) : .unselected
    }

    func resolve(in peers: [Peer]) -> Peer? {
        guard case .selected(let id) = self else { return nil }
        return peers.first { $0.id == id }
    }
}

extension Outcome {
    func record(sent: Bool, route: String) -> Record {
        Record(title: title, peer: peer, sent: sent, benchmark: benchmark, route: route,
               bytes: bytes, rate: rate, elapsed: elapsed, destination: destination,
               resumed: resumed, receiptWarning: receiptWarning)
    }
}

private final class Prompt {
    let semaphore = DispatchSemaphore(value: 0)
    var answer: Decision = .deny
    func resolve(_ decision: Decision) {
        answer = decision
        semaphore.signal()
    }
}

final class Model: ObservableObject {
    let discovery = Discovery()
    @Published var page = Page.send
    @Published var files = [URL]()
    @Published var recipient = RecipientSelection.awaitingDiscovery
    @Published var receiving = true
    @Published var request: Request?
    @Published var status: Status?
    @Published var result: Record?
    @Published var issue: Error?
    @Published var history: [Record] = []
    @Published var setup = false
    private var active: TCPWire?
    private var prompt: Prompt?
    private var cancelled = false
    private let defaults: UserDefaults
    private let historyKey = "transferHistory.v1"
    var busy: Bool { active != nil }
    var selected: Peer? { recipient.resolve(in: discovery.peers) }
    var overlay: Bool { status != nil || request != nil || result != nil || issue != nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: historyKey),
           let records = try? JSONDecoder().decode([Record].self, from: data) {
            history = records
        }
        discovery.incoming = { [weak self] wire in
            guard let self, self.receiving, !self.busy, !self.overlay else { wire.cancel(); return }
            self.setup = false
            self.run(.receive, wire: wire)
        }
        discovery.disconnected = { [weak self] in
            self?.answer(.deny)
            self?.active?.cancel()
        }
    }

    func add(_ urls: [URL]) {
        guard !busy, !urls.isEmpty else { return }
        var seen = Set(files)
        let additions = urls.filter { $0.isFileURL && seen.insert($0).inserted }
        if !additions.isEmpty { files.append(contentsOf: additions) }
    }

    func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Receive Here"
        if panel.runModal() == .OK, let url = panel.url { answer(.save(url)) }
    }

    func send() {
        guard !busy, let peer = selected, let wire = discovery.connect(to: peer) else {
            issue = BoltError("The selected Mac is no longer available.")
            return
        }
        run(page == .benchmark ? .benchmark : .send(files), wire: wire)
    }

    func answer(_ decision: Decision) {
        prompt?.resolve(decision)
        prompt = nil
        request = nil
    }

    func decline() {
        cancelled = true
        answer(.deny)
    }

    func cancel() {
        cancelled = true
        answer(.deny)
        active?.cancel()
    }

    private func run(_ operation: TransferOperation, wire: TCPWire) {
        active = wire
        cancelled = false
        status = Status(label: "Connecting…")
        let route = discovery.route.rawValue
        wire.onDisconnect = { [weak self, weak wire] in
            DispatchQueue.main.async {
                if self?.active === wire { self?.answer(.deny) }
            }
        }
        let session = Session(wire: wire, name: discovery.name, ask: { [weak self] request in
            let prompt = Prompt()
            DispatchQueue.main.async {
                guard let self, self.active === wire, !self.cancelled else { prompt.resolve(.deny); return }
                self.prompt = prompt
                self.request = request
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
                NSApp.requestUserAttention(.informationalRequest)
            }
            guard prompt.semaphore.wait(timeout: .now() + 180) == .success else { return .deny }
            return prompt.answer
        }, update: { [weak self] progress in
            DispatchQueue.main.async {
                guard let self, self.active === wire else { return }
                self.status = progress
            }
        })
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                                reason: "Transferring over a wired link")
            let outcome = Result { try session.run(operation) }
            ProcessInfo.processInfo.endActivity(activity)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active === wire else { return }
                self.answer(.deny)
                self.active = nil
                self.status = nil
                switch outcome {
                case .success(let value):
                    let record = value.record(sent: operation.outgoing, route: route)
                    self.history.insert(record, at: 0)
                    self.history = Array(self.history.prefix(100))
                    self.saveHistory()
                    self.result = record
                    if operation.outgoing && !value.benchmark { self.files = [] }
                case .failure(let failure):
                    if !self.cancelled { self.issue = failure }
                }
            }
        }
    }

    func clearHistory() {
        history = []
        saveHistory()
    }

    private func saveHistory() {
        defaults.set(try? JSONEncoder().encode(history), forKey: historyKey)
    }
}
