import Foundation
import dnssd

/// Errors locating a pairing endpoint before the one-shot pairing handshake.
/// Messages intentionally contain no service names, addresses, or codes.
public enum PairingEndpointError: Error, Equatable, LocalizedError {
    /// ADB's mDNS cache has an entry for the service, but without a usable IPv4 endpoint.
    case unusableADBEndpoint
    /// ADB's mDNS cache has more than one endpoint for the service.
    case ambiguousADBEndpoint
    /// ADB's cache had no entry and native DNS-SD resolution did not answer in time.
    case nativeResolutionTimedOut
    /// Native DNS-SD resolution failed with a DNSServiceErrorType code.
    case nativeResolutionFailed(code: Int32)
    /// Native DNS-SD resolved the service but found no usable IPv4 address.
    case nativeNoIPv4Address
    /// Native DNS-SD resolved more than one IPv4 address for the service host.
    case nativeAmbiguousAddress

    public var errorDescription: String? {
        switch self {
        case .unusableADBEndpoint:
            return "ADB's mDNS cache lists this pairing service without a usable IPv4 endpoint."
        case .ambiguousADBEndpoint:
            return "ADB resolved more than one endpoint for this pairing service. Restart the pairing dialog before retrying."
        case .nativeResolutionTimedOut:
            return "The pairing service is missing from ADB's mDNS cache, and macOS could not resolve it in time. Keep the phone's pairing dialog open and on the same network."
        case .nativeResolutionFailed(let code):
            return "The pairing service is missing from ADB's mDNS cache, and macOS DNS-SD resolution failed (\(code)). Check Local Network access."
        case .nativeNoIPv4Address:
            return "macOS resolved the pairing service but found no usable IPv4 address."
        case .nativeAmbiguousAddress:
            return "macOS resolved more than one IPv4 address for the pairing service. Restart the pairing dialog before retrying."
        }
    }
}

/// Resolves a Bonjour pairing instance to one `IPv4:port` without opening a connection to it.
public protocol PairingEndpointResolving: Sendable {
    func resolveIPv4Endpoint(for service: WirelessService, timeout: TimeInterval) async throws -> String
}

/// Uses mDNSResponder (`DNSServiceResolve` then `DNSServiceGetAddrInfo`). These are
/// mDNS queries only; no TCP connection is made, so the one-shot pairing server is not consumed.
/// Sandboxed apps need `NSBonjourServices` for `_adb-tls-pairing._tcp` and Local Network access.
public struct DNSSDPairingResolver: PairingEndpointResolving {
    public init() {}

    public func resolveIPv4Endpoint(for service: WirelessService, timeout: TimeInterval) async throws -> String {
        guard timeout.isFinite, timeout > 0 else {
            throw ADBError.invalidInput("DNS-SD resolution timeout must be finite and positive.")
        }
        let operation = DNSSDResolveOperation(service: service, timeout: timeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(continuation)
            }
        } onCancel: {
            operation.cancel()
        }
    }
}

private final class DNSSDResolveOperation: @unchecked Sendable {
    private let queue = DispatchQueue(label: "ADBKit.DNSSDResolve")
    private let service: WirelessService
    private let timeout: TimeInterval
    // All mutable state is confined to `queue`.
    private var continuation: CheckedContinuation<String, Error>?
    private var resolveRef: DNSServiceRef?
    private var addressRef: DNSServiceRef?
    private var port: UInt16 = 0
    private var addresses = Set<String>()
    private var finished = false
    private var retained: Unmanaged<DNSSDResolveOperation>?

    init(service: WirelessService, timeout: TimeInterval) {
        self.service = service
        self.timeout = timeout
    }

    func start(_ continuation: CheckedContinuation<String, Error>) {
        queue.async { [self] in
            self.continuation = continuation
            let unmanaged = Unmanaged.passRetained(self)
            retained = unmanaged
            var ref: DNSServiceRef?
            let status = DNSServiceResolve(&ref, 0, 0, service.name, service.kind.rawValue, service.domain,
                                           dnssdResolveCallback, unmanaged.toOpaque())
            guard status == kDNSServiceErr_NoError, let ref else {
                return finish(.failure(PairingEndpointError.nativeResolutionFailed(code: status)))
            }
            resolveRef = ref
            let queueStatus = DNSServiceSetDispatchQueue(ref, queue)
            guard queueStatus == kDNSServiceErr_NoError else {
                return finish(.failure(PairingEndpointError.nativeResolutionFailed(code: queueStatus)))
            }
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish(.failure(PairingEndpointError.nativeResolutionTimedOut))
            }
        }
    }

    func cancel() {
        queue.async { [self] in finish(.failure(CancellationError())) }
    }

    fileprivate func resolved(error: DNSServiceErrorType, interface: UInt32, host: UnsafePointer<CChar>?, networkPort: UInt16) {
        guard !finished else { return }
        guard error == kDNSServiceErr_NoError, let host else {
            return finish(.failure(PairingEndpointError.nativeResolutionFailed(code: error)))
        }
        port = UInt16(bigEndian: networkPort)
        guard port > 0 else { return finish(.failure(PairingEndpointError.nativeNoIPv4Address)) }
        if let resolveRef { DNSServiceRefDeallocate(resolveRef) }
        resolveRef = nil
        var ref: DNSServiceRef?
        let status = DNSServiceGetAddrInfo(&ref, 0, interface, DNSServiceProtocol(kDNSServiceProtocol_IPv4), host,
                                           dnssdAddressCallback, retained?.toOpaque())
        guard status == kDNSServiceErr_NoError, let ref else {
            return finish(.failure(PairingEndpointError.nativeResolutionFailed(code: status)))
        }
        addressRef = ref
        let queueStatus = DNSServiceSetDispatchQueue(ref, queue)
        guard queueStatus == kDNSServiceErr_NoError else {
            return finish(.failure(PairingEndpointError.nativeResolutionFailed(code: queueStatus)))
        }
    }

    fileprivate func address(error: DNSServiceErrorType, flags: DNSServiceFlags, address: UnsafePointer<sockaddr>?) {
        guard !finished else { return }
        if error == kDNSServiceErr_NoSuchRecord {
            if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, addresses.isEmpty {
                finish(.failure(PairingEndpointError.nativeNoIPv4Address))
            }
            return
        }
        guard error == kDNSServiceErr_NoError else {
            return finish(.failure(PairingEndpointError.nativeResolutionFailed(code: error)))
        }
        if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0,
           let address, address.pointee.sa_family == sa_family_t(AF_INET) {
            var ipv4 = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if ipv4.s_addr != 0, inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(buffer.count)) != nil {
                addresses.insert(String(cString: buffer))
            }
        }
        guard flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0, !addresses.isEmpty else { return }
        guard addresses.count == 1, let ipv4 = addresses.first else {
            return finish(.failure(PairingEndpointError.nativeAmbiguousAddress))
        }
        finish(.success("\(ipv4):\(port)"))
    }

    private func finish(_ result: Result<String, Error>) {
        guard !finished else { return }
        finished = true
        if let resolveRef { DNSServiceRefDeallocate(resolveRef) }
        if let addressRef { DNSServiceRefDeallocate(addressRef) }
        resolveRef = nil
        addressRef = nil
        continuation?.resume(with: result)
        continuation = nil
        // Callbacks cannot run after deallocation on this queue, so the context can be released.
        retained?.release()
        retained = nil
    }
}

private func dnssdResolveCallback(
    _ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32, _ error: DNSServiceErrorType,
    _ fullName: UnsafePointer<CChar>?, _ host: UnsafePointer<CChar>?, _ port: UInt16,
    _ txtLength: UInt16, _ txt: UnsafePointer<UInt8>?, _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    Unmanaged<DNSSDResolveOperation>.fromOpaque(context).takeUnretainedValue()
        .resolved(error: error, interface: interface, host: host, networkPort: port)
}

private func dnssdAddressCallback(
    _ ref: DNSServiceRef?, _ flags: DNSServiceFlags, _ interface: UInt32, _ error: DNSServiceErrorType,
    _ host: UnsafePointer<CChar>?, _ address: UnsafePointer<sockaddr>?, _ ttl: UInt32,
    _ context: UnsafeMutableRawPointer?
) {
    guard let context else { return }
    Unmanaged<DNSSDResolveOperation>.fromOpaque(context).takeUnretainedValue()
        .address(error: error, flags: flags, address: address)
}
