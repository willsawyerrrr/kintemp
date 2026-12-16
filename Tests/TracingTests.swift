import CloudKit
import Foundation
import OpenTelemetryApi
import OpenTelemetrySdk
import Testing

@testable import Kintemp

/// Records every ended span; registered once as the global tracer provider's only processor.
private final class SpanRecorder: SpanProcessor, @unchecked Sendable {
    static let shared: SpanRecorder = {
        let recorder = SpanRecorder()
        OpenTelemetry.registerTracerProvider(tracerProvider: TracerProviderBuilder().add(spanProcessor: recorder).build())
        return recorder
    }()

    private let lock = NSLock()
    private var ended: [SpanData] = []
    let isStartRequired = false
    let isEndRequired = true

    func onStart(parentContext: SpanContext?, span: ReadableSpan) {}
    func onEnd(span: ReadableSpan) { lock.withLock { ended.append(span.toSpanData()) } }
    func shutdown(explicitTimeout: TimeInterval?) {}
    func forceFlush(timeout: TimeInterval?) {}

    /// Spans ended under a root span named `root`, which is unique per test, so concurrent tests don't mix.
    func spans(under root: String) -> [SpanData] {
        lock.withLock {
            guard let trace = ended.first(where: { $0.name == root })?.traceId else { return [] }
            return ended.filter { $0.traceId == trace && $0.name != root }
        }
    }
}

@MainActor private func traced(_ body: () async throws -> Void) async rethrows -> [SpanData] {
    let root = "test.\(UUID().uuidString)"
    _ = SpanRecorder.shared
    try await Telemetry.withSpan(root) { _ in try await body() }
    return SpanRecorder.shared.spans(under: root)
}

@MainActor @Suite struct TracingTests {
    @Test func householdPushCountsUploadsAndOutcome() async {
        let store = InMemoryReadingStore()
        let coordinator = ReadingSyncCoordinator(store: store, sync: FakeHouseholdSync())
        coordinator.record(ThermometerReading(profile: 1, celsius: 36.4, measuredAt: .now))
        let spans = await traced { _ = await coordinator.flush() }
        let push = spans.first { $0.name == "household.push" }
        #expect(push?.attributes["household.readings.uploaded"] == .int(1))
        #expect(push?.attributes["outcome"] == .string("completed"))
        #expect(push?.status.isError == false)
    }

    @Test func householdPushFailureSetsErrorStatus() async {
        let store = InMemoryReadingStore()
        let remote = FakeHouseholdSync()
        remote.failing = true
        let coordinator = ReadingSyncCoordinator(store: store, sync: remote)
        coordinator.record(ThermometerReading(profile: 1, celsius: 36.4, measuredAt: .now))
        let spans = await traced { _ = await coordinator.flush() }
        let push = spans.first { $0.name == "household.push" }
        #expect(push?.attributes["outcome"] == .string("failed"))
        #expect(push?.status.isError == true)
    }

    @Test func idleFlushEmitsNoSpan() async {
        let coordinator = ReadingSyncCoordinator(store: InMemoryReadingStore(), sync: FakeHouseholdSync())
        let spans = await traced { _ = await coordinator.flush() }
        #expect(spans.isEmpty)
    }

    @Test func cloudKitSpanIsClientAndRecordsErrorCode() async {
        let spans = await traced {
            _ = try? await Telemetry.withCloudKitSpan("cloudkit.test") { _ in throw CKError(.networkFailure) }
        }
        let span = spans.first { $0.name == "cloudkit.test" }
        #expect(span?.kind == .client)
        #expect(span?.attributes["error.type"] == .string("CKError.networkFailure"))
        #expect(span?.status.isError == true)
    }

    @Test func operationSpanEndsWithOutcome() async {
        let spans = await traced {
            let span = OperationSpan("thermometer.test", kind: .client)
            span.set("thermometer.readings", .int(3))
            span.end(outcome: "disconnected", failed: true)
        }
        let span = spans.first { $0.name == "thermometer.test" }
        #expect(span?.attributes["thermometer.readings"] == .int(3))
        #expect(span?.attributes["outcome"] == .string("disconnected"))
        #expect(span?.status.isError == true)
    }

    @Test func cloudKitSpanExportsNoRecordNames() async throws {
        let error = partialFailure()
        #expect(String(describing: error).contains(recordName))
        var thrown: (any Error)?
        let spans = await traced {
            do { try await Telemetry.withCloudKitSpan("cloudkit.scrub") { _ in throw error } } catch { thrown = error }
        }
        let span = try #require(spans.first { $0.name == "cloudkit.scrub" })
        let exported = "\(span.status) \(span.events.map(\.attributes)) \(span.attributes)"
        #expect(!exported.contains("reading-"))
        #expect(exported.contains("CKError 2 partialFailure {CKError 11 unknownItem ×2}"))
        #expect(span.attributes["error.type"] == .string("CKError.partialFailure"))
        #expect((thrown as? CKError)?.partialErrorsByItemID?.count == 2)
    }

    @Test func operationSpanExportsNoRecordNames() async {
        let spans = await traced { OperationSpan("thermometer.scrub").end(outcome: "failed", error: partialFailure()) }
        let span = spans.first { $0.name == "thermometer.scrub" }
        #expect(span.map { "\($0.status) \($0.events.map(\.attributes))" }?.contains("reading-") == false)
        #expect(span?.attributes["error.type"] == .string("CKError.partialFailure"))
    }

    @Test func logExceptionAttributesCarryCodesOnly() {
        let attributes = Log.exceptionAttributes(scrubbing: partialFailure())
        #expect(attributes["exception.type"] == .string("CKError.partialFailure"))
        #expect(attributes["exception.message"] == .string("CKError 2 partialFailure {CKError 11 unknownItem ×2}"))
        #expect(Log.exceptionAttributes(scrubbing: nil).isEmpty)
    }

    @Test func exportDescriptionOmitsNonCloudKitErrorText() {
        let error = NSError(domain: "com.apple.healthkit", code: 5, userInfo: [NSLocalizedDescriptionKey: "36.4 °C"])
        #expect(error.exportDescription == "com.apple.healthkit 5")
        #expect(!String(describing: error.scrubbed as NSError).contains("36.4"))
    }
}

private let recordName = "reading-1-1765432100-364"

/// A `CKError.partialFailure` whose partial errors are keyed by reading record IDs, as CloudKit returns them.
private func partialFailure() -> CKError {
    let zone = CKRecordZone.ID(zoneName: "Household")
    let failures: [CKRecord.ID: any Error] = [
        CKRecord.ID(recordName: recordName, zoneID: zone): CKError(.unknownItem),
        CKRecord.ID(recordName: "reading-2-1765432200-371", zoneID: zone): CKError(.unknownItem),
    ]
    return CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: failures])
}
