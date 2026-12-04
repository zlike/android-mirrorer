import Foundation
import Darwin

public struct ADBCommand: Sendable {
    public let executable: URL
    public let arguments: [String]
    public let timeout: TimeInterval?
    /// Short input (at most 4096 bytes), never logged or placed in process arguments.
    public let standardInput: Data?

    public init(executable: URL, arguments: [String], timeout: TimeInterval? = 30, standardInput: Data? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.timeout = timeout
        self.standardInput = standardInput
    }
}

public protocol ADBCommandRunning: Sendable {
    /// Stdout chunks; nonzero exit, launch failures, timeout and cancellation must throw.
    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error>
    func launch(_ command: ADBCommand) async throws -> any ADBRunningProcess
}

public protocol ADBRunningProcess: Sendable {
    var output: AsyncThrowingStream<Data, Error> { get }
    func wait() async throws
    /// Cancels the local ADB process and waits for it to be reaped.
    func stopAndWait() async throws
}

public extension ADBCommandRunning {
    func launch(_ command: ADBCommand) async throws -> any ADBRunningProcess {
        throw ADBError.invalidInput("This ADB runner does not support owned processes.")
    }
}

public struct ADBProcessRunner: ADBCommandRunning {
    public init() {}

    public func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let execution = ProcessExecution()
            continuation.onTermination = { _ in execution.cancel() }
            DispatchQueue.global(qos: .utility).async {
                execution.run(command, continuation: continuation)
            }
        }
    }

    public func launch(_ command: ADBCommand) async throws -> any ADBRunningProcess {
        let execution = ProcessExecution()
        let completion = ProcessCompletion()
        let output = AsyncThrowingStream<Data, Error>.makeStream()
        output.continuation.onTermination = { _ in execution.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (started: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    execution.run(command, continuation: output.continuation,
                                  onLaunch: { started.resume(with: $0) },
                                  onFinish: { completion.finish($0) })
                }
            }
        } onCancel: { execution.cancel() }
        let owner = OwnedProcess(output: output.stream, execution: execution, completion: completion)
        if Task.isCancelled {
            try await owner.stopAndWait()
            throw CancellationError()
        }
        return owner
    }
}

private final class OwnedProcess: ADBRunningProcess {
    let output: AsyncThrowingStream<Data, Error>
    private let execution: ProcessExecution
    private let completion: ProcessCompletion

    init(output: AsyncThrowingStream<Data, Error>, execution: ProcessExecution, completion: ProcessCompletion) {
        self.output = output
        self.execution = execution
        self.completion = completion
    }

    func wait() async throws { try await completion.wait() }

    func stopAndWait() async throws {
        execution.cancel()
        do { try await completion.wait() }
        catch is CancellationError { /* Requested termination is successful cleanup. */ }
    }

    deinit { execution.cancel() }
}

private final class ProcessCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiters: [CheckedContinuation<Void, Error>] = []

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func finish(_ result: Result<Void, Error>) {
        lock.lock()
        self.result = result
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume(with: result) }
    }
}

private final class ProcessExecution: @unchecked Sendable {
    private let lock = NSLock()
    private let process = Process()
    private var cancelled = false
    private var timedOut = false
    private var terminationRequested = false

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
        terminateLocked()
    }

    private func terminateLocked() {
        guard process.isRunning, !terminationRequested else { return }
        terminationRequested = true
        process.terminate()
        // A stuck/ignoring child must not prevent stopAndWait from completing.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [self] in
            lock.lock()
            defer { lock.unlock() }
            if process.isRunning { Darwin.kill(process.processIdentifier, SIGKILL) }
        }
    }

    func run(
        _ command: ADBCommand,
        continuation: AsyncThrowingStream<Data, Error>.Continuation,
        onLaunch: @Sendable (Result<Void, Error>) -> Void = { _ in },
        onFinish: @Sendable (Result<Void, Error>) -> Void = { _ in }
    ) {
        func finish(_ result: Result<Void, Error>) {
            switch result {
            case .success: continuation.finish()
            case .failure(let error): continuation.finish(throwing: error)
            }
            onFinish(result)
        }
        if let timeout = command.timeout, !timeout.isFinite || timeout < 0 {
            let error = ADBError.invalidInput("ADB command timeout must be finite and nonnegative.")
            onLaunch(.failure(error))
            finish(.failure(error))
            return
        }
        let output = Pipe()
        let errors = Pipe()
        let input: Pipe?
        if let data = command.standardInput {
            guard data.count <= 4096 else {
                let error = ADBError.invalidInput("ADB command input exceeds 4096 bytes.")
                onLaunch(.failure(error))
                finish(.failure(error))
                return
            }
            input = Pipe()
            do {
                // This bounded prefill fits in a pipe before launch, avoiding a writer
                // thread, SIGPIPE after child exit, and a secret-bearing temporary file.
                try input?.fileHandleForWriting.write(contentsOf: data)
                try input?.fileHandleForWriting.close()
            } catch {
                onLaunch(.failure(error))
                finish(.failure(error))
                return
            }
        } else {
            input = nil
        }
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = input?.fileHandleForReading ?? FileHandle.nullDevice
        lock.lock()
        if cancelled {
            lock.unlock()
            onLaunch(.failure(CancellationError()))
            finish(.failure(CancellationError()))
            return
        }
        do {
            try process.run()
            lock.unlock()
            onLaunch(.success(()))
        } catch {
            lock.unlock()
            onLaunch(.failure(error))
            finish(.failure(error))
            return
        }

        let deadline = DispatchWorkItem { [self] in
            lock.lock()
            defer { lock.unlock() }
            if process.isRunning {
                timedOut = true
                terminateLocked()
            }
        }
        if let timeout = command.timeout {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
        }
        // Drain both pipes concurrently: a full stderr pipe must not deadlock stdout.
        let stderr = StderrCapture()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            stderr.read(errors.fileHandleForReading)
            group.leave()
        }
        do {
            while let data = try readPipeChunk(output.fileHandleForReading) {
                continuation.yield(data)
            }
            process.waitUntilExit()
            group.wait()
            deadline.cancel()
            lock.lock()
            let wasCancelled = cancelled
            let didTimeOut = timedOut
            lock.unlock()
            if didTimeOut { finish(.failure(ADBError.timedOut)) }
            else if wasCancelled { finish(.failure(CancellationError())) }
            else if process.terminationStatus != 0 {
                finish(.failure(ADBError.commandFailed(status: process.terminationStatus, message: stderr.text)))
            } else if let error = stderr.error { finish(.failure(error)) }
            else { finish(.success(())) }
        } catch {
            cancel()
            process.waitUntilExit()
            group.wait()
            deadline.cancel()
            finish(.failure(error))
        }
    }
}

private final class StderrCapture: @unchecked Sendable {
    private var data = Data()
    private(set) var error: Error?
    var text: String { String(decoding: data, as: UTF8.self) }

    func read(_ handle: FileHandle) {
        do {
            while let chunk = try readPipeChunk(handle) {
                // Preserve diagnostics without unbounded growth during long tracking sessions.
                data.append(chunk)
                if data.count > 65_536 { data.removeFirst(data.count - 65_536) }
            }
        } catch { self.error = error }
    }
}

/// FileHandle.read(upToCount:) may fill its requested count before returning on pipes.
/// A POSIX read returns the available bytes, keeping sparse track-devices events live.
private func readPipeChunk(_ handle: FileHandle) throws -> Data? {
    var data = Data(count: 65_536)
    while true {
        let count = data.withUnsafeMutableBytes {
            Darwin.read(handle.fileDescriptor, $0.baseAddress, $0.count)
        }
        if count == 0 { return nil }
        if count > 0 {
            data.removeSubrange(count..<data.count)
            return data
        }
        if errno != EINTR {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
