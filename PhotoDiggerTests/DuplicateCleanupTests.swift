import Foundation
import XCTest
@testable import PhotoDigger

/// Duplicate scanner, keeper-aware planning, collision-safe destination
/// naming and the quarantine executor, verified against a temporary
/// directory tree. The safety path (no mutation before confirmation) is
/// exercised through the shared OperationRunner exactly like the other
/// workflows.
final class DuplicateCleanupTests: XCTestCase {
    private var tempDir: URL!
    private var recordedLog: [LogMessage] = []

    override func setUp() {
        super.setUp()
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("DuplicateCleanup-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        // The scan root is nested one level so that the sibling
        // `photo_cleanup_review` quarantine folder (the whole feature's
        // contract) always lands inside this test's own temp directory.
        tempDir = sandbox.appendingPathComponent("library", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        recordedLog = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        super.tearDown()
    }

    private func logRecorder() -> (String) -> Void {
        return { [self] in self.recordedLog.append(LogMessage(message: $0)) }
    }

    private func write(_ relativePath: String, bytes: Data = Data((0..<64).map { UInt8($0 % 251) })) throws -> URL {
        let url = tempDir.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: url)
        return url
    }

    /// Builds a scan result straight from fixture files, hashing each one
    /// with the real hasher (no filesystem walk).
    private func scan(of urls: [URL]) throws -> DuplicateScanResult {
        let files = try urls.map { url in
            DuplicateFile(url: url, contentHash: try DuplicateHasher.sha256(of: url))
        }
        return DuplicateScanResult(files: files,
                                   groups: DuplicateScanner.group(byHash: files),
                                   skipped: [])
    }

    // MARK: - Scanning and grouping

    func testIdenticalContentGroupsTogether() async throws {
        let content = Data((0..<256).map { UInt8($0 % 251) })
        try write("a/one.jpg", bytes: content)
        try write("b/two.jpg", bytes: content)
        try write("c/three.jpg", bytes: Data((0..<256).map { UInt8(($0 + 7) % 251) }))

        let scan = await DuplicateScanner().scan(root: tempDir)
        XCTAssertTrue(scan.skipped.isEmpty, "readable fixtures must not be skipped: \(scan.skipped)")
        let worth = scan.groupsWorthReviewing
        XCTAssertEqual(worth.count, 1, "exactly one pair of identical content")
        XCTAssertEqual(worth[0].files.map(\.name).sorted(), ["one.jpg", "two.jpg"])
        XCTAssertTrue(worth[0].files[0].contentHash.hasPrefix("5bc31b283cef0072"),
                      "the 4 MiB-chunked digest must match the reference SHA-256 of the content")
    }

    func testDistinctContentRemainsUngrouped() async throws {
        try write("one.jpg", bytes: Data(repeating: 1, count: 16))
        try write("two.jpg", bytes: Data(repeating: 2, count: 16))
        try write("three.jpg", bytes: Data(repeating: 3, count: 16))

        let scan = await DuplicateScanner().scan(root: tempDir)
        XCTAssertEqual(scan.files.count, 3)
        XCTAssertTrue(scan.groupsWorthReviewing.isEmpty, "distinct content must never be grouped")
    }

    func testReviewFolderThumbnailsAndMetadataAreExcluded() async throws {
        let content = Data(repeating: 9, count: 32)
        try write("kept.jpg", bytes: content)
        try write("copy.jpg", bytes: content)
        // The quarantine folder must never be rescanned as a source.
        try write("photo_cleanup_review/old.jpg", bytes: content)
        try write("sub/photo_cleanup_review/deep.jpg", bytes: content)
        // Thumbnail caches and macOS metadata artifacts are not real copies.
        try write(".@__thumb/cache.jpg", bytes: content)
        try write("._copy.jpg", bytes: content)
        try write("photo_cleanup.sqlite3", bytes: content)

        let scan = await DuplicateScanner().scan(root: tempDir)
        XCTAssertTrue(scan.skipped.isEmpty)
        XCTAssertEqual(scan.files.map(\.name).sorted(), ["copy.jpg", "kept.jpg"],
                       "only the two real copies may be hashed")
        XCTAssertEqual(scan.groupsWorthReviewing.count, 1)
    }

    // MARK: - Keeper-aware planning

    private func twoCopies() throws -> (DuplicateScanResult, URL, URL) {
        let content = Data(repeating: 42, count: 64)
        let first = try write("first/original.jpg", bytes: content)
        let second = try write("second/original.jpg", bytes: content)
        return (try scan(of: [first, second]), first, second)
    }

    func testDefaultKeeperIsFirstFileInPathOrder() throws {
        let (scan, first, second) = try twoCopies()
        let plan = DuplicatePlan.movePlan(scan: scan, root: tempDir, keepers: [:])
        XCTAssertEqual(plan.count, 1, "only the non-kept copy moves by default")
        XCTAssertEqual(plan[0].source.path, second.path)
        XCTAssertEqual(plan[0].keeper, first.lastPathComponent)
    }

    func testKeeperSelectionMovesOnlyTheOthers() throws {
        let (scan, first, second) = try twoCopies()
        let group = scan.groupsWorthReviewing[0]
        // Choose the second copy as keeper: now the first one moves.
        let plan = DuplicatePlan.movePlan(scan: scan, root: tempDir,
                                          keepers: [group.id: second.path])
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].source.path, first.path)
        XCTAssertEqual(plan[0].keeper, second.lastPathComponent)
        // Choosing the default keeper again restores the original plan.
        let back = DuplicatePlan.movePlan(scan: scan, root: tempDir,
                                          keepers: [group.id: first.path])
        XCTAssertEqual(back.count, 1)
        XCTAssertEqual(back[0].source.path, second.path)
    }

    // MARK: - Collision-safe destinations

    func testExistingDestinationCollisionsGetNumericSuffix() throws {
        let (scan, first, second) = try twoCopies()
        let group = scan.groupsWorthReviewing[0]
        let review = DuplicatePlan.reviewDirectory(for: tempDir)
        // Pre-occupy the natural (flat) destination.
        try FileManager.default.createDirectory(at: review, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1).write(to: review.appendingPathComponent("original.jpg"))

        let plan = DuplicatePlan.movePlan(scan: scan, root: tempDir, keepers: [group.id: second.path])
        XCTAssertEqual(plan.map(\.source.path), [first.path])
        XCTAssertEqual(plan[0].destination.path,
                       review.appendingPathComponent("original (1).jpg").path)
    }

    func testPlanInternalCollisionsGetNumericSuffix() throws {
        // Two different groups both contain a non-kept copy named "x.jpg";
        // they land in the same review layout and must not overwrite each other.
        let contentA = Data(repeating: 1, count: 16)
        let contentB = Data(repeating: 2, count: 16)
        try write("g1/keepA.jpg", bytes: contentA)
        try write("g1/x.jpg", bytes: contentA)
        try write("g2/keepB.jpg", bytes: contentB)
        try write("g2/x.jpg", bytes: contentB)
        let scan = try scan(of: [
            tempDir.appendingPathComponent("g1/keepA.jpg"),
            tempDir.appendingPathComponent("g1/x.jpg"),
            tempDir.appendingPathComponent("g2/keepB.jpg"),
            tempDir.appendingPathComponent("g2/x.jpg"),
        ])
        XCTAssertEqual(scan.groupsWorthReviewing.count, 2)
        // Keep one x.jpg per group so both other x.jpg copies move.
        let keepers = Dictionary(uniqueKeysWithValues: scan.groupsWorthReviewing.map { group in
            let keep = group.files.first { $0.url.lastPathComponent == "keepA.jpg" } ?? group.files[0]
            return (group.id, keep.url.path)
        })
        let plan = DuplicatePlan.movePlan(scan: scan, root: tempDir, keepers: keepers)
        XCTAssertEqual(plan.count, 2)
        let names = plan.map(\.destination.lastPathComponent).sorted()
        XCTAssertEqual(names, ["x (1).jpg", "x.jpg"], "the second landing must get a numeric suffix")
        XCTAssertEqual(Set(plan.map(\.destination.path)).count, plan.count,
                       "no two moves may target the same destination")
    }

    func testExtensionlessCollisionsAppendSuffixWithoutDot() throws {
        let content = Data(repeating: 7, count: 16)
        let keeper = try write("g/keeper", bytes: content)
        let loser = try write("g/loser", bytes: content)
        let review = DuplicatePlan.reviewDirectory(for: tempDir)
        // Pre-occupy the flat destination so the plan must rename.
        try FileManager.default.createDirectory(at: review, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1).write(to: review.appendingPathComponent("loser"))

        let scan = try scan(of: [keeper, loser])
        let group = scan.groupsWorthReviewing[0]
        let plan = DuplicatePlan.movePlan(scan: scan, root: tempDir,
                                          keepers: [group.id: keeper.path])
        XCTAssertEqual(plan.map(\.source.path), [loser.path])
        XCTAssertEqual(plan[0].destination.path,
                       review.appendingPathComponent("loser (1)").path,
                       "an extensionless file must get a plain numeric suffix")
    }

    // MARK: - No mutation before confirmation (shared safety path)

    private func confirmedRunner(for scan: DuplicateScanResult, root: URL,
                                 keepers: [String: String]) -> (OperationRunner, [DuplicateMoveItem]) {
        let items = DuplicatePlan.movePlan(scan: scan, root: root, keepers: keepers)
        let runner = OperationRunner(log: self.logRecorder()) { _, _, mutate in
            let results = try await mutate { moves in
                try DuplicateMoveExecutor(log: self.logRecorder()).execute(items: moves, plan: items)
            }
            for result in results {
                switch result.outcome {
                case .succeeded: self.logRecorderResult("OK: \(result.item.path)")
                case .failed(let reason): self.logRecorderResult("Fallito: \(result.item.path) — \(reason)")
                case .skipped(let reason): self.logRecorderResult("Saltato: \(result.item.path) — \(reason)")
                }
            }
            return results
        }
        return (runner, items)
    }

    private func logRecorderResult(_ message: String) {
        recordedLog.append(LogMessage(message: message))
    }

    func testMissingConfirmationNeverMovesAnything() async throws {
        let content = Data(repeating: 3, count: 32)
        let keeper = try write("k/original.jpg", bytes: content)
        let extra = try write("x/original.jpg", bytes: content)
        let scan = try scan(of: [keeper, extra])
        let (runner, items) = confirmedRunner(for: scan, root: tempDir, keepers: [:])
        let preview = OperationPreview(items: items.map(OperationPreviewItem.init(from:)))

        let outcome = try await runner.run(preview: preview, confirmation: nil)
        XCTAssertEqual(outcome.status, .rejected(.missingConfirmation))
        XCTAssertTrue(FileManager.default.fileExists(atPath: extra.path),
                      "without a confirmation no file may move")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keeper.path),
                      "the keeper must never be touched")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: DuplicatePlan.reviewDirectory(for: tempDir).path),
                       "the review folder must not be created by an unconfirmed run")
    }

    func testConfirmedRunMovesOnlyNonKeptFilesIntoReviewFolder() async throws {
        let content = Data(repeating: 5, count: 32)
        let keeper = try write("k/original.jpg", bytes: content)
        let extra = try write("x/original.jpg", bytes: content)
        let scan = try scan(of: [keeper, extra])
        let (runner, items) = confirmedRunner(for: scan, root: tempDir, keepers: [:])
        let preview = OperationPreview(items: items.map(OperationPreviewItem.init(from:)))
        let confirmation = OperationConfirmation(token: preview.token, confirmed: true)

        let outcome = try await runner.run(preview: preview, confirmation: confirmation)
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: keeper.path), "the keeper must stay put")
        XCTAssertFalse(FileManager.default.fileExists(atPath: extra.path), "the extra copy must leave")
        let expected = DuplicatePlan.reviewDirectory(for: tempDir)
            .appendingPathComponent("original.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path),
                      "the extra copy must land in the sibling photo_cleanup_review folder")
        let results = try XCTUnwrap(outcome.results)
        XCTAssertEqual(results.count, 1)
        if case .succeeded = results[0].outcome {} else { XCTFail("the move must succeed") }
        XCTAssertTrue(recordedLog.contains { $0.message.hasPrefix("OK:") },
                      "the quarantine result must be logged")
    }

    // MARK: - Quarantine results and per-file failure isolation

    func testExecutorContinuesAfterAFailedFile() throws {
        // Two groups; the second group's non-kept copy has a directory in the
        // way at its destination, so that one move must fail while the first
        // one still succeeds. Results are retained for both.
        let contentA = Data(repeating: 1, count: 16)
        let contentB = Data(repeating: 2, count: 16)
        let keepA = try write("g1/keepA.jpg", bytes: contentA)
        let loserA = try write("g1/loserA.jpg", bytes: contentA)
        let keepB = try write("g2/keepB.jpg", bytes: contentB)
        let loserB = try write("g2/loserB.jpg", bytes: contentB)
        let scan = try scan(of: [keepA, loserA, keepB, loserB])
        XCTAssertEqual(scan.groupsWorthReviewing.count, 2)
        let items = DuplicatePlan.movePlan(scan: scan, root: tempDir, keepers: [
            scan.groupsWorthReviewing[0].id: scan.groupsWorthReviewing[0].files[0].url.path,
            scan.groupsWorthReviewing[1].id: scan.groupsWorthReviewing[1].files[0].url.path,
        ])
        XCTAssertEqual(items.count, 2)
        // After planning, a directory blocks loserB's flat destination: the
        // guarded move must refuse to overwrite while the first move still
        // succeeds. Results are retained for both.
        let review = DuplicatePlan.reviewDirectory(for: tempDir)
        let blocked = review.appendingPathComponent("loserB.jpg")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)

        let executor = DuplicateMoveExecutor(log: logRecorder())
        let results = try executor.execute(items: items.map(OperationPreviewItem.init(from:)), plan: items)
        XCTAssertEqual(results.count, 2, "one result per item, even on failure")

        let byPath = Dictionary(uniqueKeysWithValues: results.map { ($0.item.path, $0.outcome) })
        if case .succeeded? = byPath[loserA.path] {} else {
            XCTFail("the first move must succeed despite the later failure")
        }
        guard case .failed(let reason)? = byPath[loserB.path] else {
            return XCTFail("the blocked move must fail with a reason")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: loserB.path),
                      "a failed move must leave the source untouched")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: review.appendingPathComponent("loserA.jpg").path),
                      "the successful move must be retained in the review folder")
    }
}
