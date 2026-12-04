import Foundation
import Network

public enum WirelessServiceKind: String, Sendable, CaseIterable {
    case connect = "_adb-tls-connect._tcp"
    case pairing = "_adb-tls-pairing._tcp"
}

public struct WirelessService: Hashable, Sendable {
    public let name: String
    public let kind: WirelessServiceKind
    public let domain: String
    public let revision: UInt64
    public var id: String { "\(name).\(kind.rawValue).\(domain)" }
    /// Pairing lookup requires the bare instance; connect lookup also accepts the type.
    /// ADB resolves these through its own mDNS backend, not ordinary DNS.
    public var adbAddress: String {
        kind == .pairing ? name : "\(name).\(kind.rawValue)"
    }

    public init(name: String, kind: WirelessServiceKind, domain: String = "local.", revision: UInt64 = 0) {
        self.name = name
        self.kind = kind
        self.domain = domain
        self.revision = revision
    }
}

public enum WirelessDiscoveryEvent: Sendable {
    case services([WirelessService])
    /// Includes local-network denial or transient network failures, without hiding them.
    case waiting(kind: WirelessServiceKind, reason: String)
    case ready(kind: WirelessServiceKind)
}

public struct WirelessDiscovery: Sendable {
    public init() {}

    /// Each subscription owns two browsers. Cancel the consuming task to release them.
    public func events() -> AsyncThrowingStream<WirelessDiscoveryEvent, Error> {
        AsyncThrowingStream { continuation in
            let session = BrowserSession(continuation: continuation)
            continuation.onTermination = { _ in session.cancel() }
            session.start()
        }
    }
}

private final class BrowserSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ADBKit.Bonjour")
    private let continuation: AsyncThrowingStream<WirelessDiscoveryEvent, Error>.Continuation
    private var browsers: [NWBrowser] = []
    private var services: [WirelessServiceKind: [WirelessService]] = [:]
    private var stopped = false

    init(continuation: AsyncThrowingStream<WirelessDiscoveryEvent, Error>.Continuation) {
        self.continuation = continuation
    }

    func start() {
        queue.async { [self] in
            guard !stopped else { return }
            for kind in WirelessServiceKind.allCases {
                let browser = NWBrowser(for: .bonjour(type: kind.rawValue, domain: "local."), using: .tcp)
                browser.stateUpdateHandler = { [weak self] state in
                    guard let self, !self.stopped else { return }
                    switch state {
                    case .ready: self.continuation.yield(.ready(kind: kind))
                    case .waiting(let error):
                        self.continuation.yield(.waiting(kind: kind, reason: error.localizedDescription))
                    case .failed(let error):
                        self.continuation.finish(throwing: error)
                        self.stop()
                    default: break
                    }
                }
                browser.browseResultsChangedHandler = { [weak self] results, changes in
                    guard let self, !self.stopped else { return }
                    var changedNames = Set<String>()
                    for change in changes {
                        if case .changed(old: _, new: let result, flags: _) = change,
                           case .service(let name, _, _, _) = result.endpoint {
                            changedNames.insert(name)
                        }
                    }
                    let old = self.services[kind] ?? []
                    self.services[kind] = results.compactMap { result in
                        guard case .service(let name, _, let domain, _) = result.endpoint else { return nil }
                        let revision = old.first(where: { $0.name == name && $0.domain == domain })?.revision ?? 0
                        return WirelessService(name: name, kind: kind, domain: domain,
                                               revision: revision + (changedNames.contains(name) ? 1 : 0))
                    }
                    let snapshot = self.services.values.flatMap { $0 }.sorted { $0.id < $1.id }
                    self.continuation.yield(.services(snapshot))
                }
                browsers.append(browser)
                browser.start(queue: queue)
            }
        }
    }

    func cancel() { queue.async { [self] in stop() } }

    private func stop() {
        guard !stopped else { return }
        stopped = true
        for browser in browsers {
            browser.stateUpdateHandler = nil
            browser.browseResultsChangedHandler = nil
            browser.cancel()
        }
        browsers.removeAll()
    }
}

public struct QRPairing: Equatable, Sendable {
    public let serviceName: String
    public let password: String

    public init(serviceName: String, password: String) throws {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard serviceName.hasPrefix("studio-"), serviceName.utf8.count <= 63,
              serviceName.count > 7,
              serviceName.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }),
              password.utf8.count >= 10, password.utf8.count <= 63,
              password.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else {
            throw ADBError.invalidInput("QR service must be studio- prefixed; use 10-63 safe ASCII password characters.")
        }
        self.serviceName = serviceName
        self.password = password
    }

    /// UUIDs use system randomness. A fresh password is generated for every QR session.
    public static func generate() -> QRPairing {
        // Generated values meet the validated public initializer's restricted alphabet.
        QRPairing(serviceName: "studio-" + UUID().uuidString, generatedPassword: UUID().uuidString)
    }

    private init(serviceName: String, generatedPassword: String) {
        self.serviceName = serviceName
        self.password = generatedPassword
    }

    public var payload: String { "WIFI:T:ADB;S:\(serviceName);P:\(password);;" }

    /// Scanning creates this service on the phone, not on the Mac.
    public func matches(_ service: WirelessService) -> Bool {
        service.kind == .pairing && service.name == serviceName
    }
}
