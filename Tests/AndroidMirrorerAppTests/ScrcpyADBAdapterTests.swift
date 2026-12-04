import ADBKit
import Foundation
import Testing
@testable import AndroidMirrorerApp

private actor LaunchRecorder {
    private(set) var command: ADBCommand?

    func record(_ command: ADBCommand) {
        self.command = command
    }
}

private struct TestRunner: ADBCommandRunning {
    let recorder: LaunchRecorder

    func stream(_ command: ADBCommand) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish(throwing: ADBError.invalidInput("Unexpected command")) }
    }

    func launch(_ command: ADBCommand) async throws -> any ADBRunningProcess {
        await recorder.record(command)
        return TestProcess()
    }
}

private struct TestProcess: ADBRunningProcess {
    var output: AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func wait() async throws {}
    func stopAndWait() async throws {}
}

@Test func scrcpyLaunchUsesEnvAndRetainsLiteralArgumentQuoting() async throws {
    let recorder = LaunchRecorder()
    let client = try ADBClient(
        executable: URL(fileURLWithPath: "/usr/bin/true"),
        runner: TestRunner(recorder: recorder)
    )
    let adapter = ScrcpyADBAdapter(client: client, serial: "device")

    let process = try await adapter.launch(arguments: [
        "CLASSPATH=/data/local/tmp/test.jar", "app_process", "/", "argument with spaces"
    ])
    let command = await recorder.command
    #expect(command?.arguments == [
        "-s", "device", "shell", "-T",
        "'/system/bin/env' 'CLASSPATH=/data/local/tmp/test.jar' 'app_process' '/' 'argument with spaces'"
    ])
    try await process.stopAndWait()
}
