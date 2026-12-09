import Foundation
import Network
import WebKit

struct TailscaleProxyConfiguration: Decodable, Equatable, Sendable {
    let socksAddress: String
    let httpAddress: String
    let username: String
    let password: String

    func port(for address: String) -> UInt16? {
        let parts = address.components(separatedBy: ":")
        guard parts.count == 2, parts[0] == "127.0.0.1",
              let port = UInt16(parts[1]), port > 0 else { return nil }
        return port
    }

    func url(scheme: String, address: String) -> String? {
        guard let port = port(for: address) else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.user = username
        components.password = password
        components.host = "127.0.0.1"
        components.port = Int(port)
        return components.string
    }

    @available(iOS 17.0, *)
    var networkProxy: ProxyConfiguration? {
        guard let port = port(for: socksAddress), let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: nwPort)
        let proxy = ProxyConfiguration(socksv5Proxy: endpoint)
        proxy.applyCredential(username: username, password: password)
        return proxy
    }
}

enum TailscaleRouting {
    private static let lock = NSLock()
    private static var proxy: TailscaleProxyConfiguration?
    @MainActor private static let webStores = NSHashTable<WKWebsiteDataStore>.weakObjects()

    @MainActor static func install(proxy: TailscaleProxyConfiguration?) {
        lock.lock()
        let changed = self.proxy != proxy
        self.proxy = proxy
        lock.unlock()
        guard changed else { return }
        if #available(iOS 17.0, *) {
            for store in webStores.allObjects {
                store.proxyConfigurations = proxy?.networkProxy.map { [$0] } ?? []
            }
        }
    }

    static func currentProxy() -> TailscaleProxyConfiguration? {
        lock.lock()
        defer { lock.unlock() }
        return proxy
    }

    static func tcpEndpoint(host: String, port: Int) async throws -> (host: String, port: Int) {
        guard currentProxy() != nil else { return (host, port) }
        return try await TailscaleManager.shared.forward(host: host, port: port)
    }

    static func register(_ store: WKWebsiteDataStore) {
        Task { @MainActor in
            guard #available(iOS 17.0, *), !webStores.contains(store) else { return }
            webStores.add(store)
            if let configuration = currentProxy()?.networkProxy {
                store.proxyConfigurations = [configuration]
            }
        }
    }

    static func session(configuration: URLSessionConfiguration) -> URLSession {
        guard let proxy = currentProxy(), let port = proxy.port(for: proxy.httpAddress) else {
            return URLSession(configuration: configuration)
        }
        if #available(iOS 17.0, *), let configurationProxy = proxy.networkProxy {
            configuration.proxyConfigurations = [configurationProxy]
            return URLSession(configuration: configuration)
        }
        // CFNetwork's named HTTP(S) constants are macOS-only. These strings
        // are the CFNetwork proxy dictionary keys used by iOS 16.
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": Int(port),
            "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": Int(port)
        ]
        let auth = ProxyAuthentication(proxy: proxy, port: Int(port))
        return URLSession(configuration: configuration, delegate: auth, delegateQueue: nil)
    }

    private final class ProxyAuthentication: NSObject, URLSessionTaskDelegate {
        let proxy: TailscaleProxyConfiguration
        let port: Int

        init(proxy: TailscaleProxyConfiguration, port: Int) {
            self.proxy = proxy
            self.port = port
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let space = challenge.protectionSpace
            guard space.isProxy(), space.host == "127.0.0.1", space.port == port,
                  space.authenticationMethod == NSURLAuthenticationMethodHTTPBasic,
                  challenge.previousFailureCount == 0 else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(user: proxy.username, password: proxy.password, persistence: .none))
        }
    }
}
