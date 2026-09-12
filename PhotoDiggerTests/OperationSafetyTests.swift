import Foundation
import XCTest
@testable import PhotoDigger

/// Shared execution-safety path: the mutation closure must never run unless
/// held by a confirmed, matching, unconsumed confirmation token. Proven here
/// with a temporary filesystem marker: any closure invocation writes the
/// marker, so "no marker" is direct evidence of "no mutation".
final class OperationSafetyTests: XCTestCase {
    private var tempDir: URL!
    private var marker: URL!
    private var recordedLog: [LogMessage] = []

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OperationSafety-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        marker = tempDir.appendingPathComponent("mutated")
        recordedLog = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        marker = nil
        super.tearDown()
    }

    private func logRecorder() -> (String) -> Void {
        return { [self] in self.recordedLog.append(LogMessage(message: $0)) }
    }

    private func fixtureItems(_ extra: [OperationPreviewItem] = []) -> [OperationPreviewItem] {
        [
            OperationPreviewItem(path: tempDir.appendingPathComponent("a.jpg").path, action: "Sposta"),
            OperationPreviewItem(path: tempDir.appendingPathComponent("b.jpg").path, action: "Copia"),
        ] + extra
    }

    /// Builds the shared runner: the mutate closure (the only place the
    /// marker may be written) logs the run, writes the marker, then applies
    /// the per-file behavior chosen by the test. The handler also logs each
    /// per-file outcome, as every real workflow must.
    private func makeRunner(_ log: @escaping (String) -> Void,
                            _ perFile: @escaping (Int, OperationPreviewItem) -> FileResult)
        -> OperationRunner {
        OperationRunner(log: log) { _, preview, mutate in
            let results = try await mutate { items in
                log("Esecuzione: \(items.count) file")
                try? FileManager.default.createFile(atPath: self.marker.path, contents: Data())
                return items.enumerated().map { perFile($0.offset, $0.element) }
            }
            for (item, result) in zip(preview.items, results) {
                switch result.outcome {
                case .succeeded: log("OK: \(item.path)")
                case .failed(let reason): log("Fallito: \(item.path) — \(reason)")
                case .skipped(let reason): log("Saltato: \(item.path) — \(reason)")
                }
            }
            return results
        }
    }

    private func alwaysRunsMutate(_ log: @escaping (String) -> Void) -> OperationRunner {
        makeRunner(log) { _, item in FileResult(item: item, outcome: .succeeded) }
    }

    // MARK: - Rejection: closure never invoked

    func testMissingConfirmationNeverMutates() async throws {
        let preview = OperationPreview(items: fixtureItems())
        let runner = alwaysRunsMutate(logRecorder())
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "marker must start absent")

        let outcome = try await runner.run(preview: preview, confirmation: nil)
        XCTAssertEqual(outcome.status, .rejected(.missingConfirmation))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "a missing confirmation must never invoke the mutation closure")
    }

    func testCancelledConfirmationNeverMutates() async throws {
        let preview = OperationPreview(items: fixtureItems())
        let runner = alwaysRunsMutate(logRecorder())
        let token = preview.token
        let cancelled = OperationConfirmation(token: token, confirmed: false)

        let outcome = try await runner.run(preview: preview, confirmation: cancelled)
        XCTAssertEqual(outcome.status, .rejected(.cancelled))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "a cancelled confirmation must never invoke the mutation closure")
    }

    func testMismatchedConfirmationNeverMutates() async throws {
        let preview = OperationPreview(items: fixtureItems())
        let other = OperationPreview(items: [
            OperationPreviewItem(path: tempDir.appendingPathComponent("c.jpg").path, action: "Sposta"),
        ])
        let runner = alwaysRunsMutate(logRecorder())
        let staleToken = other.token
        let mismatched = OperationConfirmation(token: staleToken, confirmed: true)

        let outcome = try await runner.run(preview: preview, confirmation: mismatched)
        XCTAssertEqual(outcome.status, .rejected(.mismatchedToken))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "a confirmation bound to a different preview must never invoke the mutation closure")
    }

    func testReusedConfirmationNeverMutates() async throws {
        let preview = OperationPreview(items: fixtureItems())
        let runner = alwaysRunsMutate(logRecorder())
        let confirmation = OperationConfirmation(token: preview.token, confirmed: true)

        let first = try await runner.run(preview: preview, confirmation: confirmation)
        XCTAssertEqual(first.status, .completed, "the first run must complete")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path), "the first run must mutate")

        let second = try await runner.run(preview: preview, confirmation: confirmation)
        XCTAssertEqual(second.status, .rejected(.reusedConfirmation),
                       "a confirmation must be consumable at most once")
        let count = try FileManager.default.contentsOfDirectory(atPath: tempDir.path).count
        XCTAssertEqual(count, 1, "the reused confirmation must not mutate again")
    }

    func testStaleConfirmationNeverMutates() async throws {
        let preview = OperationPreview(items: fixtureItems())
        let runner = alwaysRunsMutate(logRecorder())
        // The user confirms this exact preview.
        let confirmation = runner.issueConfirmation(for: preview).accepted()

        // The preview changed after the user confirmed (new item added).
        var changed = preview
        changed.items.append(OperationPreviewItem(path: tempDir.appendingPathComponent("c.jpg").path, action: "Sposta"))

        let outcome = try await runner.run(preview: changed, confirmation: confirmation)
        XCTAssertEqual(outcome.status, .rejected(.stalePreview),
                       "a preview that changed after confirmation must be rejected as stale")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path),
                       "a stale confirmation must never invoke the mutation closure")
    }

    // MARK: - Happy path: runs exactly once

    func testConfirmedPreviewRunsOnceAndConsumesConfirmation() async throws {
        let preview = OperationPreview(items: fixtureItems())
        let runner = alwaysRunsMutate(logRecorder())
        let confirmation = OperationConfirmation(token: preview.token, confirmed: true)

        let outcome = try await runner.run(preview: preview, confirmation: confirmation)
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path),
                      "a valid confirmation must run the operation")
        XCTAssertEqual(outcome.results?.count, 2)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: tempDir.path).count == 1,
                      "the operation must run exactly once")
        XCTAssertTrue(recordedLog.contains { $0.message.hasPrefix("Esecuzione: 2 file") },
                      "the run must be visible in the log")
    }

    // MARK: - Token stability and invalidation

    func testSameItemsProduceSameTokenAndAnyChangeInvalidates() {
        let items = fixtureItems()
        XCTAssertEqual(OperationPreview(items: items).token, OperationPreview(items: items).token,
                       "identical previews must be stably identified")

        var reordered = items
        reordered.swapAt(0, 1)
        XCTAssertNotEqual(OperationPreview(items: reordered).token, OperationPreview(items: items).token)

        var extra = items
        extra.append(OperationPreviewItem(path: tempDir.appendingPathComponent("c.jpg").path, action: "Sposta"))
        XCTAssertNotEqual(OperationPreview(items: extra).token, OperationPreview(items: items).token)

        var edited = items
        edited[0] = OperationPreviewItem(path: items[0].path, action: "Rinomina")
        XCTAssertNotEqual(OperationPreview(items: edited).token, OperationPreview(items: items).token)

        let empty = OperationPreview(items: [])
        XCTAssertNotEqual(empty.token, OperationPreview(items: items).token)
    }

    // MARK: - Mixed per-file outcomes

    func testMixedOutcomesAreRetainedAndLogged() async throws {
        let items = fixtureItems([OperationPreviewItem(path: tempDir.appendingPathComponent("c.jpg").path, action: "Sposta")])
        let preview = OperationPreview(items: items)
        let runner = makeRunner(logRecorder()) { index, item in
            switch index {
            case 0: return FileResult(item: item, outcome: .succeeded)
            case 1: return FileResult(item: item, outcome: .failed(reason: "permesso negato"))
            default: return FileResult(item: item, outcome: .skipped(reason: "già presente"))
            }
        }
        let confirmation = OperationConfirmation(token: preview.token, confirmed: true)

        let outcome = try await runner.run(preview: preview, confirmation: confirmation)
        XCTAssertEqual(outcome.status, .completed)
        let results = try XCTUnwrap(outcome.results)
        XCTAssertEqual(results.count, 3, "per-file results must be retained, one per preview item")
        if case .succeeded = results[0].outcome {} else { XCTFail("first file must succeed") }
        guard case .failed(let reason) = results[1].outcome else {
            return XCTFail("second file must fail")
        }
        XCTAssertEqual(reason, "permesso negato", "the failure reason must be retained")
        guard case .skipped = results[2].outcome else {
            return XCTFail("third file must be skipped")
        }
        XCTAssertTrue(recordedLog.contains { $0.message.hasPrefix("OK:") },
                      "successes must be logged")
        XCTAssertTrue(recordedLog.contains { $0.message.hasPrefix("Fallito:") && $0.message.contains("permesso negato") },
                      "failures must be logged with their reason")
        XCTAssertTrue(recordedLog.contains { $0.message.hasPrefix("Saltato:") },
                      "skips must be logged")
        XCTAssertTrue(recordedLog.contains { $0.message.hasPrefix("Esecuzione: 3 file") },
                      "the run itself must be logged")
        XCTAssertTrue(recordedLog.allSatisfy { !$0.message.isEmpty },
                      "every log message must carry a non-empty, non-sensitive text")
    }

    // MARK: - Log messages

    func testLogMessagesCarryTimestampAndText() {
        let before = Date()
        let message = LogMessage(message: "avvio")
        let after = Date()
        XCTAssertGreaterThanOrEqual(message.timestamp, before)
        XCTAssertLessThanOrEqual(message.timestamp, after)
        XCTAssertEqual(message.message, "avvio")
    }
}
