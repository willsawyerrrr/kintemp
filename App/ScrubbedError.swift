import CloudKit
import Foundation

extension Error {
    /// Codes and counts only (e.g. `CKError 2 partialFailure {11 unknownItem ×3}`), never error text, record
    /// names or `userInfo`: safe to export.
    var exportDescription: String {
        if let error = self as? ScrubbedError { return error.description }
        guard let error = self as? CKError else {
            let error = self as NSError
            return "\(error.domain) \(error.code)"
        }
        var text = "CKError \(error.code.rawValue) \(error.code.name)"
        if let retryAfter = error.retryAfterSeconds { text += " retry after \(Int(retryAfter))s" }
        if error.code == .partialFailure, let failures = error.partialErrorsByItemID {
            let counts = Dictionary(grouping: failures.values.map(\.exportDescription), by: \.self)
            text += " {" + counts.keys.sorted().map { "\($0) ×\(counts[$0]!.count)" }.joined(separator: "; ") + "}"
        }
        return text
    }

    /// This error reduced to `errorType`, its code and `exportDescription`, for spans and logs.
    var scrubbed: ScrubbedError {
        ScrubbedError(type: errorType, code: (self as NSError).code, description: exportDescription)
    }
}

/// An error carrying only another error's type, code and `exportDescription`: its description,
/// `localizedDescription` and `userInfo` hold nothing else.
struct ScrubbedError: CustomNSError, CustomStringConvertible {
    let type: String
    let code: Int
    let description: String

    var errorCode: Int { code }
    var errorUserInfo: [String: Any] { [NSLocalizedDescriptionKey: description] }
}

extension Log {
    /// Logs at error severity with `exception.type` and `exception.message` from `cause`'s `errorType` and
    /// `exportDescription`, never its text.
    func error(_ message: String, cause: (any Error)?, attributes: Attributes = [:]) {
        error(
            message, attributes: attributes.merging(Self.exceptionAttributes(scrubbing: cause)) { current, _ in current })
    }

    /// `exception.type` and `exception.message` from `error`'s `errorType` and `exportDescription`.
    static func exceptionAttributes(scrubbing error: (any Error)?) -> Attributes {
        guard let error else { return [:] }
        return ["exception.type": .string(error.errorType), "exception.message": .string(error.exportDescription)]
    }
}
