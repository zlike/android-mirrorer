import Foundation

public enum ReconnectEvent: Equatable, Sendable {
    case connecting(serviceID: String, attempt: Int)
    case connected(serviceID: String)
    case failed(serviceID: String, attempt: Int, reason: String)
    case exhausted(serviceID: String)
}

/// Reconnects only caller-approved connection services; advertisements are not proof of trust.
public actor WirelessReconnect {
    public nonisolated let events: AsyncStream<ReconnectEvent>
    private let continuation: AsyncStream<ReconnectEvent>.Continuation
    private let connect: @Sendable (String) async throws -> Void
    private let sleep: @Sendable (UInt64) async throws -> Void
    private var approvedServiceIDs: Set<String> = []
    private var current: [String: WirelessService] = [:]
    private var jobs: [String: Task<Void, Never>] = [:]
    private var generations: [String: UUID] = [:]
    private let delays: [UInt64] = [1, 2, 5, 15]

    public init(client: ADBClient) {
        self.init(connect: { address in _ = try await client.connect(address: address) })
    }

    public init(
        connect: @escaping @Sendable (String) async throws -> Void,
        sleep: @escaping @Sendable (UInt64) async throws -> Void = {
            try await Task.sleep(nanoseconds: $0 * 1_000_000_000)
        }
    ) {
        let stream = AsyncStream<ReconnectEvent>.makeStream()
        events = stream.stream
        continuation = stream.continuation
        self.connect = connect
        self.sleep = sleep
    }

    /// Persist approved IDs in app settings if reconnection across app launches is desired.
    public func setApprovedServiceIDs(_ ids: Set<String>) {
        let newlyApproved = ids.subtracting(approvedServiceIDs)
        approvedServiceIDs = ids
        for id in Array(jobs.keys) where !ids.contains(id) { cancel(id) }
        for id in newlyApproved {
            if let service = current[id] { start(service) }
        }
    }

    /// Supply complete NWBrowser snapshots. Identical snapshots never reset retry exhaustion.
    public func update(_ services: [WirelessService]) {
        var next: [String: WirelessService] = [:]
        for service in services where service.kind == .connect { next[service.id] = service }
        for id in current.keys where next[id] != current[id] { cancel(id) }
        let previous = current
        current = next
        for (id, service) in next where approvedServiceIDs.contains(id) && previous[id] != service {
            start(service)
        }
    }

    /// Stop pending attempts without disconnecting an already established Wi-Fi transport.
    public func stop() {
        for id in Array(jobs.keys) { cancel(id) }
        current.removeAll()
    }

    private func cancel(_ id: String) {
        jobs.removeValue(forKey: id)?.cancel()
        generations.removeValue(forKey: id)
    }

    private func start(_ service: WirelessService) {
        cancel(service.id)
        let generation = UUID()
        generations[service.id] = generation
        jobs[service.id] = Task { [weak self] in
            await self?.attempt(service, generation: generation)
        }
    }

    private func attempt(_ service: WirelessService, generation: UUID) async {
        defer {
            if generations[service.id] == generation {
                jobs.removeValue(forKey: service.id)
                generations.removeValue(forKey: service.id)
            }
        }
        for index in 0...delays.count {
            guard !Task.isCancelled, generations[service.id] == generation else { return }
            if index > 0 {
                do { try await sleep(delays[index - 1]) }
                catch {
                    if !Task.isCancelled {
                        continuation.yield(.failed(serviceID: service.id, attempt: index, reason: error.localizedDescription))
                        continuation.yield(.exhausted(serviceID: service.id))
                    }
                    return
                }
            }
            guard !Task.isCancelled, generations[service.id] == generation else { return }
            continuation.yield(.connecting(serviceID: service.id, attempt: index + 1))
            do {
                try await connect(service.adbAddress)
                guard !Task.isCancelled, generations[service.id] == generation else { return }
                continuation.yield(.connected(serviceID: service.id))
                return
            } catch {
                guard !Task.isCancelled, generations[service.id] == generation else { return }
                continuation.yield(.failed(serviceID: service.id, attempt: index + 1, reason: error.localizedDescription))
            }
        }
        continuation.yield(.exhausted(serviceID: service.id))
    }

    deinit {
        for task in jobs.values { task.cancel() }
        continuation.finish()
    }
}
