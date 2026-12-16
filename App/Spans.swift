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

    /// Sets `outcome` and ends the span, recording `error` with `Telemetry.record(_:on:)` or, when `failed`, the
    /// error status.
    func end(outcome: String, failed: Bool = false, error: (any Error)? = nil) {
        span.setAttribute(key: "outcome", value: outcome)
        if let error {
            Telemetry.record(error, on: span)
        } else if failed {
            span.status = .error(description: outcome)
        }
        span.end()
    }
}
