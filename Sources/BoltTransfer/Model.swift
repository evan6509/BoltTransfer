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

final class Prompt {
    let request: Request
    private let answer = Completion<Decision>()
    var pending: Bool { !answer.isFinished }

    init(_ request: Request) { self.request = request }

    @discardableResult
    func resolve(_ decision: Decision) -> Bool {
        answer.finish(.success(decision))
    }

    func wait(on wire: TCPWire, present: @escaping () -> Void, dismiss: @escaping () -> Void) throws -> Decision {
        let pairing: Bool
        if case .pair = request { pairing = true } else { pairing = false }
        return try wire.withConsent(pairing: pairing, decision: answer) {
            DispatchQueue.main.async {
                if self.pending { present() }
            }
            defer { DispatchQueue.main.async(execute: dismiss) }
            return try answer.wait(until: .now() + 180, timeoutMessage: "Approval timed out.")
        }
    }
}

final class Model: ObservableObject {
    let discovery = Discovery()
    @Published var page = Page.send
    @Published var files = [URL]()
    @Published var recipient = RecipientSelection.awaitingDiscovery
    @Published var receiving = true
    @Published private(set) var prompt: Prompt?
    @Published var status: Status?
    @Published var result: Record?
    @Published var issue: Error?
    @Published var history: [Record] = []
    @Published var setup = false
    private var active: TCPWire?
    private var destinationPanel: NSOpenPanel?
    private var cancelled = false
    private let defaults: UserDefaults
    private let historyKey = "transferHistory.v1"
    var busy: Bool { active != nil }
    var selected: Peer? { recipient.resolve(in: discovery.peers) }
    var overlay: Bool { status != nil || prompt != nil || result != nil || issue != nil }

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

    func chooseDestination(for prompt: Prompt) {
        guard self.prompt === prompt, prompt.pending, destinationPanel == nil else { return }
        let panel = NSOpenPanel()
        destinationPanel = panel
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Receive Here"
        panel.begin { [weak self, weak panel] response in
            guard let self, let panel, self.prompt === prompt, self.destinationPanel === panel else { return }
            self.destinationPanel = nil
            if response == .OK, let url = panel.url { self.answer(.save(url), for: prompt) }
        }
    }

    func send() {
        guard !busy, let peer = selected, let wire = discovery.connect(to: peer) else {
            issue = BoltError("The selected Mac is no longer available.")
            return
        }
        run(page == .benchmark ? .benchmark : .send(files), wire: wire)
    }

    private func dismiss(_ prompt: Prompt) {
        guard self.prompt === prompt else { return }
        self.prompt = nil
        let panel = destinationPanel
        destinationPanel = nil
        panel?.cancel(nil)
    }

    func answer(_ decision: Decision, for prompt: Prompt) {
        guard self.prompt === prompt, prompt.resolve(decision) else { return }
        if case .deny = decision { cancelled = true }
    }

    func cancel() {
        cancelled = true
        active?.cancel()
    }

    private func run(_ operation: TransferOperation, wire: TCPWire) {
        active = wire
        cancelled = false
        status = Status(label: "Connecting…")
        let route = discovery.route.rawValue
        let session = Session(wire: wire, name: discovery.name, ask: { [weak self] request in
            let prompt = Prompt(request)
            return try prompt.wait(on: wire, present: {
                guard let self, self.active === wire, !self.cancelled else { prompt.resolve(.deny); return }
                self.prompt = prompt
                NSApp.windows.first(where: { $0.canBecomeMain })?.makeKeyAndOrderFront(nil)
                NSApp.requestUserAttention(.informationalRequest)
            }, dismiss: { self?.dismiss(prompt) })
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
                self.finish(outcome, sent: operation.outgoing, route: route)
            }
        }
    }

    func finish(_ outcome: Result<Outcome, Error>, sent: Bool, route: String) {
        active = nil
        status = nil
        switch outcome {
        case .success(let value):
            let record = value.record(sent: sent, route: route)
            history.insert(record, at: 0)
            history = Array(history.prefix(100))
            saveHistory()
            result = record
            if sent && !value.benchmark { files = [] }
        case .failure(let failure):
            // A late cancel can interrupt confirmation after the receiver saved the files.
            if !cancelled || failure is DeliveryUnconfirmed { issue = failure }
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
