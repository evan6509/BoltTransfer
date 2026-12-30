import SwiftUI

@main
struct BoltTransferApp: App {
    @StateObject private var model = Model()

    var body: some Scene {
        Window("BoltTransfer", id: "main") {
            Workspace(model: model, link: model.discovery)
                .frame(minWidth: 780, minHeight: 580)
                .onAppear { model.discovery.start() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 900, height: 650)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files and Folders…") {
                    model.page = .send
                    model.pick()
                }.keyboardShortcut("o").disabled(model.overlay)
            }
            CommandGroup(after: .sidebar) {
                ForEach(Array(Page.allCases.enumerated()), id: \.offset) { index, page in
                    Button(page.rawValue) { model.page = page }
                        .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                        .disabled(model.overlay)
                }
            }
        }
    }
}

struct SelectionOption<Item: Identifiable>: Identifiable {
    let item: Item
    let accessibilityLabel: String
    let isSelected: Bool
    var id: Item.ID { item.id }
    var accessibilityTraits: AccessibilityTraits { isSelected ? .isSelected : [] }
}

extension Page {
    var sidebarOptions: [SelectionOption<Page>] {
        Page.allCases.map { page in
            SelectionOption(item: page, accessibilityLabel: "\(page.rawValue) page", isSelected: page == self)
        }
    }
}

struct RecipientOptions {
    let rows: [SelectionOption<Peer>]
    var accessibilityValue: String {
        rows.first(where: \.isSelected)?.accessibilityLabel ?? "No recipient selected"
    }

    init(peers: [Peer], selection: RecipientSelection) {
        rows = peers.enumerated().map { index, peer in
            // Names can repeat. Speak the position but keep identity and selection tied to the peer ID.
            let label = peers.count == 1 ? "Recipient, \(peer.name)" : "Recipient \(index + 1), \(peer.name)"
            return SelectionOption(item: peer, accessibilityLabel: label, isSelected: selection == .selected(peer.id))
        }
    }
}

struct Workspace: View {
    @ObservedObject var model: Model
    @ObservedObject var link: Discovery
    @State private var targeted = false
    @State private var confirmClear = false

    var body: some View {
        ZStack {
            HStack(spacing: 0) {
                sidebar
                Divider()
                VStack(alignment: .leading, spacing: 23) {
                    HStack {
                        Text(model.page.title).font(.system(size: 27, weight: .bold))
                        Spacer()
                        Button { model.setup = true } label: {
                            HStack(spacing: 6) {
                                Circle().fill(link.ready && link.problem == nil ? Color.green : .secondary.opacity(0.55))
                                    .frame(width: 7, height: 7)
                                Text(link.route.rawValue).fontWeight(.medium)
                                Image(systemName: "chevron.down").font(.caption.bold()).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 11).padding(.vertical, 7)
                            .background(.quaternary.opacity(0.65), in: Capsule())
                        }.buttonStyle(.plain).help("Connection settings")
                    }
                    switch model.page {
                    case .send:
                        fileArea
                        recipients
                        Spacer(minLength: 0)
                        bottomBar
                    case .receive: receive
                    case .benchmark:
                        benchmark
                        recipients
                        Spacer(minLength: 0)
                        bottomBar
                    case .history: history
                    }
                }
                .padding(.horizontal, 32).padding(.bottom, 24).padding(.top, 34)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .controlBackgroundColor))
            }
            .disabled(model.overlay)
            .sheet(isPresented: $model.setup) { ConnectionSettings(model: model, link: link) }
            .onChange(of: link.peers) { _, peers in
                model.recipient.update(for: peers)
            }
            if model.overlay {
                Color.black.opacity(0.22).ignoresSafeArea()
                SessionPanel(model: model, link: link, prompt: model.prompt)
            }
        }.ignoresSafeArea(.container, edges: .top)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 33, height: 33)
                    .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 9))
                    .shadow(color: .blue.opacity(0.18), radius: 4, y: 2)
                Text("BoltTransfer").font(.system(size: 17, weight: .bold))
            }.padding(.leading, 8).padding(.bottom, 24)
            ForEach(model.page.sidebarOptions) { option in
                let page = option.item
                let selected = option.isSelected
                Button { model.page = page } label: {
                    HStack(spacing: 10) {
                        Image(systemName: page.symbol).font(.system(size: 16, weight: .medium))
                            .symbolVariant(selected ? .fill : .none)
                            .frame(width: 22).foregroundStyle(selected ? Color.white : .blue)
                        Text(page.rawValue).font(.system(size: 14, weight: selected ? .semibold : .regular))
                        Spacer()
                    }
                    .padding(.horizontal, 11).frame(height: 37)
                    .foregroundStyle(selected ? Color.white : .primary)
                    .background(selected ? Color.blue : .clear, in: RoundedRectangle(cornerRadius: 9))
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityLabel(option.accessibilityLabel)
                    .accessibilityAddTraits(option.accessibilityTraits)
            }
            Spacer()
            Button { model.setup = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "laptopcomputer").font(.title2)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("This Mac").font(.caption).foregroundStyle(.secondary)
                        Text(link.name).font(.callout.weight(.medium)).lineLimit(2)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "gearshape").foregroundStyle(.secondary)
                }.contentShape(Rectangle()).padding(7)
            }.buttonStyle(.plain).help("Connection settings")
        }
        .padding(.horizontal, 14).padding(.top, 49).padding(.bottom, 15)
        .frame(width: 205).background(.regularMaterial)
    }

    private var fileArea: some View {
        Group {
            if model.files.isEmpty {
                VStack(spacing: 10) {
                    FolderArt().padding(.bottom, 5)
                    Text("Drop files or folders here").font(.system(size: 19, weight: .semibold))
                    Button("Choose Files…") { model.pick() }
                        .controlSize(.large).buttonStyle(.borderedProminent).tint(.blue)
                        .padding(.top, 3)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    HStack {
                        Text("\(model.files.count) selected").font(.headline)
                        Spacer()
                        Button("Clear") { model.files = [] }.buttonStyle(.link)
                        Button("Add More…") { model.pick() }
                    }
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(model.files, id: \.self) { url in
                                HStack(spacing: 10) {
                                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                                        .resizable().frame(width: 30, height: 30)
                                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    if !url.hasDirectoryPath, let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                                        Text(sizeText(Int64(bytes))).foregroundStyle(.secondary)
                                    }
                                    Button { model.files.removeAll { $0 == url } } label: {
                                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                    }.buttonStyle(.plain).help("Remove from selection")
                                }
                            }
                        }
                    }
                }.padding(18)
            }
        }
        .frame(minHeight: 200, idealHeight: 243, maxHeight: 315)
        .background(Color.blue.opacity(targeted ? 0.13 : 0.042), in: RoundedRectangle(cornerRadius: 18))
        .overlay {
            RoundedRectangle(cornerRadius: 18).strokeBorder(.blue.opacity(targeted ? 1 : 0.48),
                style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [6, 5]))
        }
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let local = urls.filter(\.isFileURL)
            model.add(local)
            return !local.isEmpty
        } isTargeted: { targeted = $0 }
    }

    private var recipients: some View {
        let options = RecipientOptions(peers: link.peers, selection: model.recipient)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(model.page == .benchmark ? "Test with" : "Send to").font(.system(size: 17, weight: .semibold))
                    .accessibilityValue(options.accessibilityValue)
                Spacer()
                Button { link.restart() } label: { Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .medium)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Refresh devices")
            }
            if options.rows.isEmpty {
                HStack(spacing: 16) {
                    Image(systemName: link.route == .thunderbolt ? "bolt.horizontal.circle" : "cable.connector")
                        .font(.system(size: 28, weight: .regular)).foregroundStyle(.secondary)
                        .frame(width: 43, height: 43)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(link.problem != nil ? "Discovery unavailable" : link.ready ? "Looking for Macs…" :
                                link.route == .thunderbolt ? "No Thunderbolt connection" : "No Ethernet connection")
                            .font(.headline)
                        Text(link.problem ?? (link.ready ? "Open BoltTransfer on the other Mac." :
                                link.route == .thunderbolt ? "Connect both Macs with a Thunderbolt cable." : "Connect both Macs to wired Ethernet."))
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Button("Setup") { model.setup = true }
                }.padding(16).outlined()
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(options.rows) { option in
                            let peer = option.item
                            let selected = option.isSelected
                            Button { model.recipient = .selected(peer.id) } label: {
                                HStack(spacing: 13) {
                                    Image(systemName: "laptopcomputer").font(.title)
                                    Text(peer.name).font(.headline)
                                    Spacer()
                                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                        .font(.title2).foregroundStyle(selected ? Color.blue : .secondary)
                                }.padding(13).outlined().contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityLabel(option.accessibilityLabel)
                                .accessibilityAddTraits(option.accessibilityTraits)
                        }
                    }
                }.frame(minHeight: 68, maxHeight: 145)
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 17) {
            Divider()
            HStack {
                Label("Encrypted with TLS 1.3", systemImage: "lock.fill").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button { model.send() } label: {
                    Label(model.page == .benchmark ? "Run Test" : "Send", systemImage: model.page.symbol + (model.page == .send ? ".fill" : ""))
                        .fontWeight(.semibold).frame(minWidth: 82)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(model.selected == nil || (model.page == .send && model.files.isEmpty))
            }
        }
    }

    private var receive: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 62))
                .foregroundStyle(.blue.gradient)
            Text(link.name).font(.title.bold())
            Text(!model.receiving ? "Incoming transfers are paused." :
                    link.ready ? "Ready for requests on \(link.route.rawValue)." : "Waiting for a wired connection.")
                .foregroundStyle(.secondary)
            if !link.ready { Button("Connection Setup…") { model.setup = true } }
            Spacer()
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Allow incoming requests", isOn: $model.receiving).toggleStyle(.switch).font(.headline)
                Text("Compare the pairing code on both Macs, then choose where to save each transfer. You can receive while viewing any tab.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(18).frame(maxWidth: .infinity, alignment: .leading).outlined()
        }.frame(maxWidth: .infinity)
    }

    private var benchmark: some View {
        VStack(spacing: 13) {
            Image(systemName: "speedometer").font(.system(size: 56)).foregroundStyle(.blue)
            Text("Test wired throughput").font(.title3.bold())
            Text("Send 1 GiB of test data over one encrypted TCP stream.\nNo files are saved on either Mac.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, minHeight: 190, maxHeight: 260)
            .background(Color.blue.opacity(0.045), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var history: some View {
        if model.history.isEmpty {
            ContentUnavailableView("No transfers yet", systemImage: "clock.arrow.circlepath",
                                   description: Text("Completed transfers and link tests will appear here."))
        } else {
            ScrollView {
                LazyVStack(spacing: 14) {
                    ForEach(model.history) { item in
                        HStack(spacing: 12) {
                            Image(systemName: item.symbol).font(.title2).foregroundStyle(.blue).frame(width: 30)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.headline).lineLimit(1).truncationMode(.middle)
                                Text(item.direction + " · " + item.route)
                                Text(item.summary).foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 6) {
                                Text(item.date.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                                if let url = item.destination {
                                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                }
                            }
                        }
                        Divider()
                    }
                }
            }
            HStack {
                Spacer()
                Button("Clear History…") { confirmClear = true }
                    .confirmationDialog("Clear transfer history? Files will be kept.", isPresented: $confirmClear) {
                        Button("Clear History", role: .destructive) { model.clearHistory() }
                    }
            }
        }
    }
}

extension View {
    func outlined() -> some View {
        overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(Color.primary.opacity(0.13)) }
    }
}

struct FolderArt: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 7).fill(Color.blue)
                .frame(width: 37, height: 22).offset(x: -22, y: -24)
            RoundedRectangle(cornerRadius: 8).fill(.blue.gradient).frame(width: 82, height: 54)
            RoundedRectangle(cornerRadius: 5).fill(.white).frame(width: 61, height: 49)
                .rotationEffect(.degrees(8)).offset(x: 4, y: -7).shadow(color: .blue.opacity(0.25), radius: 2)
            RoundedRectangle(cornerRadius: 5).fill(Color(red: 0.86, green: 0.94, blue: 1))
                .frame(width: 67, height: 42).rotationEffect(.degrees(-5)).offset(y: -4)
            RoundedRectangle(cornerRadius: 8)
                .fill(LinearGradient(colors: [Color(red: 0.34, green: 0.80, blue: 1), .blue],
                                     startPoint: .top, endPoint: .bottom))
                .overlay { RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.3)) }
                .frame(width: 88, height: 46).offset(y: 7)
            Image(systemName: "bolt.fill").font(.system(size: 24, weight: .bold))
                .foregroundStyle(.white).offset(y: 7)
        }
        .frame(width: 96, height: 73).shadow(color: .blue.opacity(0.18), radius: 7, y: 5)
        .accessibilityHidden(true)
    }
}
