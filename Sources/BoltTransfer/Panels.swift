import SwiftUI

struct ConnectionSettings: View {
    @ObservedObject var model: Model
    @ObservedObject var link: Discovery

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Connection Setup").font(.title2.bold())
            Picker("Use", selection: $link.route) {
                ForEach(Route.allCases, id: \.self) { route in Text(route.rawValue) }
            }.pickerStyle(.segmented)
            Label(link.ready ? "Connected via \(link.active?.name ?? "")" :
                    !link.configured ? "Bridge unavailable" : "Waiting for a wired link",
                  systemImage: link.ready ? "checkmark.circle.fill" : "cable.connector")
                .font(.headline)
            if link.route == .thunderbolt {
                Text("Connect the Macs directly with a certified Thunderbolt cable. On both Macs, check that Thunderbolt Bridge is enabled in System Settings → Network.")
            } else {
                Text("Use a wired Ethernet adapter on each Mac. Both computers need to be on the same network.")
            }
            Text("Open BoltTransfer on both Macs and allow Local Network access in Privacy & Security. Allow incoming connections if the firewall asks.")
            if let problem = link.problem { Text(problem).foregroundStyle(.orange) }
            Text("BoltTransfer only uses the selected wired connection. It won’t switch to Wi-Fi.")
                .foregroundStyle(.secondary)
            HStack {
                Button("Network Settings…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Spacer()
                Button("Refresh") { link.restart() }
                Button("Done") { model.setup = false }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true).padding(24).frame(width: 450)
    }
}

struct SessionPanel: View {
    @ObservedObject var model: Model
    @ObservedObject var link: Discovery
    let prompt: Prompt?

    var body: some View {
        VStack(spacing: 17) {
            if let prompt {
                switch prompt.request {
                case .pair(let name, let code):
                    icon("lock.shield.fill")
                    Text("Pair with \(name)?").font(.title2.bold())
                    Text(code).font(.system(size: 36, weight: .bold, design: .monospaced)).tracking(2)
                    Text("Compare this code on both Macs. Continue only if both codes match and you recognize the other Mac.")
                        .foregroundStyle(.secondary)
                    actions("Codes Match", for: prompt) { model.answer(.allow, for: prompt) }
                case .receive(let name, let manifest):
                    icon("tray.and.arrow.down.fill")
                    Text("Files from \(name)").font(.title2.bold())
                    Text("\(manifest.files.count) files · \(sizeText(manifest.total))")
                    List(manifest.entries, id: \.path) { entry in
                        HStack(alignment: .firstTextBaseline) {
                            Image(systemName: entry.directory ? "folder" : "doc")
                                .accessibilityLabel(entry.directory ? "Folder" : "File")
                            Text(verbatim: entry.path)
                                .multilineTextAlignment(.leading)
                                .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                            if !entry.directory {
                                Text(sizeText(entry.size)).foregroundStyle(.secondary).fixedSize()
                            }
                        }
                    }
                    .listStyle(.plain).scrollContentBackground(.hidden)
                    .frame(maxHeight: 158).outlined()
                    .accessibilityLabel("Incoming files and folders")
                    .help("Use Page Up and Page Down to review the full paths.")
                    Text("Choose the same folder to resume. Existing files will be kept.").foregroundStyle(.secondary)
                    actions("Choose Destination…", for: prompt) { model.chooseDestination(for: prompt) }
                case .benchmark(let name):
                    icon("speedometer")
                    Text("Link test from \(name)").font(.title2.bold())
                    Text("Receive 1 GiB of test data without saving it to disk.")
                    actions("Allow Test", for: prompt) { model.answer(.allow, for: prompt) }
                }
            } else if let result = model.result {
                icon("checkmark.circle.fill", color: .green)
                Text(result.benchmark ? "Link Test Complete" : "Transfer Verified").font(.title2.bold())
                Text(result.benchmark ? speedText(result.rate) : result.title)
                    .font(.title3.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Text(result.direction + " · " + result.route)
                Text(result.summary).monospacedDigit().foregroundStyle(.secondary)
                if result.resumed > 0 { Text("\(sizeText(result.resumed)) resumed").foregroundStyle(.secondary) }
                if let warning = result.receiptWarning {
                    Text(warning == .missing
                         ? "Files saved. The sender may not have received confirmation."
                         : "The other Mac confirmed it saved the files. Your reply may not have reached it.")
                }
                HStack {
                    if let destination = result.destination {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([destination]) }
                    }
                    Button("Done") { model.result = nil }.keyboardShortcut(.defaultAction)
                }
            } else if let issue = model.issue {
                icon("exclamationmark.triangle.fill", color: .orange)
                let unconfirmed = issue is DeliveryUnconfirmed
                Text(unconfirmed ? "Delivery Unconfirmed" : "Transfer Stopped").font(.title2.bold())
                Text(issue.localizedDescription).lineLimit(5).textSelection(.enabled)
                if !unconfirmed {
                    Text("To resume, send the same selection again and choose the same destination.").foregroundStyle(.secondary)
                }
                Button("Close") { model.issue = nil }.keyboardShortcut(.defaultAction)
            } else if let status = model.status {
                icon("bolt.horizontal.circle.fill")
                Text(status.label).font(.title2.bold()).lineLimit(2)
                Text(link.route.rawValue + " · TLS 1.3").foregroundStyle(.secondary)
                if !status.detail.isEmpty { Text(status.detail).lineLimit(1).truncationMode(.middle) }
                if status.total > 0 {
                    ProgressView(value: Double(status.completed), total: Double(status.total))
                    HStack {
                        Text(sizeText(status.completed) + " of " + sizeText(status.total))
                        Spacer()
                        if status.rate > 0 { Text(speedText(status.rate)) }
                    }.monospacedDigit()
                    if status.rate > 0 {
                        Text(durationText(Double(status.total - status.completed) / status.rate) + " remaining")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                } else { ProgressView().controlSize(.small) }
                Button("Cancel", role: .cancel) { model.cancel() }
            }
        }
        .multilineTextAlignment(.center).padding(27).frame(width: 415)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 21))
        .shadow(color: .black.opacity(0.17), radius: 22, y: 10)
        .controlSize(.large)
    }

    func icon(_ name: String, color: Color = .blue) -> some View {
        Image(systemName: name).font(.system(size: 38)).foregroundStyle(color.gradient)
    }

    func actions(_ title: String, for prompt: Prompt, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Button("Decline", role: .cancel) { model.answer(.deny, for: prompt) }
            Button(title, action: perform).buttonStyle(.borderedProminent)
        }
    }
}
