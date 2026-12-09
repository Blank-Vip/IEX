import Foundation
import Combine
import Network

struct TailscaleConfiguration: Codable, Equatable {
    var enabled = false
    var hostname = "ze-ios"
    var acceptRoutes = false
    var exitNodeIP = ""
    var exitNodeDNS = false
    var exitNodeFailClosed = false

    private enum CodingKeys: String, CodingKey {
        case enabled, hostname, acceptRoutes, exitNodeIP, exitNodeDNS, exitNodeFailClosed
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        hostname = try values.decodeIfPresent(String.self, forKey: .hostname) ?? "ze-ios"
        acceptRoutes = try values.decodeIfPresent(Bool.self, forKey: .acceptRoutes) ?? false
        exitNodeIP = try values.decodeIfPresent(String.self, forKey: .exitNodeIP) ?? ""
        exitNodeDNS = try values.decodeIfPresent(Bool.self, forKey: .exitNodeDNS) ?? false
        exitNodeFailClosed = try values.decodeIfPresent(Bool.self, forKey: .exitNodeFailClosed) ?? false
    }
}

struct TailscaleStatus: Decodable {
    var running = false
    var backendState = "Stopped"
    var authURL: String?
    var ips: [String] = []
    var dnsName: String?
    var tailnet: String?
    var magicDNSSuffix: String?
    var peers: [TailscalePeer] = []

    private enum CodingKeys: String, CodingKey {
        case running, backendState, authURL, ips, dnsName, tailnet, magicDNSSuffix, peers
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        running = try values.decodeIfPresent(Bool.self, forKey: .running) ?? false
        backendState = try values.decodeIfPresent(String.self, forKey: .backendState) ?? "Stopped"
        authURL = try values.decodeIfPresent(String.self, forKey: .authURL)
        ips = try values.decodeIfPresent([String].self, forKey: .ips) ?? []
        dnsName = try values.decodeIfPresent(String.self, forKey: .dnsName)
        tailnet = try values.decodeIfPresent(String.self, forKey: .tailnet)
        magicDNSSuffix = try values.decodeIfPresent(String.self, forKey: .magicDNSSuffix)
        peers = try values.decodeIfPresent([TailscalePeer].self, forKey: .peers) ?? []
    }
}

struct TailscalePeer: Codable, Identifiable {
    var hostname: String
    var dnsName: String
    var online: Bool
    var ips: [String]
    var exitNode: Bool
    var exitNodeOption: Bool

    var id: String { ips.first ?? dnsName }
}

/// Serializes calls into the single Go runtime in the embedded c-archive.
private actor TailscaleBridge {
    static let shared = TailscaleBridge()

    func call<Value: Decodable>(_ request: [String: Any], as type: Value.Type) throws -> Value? {
        let payload = try JSONSerialization.data(withJSONObject: request)
        let raw = String(decoding: payload, as: UTF8.self)
        let pointer = raw.withCString { ZeTailscaleHandle($0) }
        guard let pointer else { throw TailscaleError.bridge(String(localized: "Ze received no response from the embedded Tailscale node.")) }
        defer { ZeTailscaleFree(pointer) }
        let response = try JSONDecoder().decode(TailscaleBridgeResponse<Value>.self, from: Data(String(cString: pointer).utf8))
        guard response.ok else {
            throw TailscaleError.native(response.error ?? "")
        }
        return response.result
    }
}

private struct TailscaleBridgeResponse<Value: Decodable>: Decodable {
    var ok: Bool
    var error: String?
    var result: Value?
}

private struct EmptyResult: Decodable {}

@MainActor
final class TailscaleManager: ObservableObject {
    static let shared = TailscaleManager()
    static let configurationKey = "tailscale.configuration.v1"

    @Published private(set) var configuration: TailscaleConfiguration
    @Published private(set) var status = TailscaleStatus()
    @Published private(set) var lastError: String?
    @Published private(set) var busy = false
    private var openedLoginURL: URL?
    private var pollTask: Task<Void, Never>?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.configurationKey),
           let saved = try? JSONDecoder().decode(TailscaleConfiguration.self, from: data) {
            configuration = saved
        } else {
            configuration = TailscaleConfiguration()
        }
    }

    func restoreIfNeeded() async {
        guard configuration.enabled, TailscaleRouting.currentProxy() == nil, !busy else { return }
        do { try await start() }
        catch { reportError(error) }
    }

    func refresh() async {
        do {
            if let next: TailscaleStatus = try await bridgeCall(["operation": "status"]) {
                status = next
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func clearLastError() { lastError = nil }
    func reportError(_ error: Error) { lastError = error.localizedDescription }

    func requestLogin() async throws -> URL? {
        try beginOperation()
        defer { busy = false }
        guard configuration.enabled else { throw TailscaleError.bridge(String(localized: "Enable Tailscale first.")) }
        if status.backendState == "Running" { return nil }
        if openedLoginURL != nil {
            try await bridgeCallVoid(["operation": "stop"])
            try await activate(configuration, authKey: "")
        }
        try await bridgeCallVoid(["operation": "login"])
        for _ in 0..<50 {
            try Task.checkCancellation()
            status = try await readStatus()
            if status.backendState == "Running" { return nil }
            if let raw = status.authURL, let url = URL(string: raw),
               url.scheme == "https", url.host == "login.tailscale.com", url != openedLoginURL {
                openedLoginURL = url
                return url
            }
            try await Task.sleep(nanoseconds: 400_000_000)
        }
        throw TailscaleError.loginURLUnavailable
    }

    func configure(
        hostname: String? = nil,
        acceptRoutes: Bool? = nil,
        exitNodeIP: String? = nil,
        exitNodeDNS: Bool? = nil,
        exitNodeFailClosed: Bool? = nil
    ) async throws {
        try beginOperation()
        defer { busy = false }
        var updated = configuration
        if let hostname { updated.hostname = try Self.validateHostname(hostname) }
        if let acceptRoutes { updated.acceptRoutes = acceptRoutes }
        if let exitNodeIP { updated.exitNodeIP = try Self.validateExitNodeIP(exitNodeIP) }
        if let exitNodeDNS { updated.exitNodeDNS = exitNodeDNS }
        if let exitNodeFailClosed { updated.exitNodeFailClosed = exitNodeFailClosed }
        guard updated != configuration else { return }
        if updated.enabled { try await activate(updated, authKey: "") }
        save(updated)
        await refresh()
    }

    private func readStatus() async throws -> TailscaleStatus {
        guard let value: TailscaleStatus = try await bridgeCall(["operation": "status"]) else {
            throw TailscaleError.bridge(String(localized: "The node did not report its status."))
        }
        return value
    }

    func agentStatusJSON() async throws -> String {
        status = try await readStatus()
        let safe = AgentStatus(
            enabled: configuration.enabled,
            running: status.running,
            backendState: status.backendState,
            ips: status.ips,
            dnsName: status.dnsName,
            tailnet: status.tailnet,
            magicDNSSuffix: status.magicDNSSuffix,
            peers: status.peers
        )
        let encoded = try JSONEncoder().encode(safe)
        return String(decoding: encoded, as: UTF8.self)
    }

    func start(authKey: String = "") async throws {
        try beginOperation()
        defer { busy = false }
        var next = configuration
        next.enabled = true
        if !authKey.isEmpty && status.running {
            try await bridgeCallVoid(["operation": "stop"])
        }
        try await activate(next, authKey: authKey)
        save(next)
        startPolling()
        await refresh()
    }

    func stop() async throws { try await disconnect("stop") }
    func logout() async throws { try await disconnect("logout") }
    func deleteConfiguration() async throws { try await disconnect("delete") }

    private func disconnect(_ operation: String) async throws {
        try beginOperation()
        defer { busy = false }
        try await bridgeCallVoid(["operation": operation, "stateDir": Self.stateDirectory.path])
        if operation == "delete" {
            configuration = TailscaleConfiguration()
            UserDefaults.standard.removeObject(forKey: Self.configurationKey)
        } else {
            var next = configuration
            next.enabled = false
            save(next)
        }
        pollTask?.cancel()
        pollTask = nil
        openedLoginURL = nil
        TailscaleRouting.install(proxy: nil)
        status = TailscaleStatus()
    }

    func testConnection(to address: String) async throws {
        try await bridgeCallVoid(["operation": "dial", "address": address])
    }

    /// A short-lived local endpoint for an SDK connection to one tailnet peer.
    func forward(host: String, port: Int) async throws -> (String, Int) {
        struct Endpoint: Decodable { let address: String }
        guard let result: Endpoint = try await bridgeCall(["operation": "forward", "host": host, "port": port]),
              let separator = result.address.lastIndex(of: ":"),
              let localPort = Int(result.address[result.address.index(after: separator)...]),
              (1...65535).contains(localPort), result.address[..<separator] == "127.0.0.1" else {
            throw TailscaleError.bridge(String(localized: "The node did not return a local forwarding port."))
        }
        return ("127.0.0.1", localPort)
    }

    func networkChanged(interfaceName: String) async {
        guard configuration.enabled else { return }
        do {
            try await bridgeCallVoid(["operation": "networkChanged", "interfaceName": interfaceName])
        } catch {
            lastError = error.localizedDescription
        }
    }

    func networkPathChanged(_ path: NWPath) async {
        guard path.status == .satisfied else { return }
        let interface = path.availableInterfaces.first(where: { path.usesInterfaceType($0.type) })?.name ?? ""
        guard !interface.isEmpty else { return }
        await networkChanged(interfaceName: interface)
    }

    private func activate(_ next: TailscaleConfiguration, authKey: String) async throws {
        var directory = Self.stateDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try await bridgeCallVoid([
            "operation": "configure", "hostname": next.hostname,
            "stateDir": directory.path, "authKey": authKey,
            "acceptRoutes": next.acceptRoutes, "exitNodeIP": next.exitNodeIP,
            "exitNodeDNS": next.exitNodeDNS, "exitNodeFailClosed": next.exitNodeFailClosed,
        ])
        guard let proxy: TailscaleProxyConfiguration = try await bridgeCall(["operation": "proxy"]) else {
            throw TailscaleError.bridge(String(localized: "The node started without a proxy endpoint."))
        }
        TailscaleRouting.install(proxy: proxy)
    }

    private func beginOperation() throws {
        guard !busy else { throw TailscaleError.bridge(String(localized: "Another node operation is in progress. Try again shortly.")) }
        busy = true
        lastError = nil
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard !Task.isCancelled else { break }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func bridgeCallVoid(_ request: [String: Any]) async throws {
        let _: EmptyResult? = try await bridgeCall(request)
    }

    private func bridgeCall<Value: Decodable>(_ request: [String: Any]) async throws -> Value? {
        try await TailscaleBridge.shared.call(request, as: Value.self)
    }

    private func save(_ next: TailscaleConfiguration) {
        configuration = next
        if let data = try? JSONEncoder().encode(next) {
            UserDefaults.standard.set(data, forKey: Self.configurationKey)
        }
    }

    private static func validateHostname(_ hostname: String) throws -> String {
        let value = hostname.lowercased()
        let valid = value.count <= 63 && !value.isEmpty && value.first != "-" && value.last != "-"
            && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        guard valid else { throw TailscaleError.invalidHostname }
        return value
    }

    private static func validateExitNodeIP(_ address: String) throws -> String {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.isEmpty || IPv4Address(value) != nil || IPv6Address(value) != nil else {
            throw TailscaleError.invalidExitNodeIP
        }
        return value
    }

    private static var stateDirectory: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Tailscale", isDirectory: true)
    }
}

private struct AgentStatus: Encodable {
    let enabled: Bool
    let running: Bool
    let backendState: String
    let ips: [String]
    let dnsName: String?
    let tailnet: String?
    let magicDNSSuffix: String?
    let peers: [TailscalePeer]
}

enum TailscaleError: LocalizedError {
    case bridge(String)
    case native(String)
    case invalidHostname
    case invalidExitNodeIP
    case loginURLUnavailable

    var errorDescription: String? {
        switch self {
        case .bridge(let message): return message
        case .native(let detail):
            let text = detail.lowercased()
            if text.contains("deadline exceeded") || text.contains("timeout") {
                return String(localized: "The Tailscale request timed out.")
            }
            if text.contains("authkey") || text.contains("auth key") || text.contains("not authorized") {
                return String(localized: "Tailscale authentication failed. Check your auth key or sign in with the browser.")
            }
            if text.contains("state directory") || text.contains("remove tailscale state") {
                return String(localized: "Ze could not access the local Tailscale identity.")
            }
            if text.contains("not running") || text.contains("stopped") {
                return String(localized: "The Tailscale node is stopped.")
            }
            if text.contains("address") || text.contains("missing port") {
                return String(localized: "Enter a host name or an IP address with its TCP port.")
            }
            if text.contains("connection refused") || text.contains("no such host") || text.contains("unreachable") {
                return String(localized: "The destination could not be reached from the tailnet.")
            }
            if text.contains("preferences") || text.contains("exit node") {
                return String(localized: "The node rejected the routing settings. Check the selected exit node.")
            }
            return String(localized: "The Tailscale node could not complete the operation.")
        case .invalidHostname: return String(localized: "Use 1–63 letters, digits or hyphens for the device name. Start and end with a letter or digit.")
        case .invalidExitNodeIP: return String(localized: "Enter a valid IPv4 or IPv6 address for the exit node.")
        case .loginURLUnavailable: return String(localized: "Tailscale did not return a sign-in link in time. Try again.")
        }
    }
}
