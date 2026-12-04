import Foundation

/// App the scrcpy server launches on a new virtual display. Most phone launchers do not
/// draw on secondary displays, so without an app the virtual display stays empty.
enum VirtualDisplayApp {
    static let appKey = "virtualDisplayApp"
    static let systemBarsKey = "virtualDisplaySystemBars"

    /// Package names are sent as-is; anything else becomes a scrcpy `?label` search,
    /// which the server resolves only when exactly one installed app matches.
    static func controlName(_ input: String?) -> String? {
        let value = (input ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains(where: \.isNewline) else { return nil }
        let name = isPackageName(value) || value.hasPrefix("?") || value.hasPrefix("+") ? value : "?" + value
        return name.utf8.count <= 255 ? name : nil
    }

    static func isPackageName(_ value: String) -> Bool {
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count >= 2 && segments.allSatisfy { segment in
            guard let first = segment.first, first.isASCII, first.isLetter else { return false }
            return segment.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        }
    }
}
