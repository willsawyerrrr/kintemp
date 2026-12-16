import CloudKit
import Foundation
import OpenTelemetryApi

/// A span started and ended across callbacks, where `Telemetry.withSpan`'s closure cannot reach (CoreBluetooth
/// delegate methods).
final class OperationSpan {
    private let span: any Span

    init(_ name: String, kind: SpanKind = .internal, attributes: Log.Attributes = [:]) {
        span = Telemetry.startSpan(name, kind, attributes)
    }

    func set(_ key: String, _ value: AttributeValue) {
        span.setAttribute(key: key, value: value)
    }

    func event(_ name: String) {
        span.addEvent(name: name)
    }

    /// Runs `body` with this span current, so its logs carry the span's trace context.
    func withCurrent<T>(_ body: () throws -> T) rethrows -> T {
        try Telemetry.$spanContext.withValue(span.context, operation: body)
    }

    /// Sets `outcome` and ends the span, recording `error` and setting the error status when `failed`.
    func end(outcome: String, failed: Bool = false, error: (any Error)? = nil) {
        span.setAttribute(key: "outcome", value: outcome)
        if let error {
            span.setAttribute(key: "error.type", value: error.errorType)
            Telemetry.record(error, on: span)
        } else if failed {
            span.status = .error(description: outcome)
        }
        span.end()
    }
}

extension Telemetry {
    /// `withSpan` as a client span for a CloudKit call, adding `error.type` (the `CKError` code) when it throws.
    nonisolated(nonsending) static func withCloudKitSpan<T>(
        _ name: String,
        attributes: Log.Attributes = [:],
        _ operation: nonisolated(nonsending) (any Span) async throws -> T
    ) async throws -> T {
        try await withSpan(name, kind: .client, attributes: attributes) { span in
            do {
                return try await operation(span)
            } catch {
                span.setAttribute(key: "error.type", value: error.errorType)
                throw error
            }
        }
    }
}

extension Error {
    /// The `CKError` code name, else the error's type name: low-cardinality and free of record contents.
    var errorType: String {
        (self as? CKError).map { "CKError.\($0.code.name)" } ?? String(describing: type(of: self))
    }
}
