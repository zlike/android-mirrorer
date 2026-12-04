import ADBKit
import Foundation
import ScrcpyCore

struct ScrcpyADBAdapter: ScrcpyADBTransport {
    let client: ADBClient
    let serial: String

    func push(local: URL, remote: String) async throws {
        try await client.push(serial: serial, local: local, remote: remote)
    }

    func forward(abstractSocket: String) async throws -> UInt16 {
        try await client.forwardTCP(serial: serial, remote: "localabstract:\(abstractSocket)")
    }

    func removeForward(port: UInt16) async throws {
        try await client.removeForward(serial: serial, local: "tcp:\(port)")
    }

    func launch(arguments: [String]) async throws -> any ScrcpyServerProcess {
        guard let assignment = arguments.first, assignment.hasPrefix("CLASSPATH=") else {
            throw ADBError.invalidInput("Expected a scrcpy CLASSPATH assignment.")
        }
        let process = try await client.launchShell(serial: serial, arguments: ["/system/bin/env"] + arguments)
        return ScrcpyProcessAdapter(process: process)
    }

    func removeFile(remote: String) async throws {
        _ = try await client.shell(serial: serial, arguments: ["rm", "-f", "--", remote])
    }
}

private struct ScrcpyProcessAdapter: ScrcpyServerProcess {
    let process: any ADBRunningProcess
    let output: Task<Void, Error>

    init(process: any ADBRunningProcess) {
        self.process = process
        output = Task {
            for try await _ in process.output {}
        }
    }

    func stopAndWait() async throws {
        try await process.stopAndWait()
        do {
            try await output.value
        } catch is CancellationError {
            // Stopping the owned ADB process cancels its output stream.
        }
    }
}
