import ADBKit
import CryptoKit
import Foundation
import ScrcpyCore

/// App the scrcpy server launches on a new virtual display. Most phone launchers do not
/// draw on secondary displays, so without an app the virtual display stays empty.
enum VirtualDisplayApp {
    static let appKey = "virtualDisplayApp"
    static let systemBarsKey = "virtualDisplaySystemBars"

    struct App: Equatable {
        let name: String
        let package: String
    }

    enum Request: Equatable {
        /// Sent to the server unchanged: a package name or an explicit `?label` search.
        case direct(String)
        /// A label resolved on the Mac to an exact package, because scrcpy's own label
        /// search is a prefix match that launches nothing when several apps match.
        case label(String, forceStop: Bool)
    }

    enum ResolutionError: LocalizedError, Equatable {
        case notFound(String)
        case ambiguous(String, [String])
        case listingFailed

        var errorDescription: String? {
            switch self {
            case .notFound(let name):
                "No launchable app named “\(name)” was found. Enter its exact name or package name."
            case .ambiguous(let name, let matches):
                "“\(name)” matches several apps (\(matches.joined(separator: ", "))). Enter the exact name or package name."
            case .listingFailed:
                "Could not list the phone's apps to find the app to open. Enter a package name instead."
            }
        }
    }

    static func request(_ input: String?) -> Request? {
        let value = (input ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isNewline), value.utf8.count < 255 else { return nil }
        if value.hasPrefix("?") || isPackageName(value) { return .direct(value) }
        if value.hasPrefix("+") {
            let rest = String(value.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard !rest.isEmpty, !rest.hasPrefix("?") else { return .direct(value) }
            return isPackageName(rest) ? .direct("+" + rest) : .label(rest, forceStop: true)
        }
        return .label(value, forceStop: false)
    }

    static func isPackageName(_ value: String) -> Bool {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count >= 2 && segments.allSatisfy { segment in
            guard let first = segment.first, first.isASCII, first.isLetter else { return false }
            return segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        }
    }

    /// Parses scrcpy 3.3.4 `list_apps` output (`LogUtils.buildAppListMessage`): one
    /// ` * name<pad> package` (system) or ` - name<pad> package` line per app; names of 30+
    /// characters are followed by a line holding only indentation and the package.
    static func parseAppList(_ output: String) -> [App] {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        var apps: [App] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            guard line.hasPrefix(" * ") || line.hasPrefix(" - ") else { continue }
            let rest = String(line.dropFirst(3))
            if index < lines.count, lines[index].hasPrefix("    ") {
                let package = lines[index].trimmingCharacters(in: .whitespaces)
                if isPackageName(package) {
                    index += 1
                    let name = rest.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { apps.append(App(name: name, package: package)) }
                    continue
                }
            }
            let trimmed = rest.trimmingCharacters(in: .whitespaces)
            guard let split = trimmed.lastIndex(of: " ") else { continue }
            let package = String(trimmed[trimmed.index(after: split)...])
            let name = trimmed[..<split].trimmingCharacters(in: .whitespaces)
            if isPackageName(package), !name.isEmpty { apps.append(App(name: name, package: package)) }
        }
        return apps
    }

    /// Exact (case-insensitive) label first, then a unique prefix match.
    static func resolve(_ name: String, in apps: [App]) throws -> String {
        func unique(_ matches: [App]) -> [App] {
            var seen = Set<String>()
            return matches.filter { seen.insert($0.package).inserted }
        }
        let exact = unique(apps.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame })
        if exact.count == 1 { return exact[0].package }
        if exact.count > 1 { throw ResolutionError.ambiguous(name, candidates(exact)) }
        let prefix = unique(apps.filter { $0.name.lowercased().hasPrefix(name.lowercased()) })
        if prefix.count == 1 { return prefix[0].package }
        if prefix.count > 1 { throw ResolutionError.ambiguous(name, candidates(prefix)) }
        throw ResolutionError.notFound(name)
    }

    private static func candidates(_ apps: [App]) -> [String] {
        let names = apps.prefix(4).map(\.name)
        return apps.count > 4 ? names + ["…"] : names
    }

    /// Runs the bundled, digest-checked server once in list mode. The output stays in
    /// memory and is never logged; list mode unlinks its own JAR, and `rm -f` is a fallback.
    static func listApps(client: ADBClient, serial: String, serverURL: URL) async throws -> [App] {
        let bytes = try Data(contentsOf: serverURL)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard digest == ScrcpySession.serverSHA256 else { throw ScrcpySessionError.invalidServerDigest }
        let remote = String(format: "/data/local/tmp/scrcpy-server-apps-%08x.jar", UInt32.random(in: 0...0x7fff_ffff))
        try await client.push(serial: serial, local: serverURL, remote: remote)
        let output: String
        do {
            output = try await client.shell(serial: serial, arguments: [
                "/system/bin/env", "CLASSPATH=\(remote)", "app_process", "/",
                "com.genymobile.scrcpy.Server", ScrcpySession.serverVersion, "list_apps=true"
            ], timeout: 30)
        } catch {
            _ = try? await client.shell(serial: serial, arguments: ["rm", "-f", "--", remote])
            throw error
        }
        _ = try? await client.shell(serial: serial, arguments: ["rm", "-f", "--", remote])
        let apps = parseAppList(output)
        guard !apps.isEmpty else { throw ResolutionError.listingFailed }
        return apps
    }
}
