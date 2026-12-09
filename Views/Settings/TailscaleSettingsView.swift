import SwiftUI

struct TailscaleSettingsIcon: View {
    var body: some View {
        Canvas { context, size in
            context.fill(Path(ellipseIn: CGRect(origin: .zero, size: size)), with: .color(.indigo))
            let step = size.width / 5
            let diameter = step * 0.77
            for index in 0..<9 {
                let x = step * CGFloat(index % 3 + 1) - diameter / 2 + step / 2
                let y = step * CGFloat(index / 3 + 1) - diameter / 2 + step / 2
                let dot = Path(ellipseIn: CGRect(x: x, y: y, width: diameter, height: diameter))
                let active = [3, 4, 5, 7].contains(index)
                context.fill(dot, with: .color(.white.opacity(active ? 1 : 0.4)))
            }
        }
        .accessibilityHidden(true)
    }
}

struct TailscaleSettingsView: View {
    @ObservedObject private var manager = TailscaleManager.shared
    @Environment(\.openURL) private var openURL
    @State private var hostname = ""
    @State private var authKey = ""
    @State private var showAuthKey = false
    @State private var deleteConfirmation = false
    @State private var connectionAddress = ""
    @State private var connectionResult: String?
    @State private var actionTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section("Connection status") {
                Toggle("Enable Tailscale", isOn: Binding(
                    get: { manager.configuration.enabled },
                    set: { enabled in perform {
                        if enabled { try await manager.start() } else { try await manager.stop() }
                    } }
                ))
                LabeledContent("Status", value: stateLabel)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Status"))
                    .accessibilityValue(Text(verbatim: stateLabel))
                    .accessibilityIdentifier("tailscale.nodeStatus")
                if manager.busy { ProgressView() }
                if let tailnet = manager.status.tailnet { LabeledContent("Tailnet", value: tailnet) }
                if let name = manager.status.dnsName { LabeledContent("Device DNS name", value: name) }
                if !manager.status.ips.isEmpty {
                    LabeledContent("Tailscale IP", value: manager.status.ips.joined(separator: "\n"))
                        .textSelection(.enabled)
                }
                if let suffix = manager.status.magicDNSSuffix { LabeledContent("MagicDNS", value: suffix) }
            }

            if manager.status.backendState != "Running" && manager.status.backendState != "NeedsMachineAuth" {
                Section("Sign in") {
                    Button("Sign in with the browser") {
                        perform {
                            if !manager.configuration.enabled { try await manager.start() }
                            if let url = try await manager.requestLogin() {
                                openURL(url) { accepted in
                                    if !accepted { manager.reportError(TailscaleError.bridge(String(localized: "The browser could not open the sign-in page."))) }
                                }
                            }
                        }
                    }
                    DisclosureGroup("Use an auth key", isExpanded: $showAuthKey) {
                        SecureField("Enter an auth key", text: $authKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Button("Sign in with auth key") {
                            let key = authKey.trimmingCharacters(in: .whitespacesAndNewlines)
                            authKey = ""
                            perform { try await manager.start(authKey: key) }
                        }.disabled(authKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            configurationSection
            if !manager.status.peers.isEmpty { devicesSection }
            if manager.status.backendState == "Running" { diagnosticsSection }
            Section {
                Button("Refresh status") { perform { await manager.refresh() } }
                if manager.status.backendState == "Running" {
                    Button("Sign out", role: .destructive) { perform { try await manager.logout() } }
                }
                Button("Delete local Tailscale configuration", role: .destructive) { deleteConfirmation = true }
            }
        }
        .navigationTitle("Tailscale")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(manager.busy)
        .task {
            hostname = manager.configuration.hostname
            await manager.refresh()
        }
        .onChange(of: manager.configuration.hostname) { hostname = $0 }
        .onDisappear {
            authKey = ""
            actionTask?.cancel()
        }
        .confirmationDialog("Delete local Tailscale configuration?", isPresented: $deleteConfirmation, titleVisibility: .visible) {
            Button("Delete configuration and device identity", role: .destructive) {
                perform {
                    try await manager.deleteConfiguration()
                    connectionResult = nil
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Ze will stop the node and clear its saved identity. Sign in again to reconnect.")
        }
        .alert("Tailscale", isPresented: Binding(
            get: { manager.lastError != nil },
            set: { if !$0 { manager.clearLastError() } }
        )) {
            Button("OK", role: .cancel) { manager.clearLastError() }
        } message: { Text(manager.lastError ?? "") }
    }

    private var stateLabel: String {
        switch manager.status.backendState {
        case "Reading": return String(localized: "Reading node status…")
        case "Running": return String(localized: "Connected")
        case "Stopped": return String(localized: "Stopped")
        case "Starting": return String(localized: "Connecting")
        case "NeedsLogin": return String(localized: "Waiting for sign-in")
        case "NeedsMachineAuth": return String(localized: "Waiting for device approval")
        default: return manager.status.backendState
        }
    }

    private var configurationSection: some View {
        Section("Device configuration") {
            TextField("Device name", text: $hostname)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .onSubmit { saveHostname() }
            if hostname != manager.configuration.hostname { Button("Save device name") { saveHostname() } }
            Toggle("Accept subnet routes", isOn: Binding(
                get: { manager.configuration.acceptRoutes },
                set: { value in perform { try await manager.configure(acceptRoutes: value) } }
            ))
            Picker("Exit node", selection: Binding(
                get: { manager.configuration.exitNodeIP },
                set: { value in perform { try await manager.configure(exitNodeIP: value) } }
            )) {
                Text("None").tag("")
                let candidates = manager.status.peers.filter { $0.exitNodeOption && !$0.ips.isEmpty }
                let current = manager.configuration.exitNodeIP
                if !current.isEmpty && !candidates.contains(where: { $0.ips.first == current }) {
                    Text(current).tag(current)
                }
                ForEach(candidates) { peer in
                    Text(peer.hostname.isEmpty ? peer.dnsName : peer.hostname).tag(peer.ips.first ?? "")
                }
            }
            if !manager.configuration.exitNodeIP.isEmpty {
                Toggle("Resolve other domains through the exit node", isOn: Binding(
                    get: { manager.configuration.exitNodeDNS },
                    set: { value in perform { try await manager.configure(exitNodeDNS: value) } }
                ))
                Toggle("Block external traffic when the exit node is offline", isOn: Binding(
                    get: { manager.configuration.exitNodeFailClosed },
                    set: { value in perform { try await manager.configure(exitNodeFailClosed: value) } }
                ))
            }
        }
    }

    private var devicesSection: some View {
        Section("Tailnet devices") {
            ForEach(manager.status.peers.sorted { $0.hostname.localizedStandardCompare($1.hostname) == .orderedAscending }) { peer in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(peer.hostname.isEmpty ? peer.dnsName : peer.hostname)
                        Spacer()
                        Text(peer.online ? String(localized: "Online") : String(localized: "Offline"))
                            .font(.caption).foregroundColor(peer.online ? .green : .secondary)
                    }
                    Text(peer.ips.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        Section("Connection test") {
            TextField("Host and port, e.g. nas:443", text: $connectionAddress)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Test TCP connection") {
                perform {
                    connectionResult = nil
                    try await manager.testConnection(to: connectionAddress)
                    connectionResult = String(localized: "Connection succeeded")
                }
            }.disabled(connectionAddress.isEmpty)
            if let connectionResult { Text(connectionResult).font(.footnote) }
        }
    }

    private func saveHostname() { perform { try await manager.configure(hostname: hostname) } }

    @MainActor private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        actionTask = Task {
            do { try await action() }
            catch is CancellationError { }
            catch { manager.reportError(error) }
        }
    }
}
