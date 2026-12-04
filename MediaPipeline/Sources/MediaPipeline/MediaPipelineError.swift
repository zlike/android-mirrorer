import Foundation

public enum MediaPipelineError: Error, LocalizedError {
    case invalidData(String)
    case unsupported(String)
    case operationFailed(String, Int32)
    case unavailable(String)

    public var errorDescription: String? {
        switch self {
        case .invalidData(let detail): return "Invalid media data: \(detail)"
        case .unsupported(let detail): return "Unsupported media: \(detail)"
        case .operationFailed(let operation, let status): return "\(operation) failed (\(status))"
        case .unavailable(let detail): return "Media unavailable: \(detail)"
        }
    }
}
