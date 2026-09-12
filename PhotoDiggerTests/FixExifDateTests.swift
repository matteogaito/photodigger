import Foundation
import XCTest
@testable import PhotoDigger

/// Script-equivalence tests for the `fixexifdate` workflow: the signed
/// offset, the decimal-CRC32 final name, backup-before-write ordering, the
/// exact ExifTool write arguments, collision rejection, recoverability
/// after a failed write/rename, and the shared confirmation gate. Every
/// ExifTool interaction is injected, so no real binary is needed.
final class FixExifDateTests: XCTestCase {
    private var tempDir: URL!
    private var source: URL!

    override func setUp() {
        super.setUp()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("FixExifDate-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        // `realpath`: the enumerator returns resolved `/private/var/...` paths,
        // and `URL.resolvingSymlinksInPath` does not resolve `/var` here, so
        // path-keyed fakes only match when the fixture is fully resolved.
        if let resolved = realpath(base.path, nil) {
            tempDir = URL(fileURLWithPath: String(cString: resolved))
        } else {
            tempDir = base
        }
        source = tempDir.appendingPathComponent("fotos", isDirectory: true)
        try? FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        source = nil
        super.tearDown()
    }

    private func logRecorder() -> (String) -> Void {
        { _ in }
    }

    private func makeFile(_ name: String, _ content: Data) throws -> URL {
        let url = source.appendingPathComponent(name)
        try content.write(to: url)
        return url
    }

    // MARK: - Naming and CRC32

    func testCrc32MatchesZlibCheckValue() {
        // zlib.crc32(b"123456789") == 0xCBF43926: the canonical self-check.
        XCTAssertEqual(FixExifDateNaming.crc32(Data("123456789".utf8)), 0xCBF43926)
    }

    func testFinalNameIsCompactDateUnderscoreDecimalCrcPlusExtension() throws {
        let formatter = FixExifDateNaming.exifDateFormat
        let date = formatter.date(from: "2019:03:04 12:34:56")!
        let url = URL(fileURLWithPath: "/x/IMG_1.JPG")
        XCTAssertEqual(
            FixExifDateNaming.finalName(correctedDate: date, crc: 3421780262, url: url),
            "20190304123456_3421780262.JPG"
        )
        XCTAssertEqual(
            FixExifDateNaming.finalName(correctedDate: date, crc: 7, url: URL(fileURLWithPath: "/x/noext")),
            "20190304123456_7"
        )
    }

    // MARK: - Scan (read-only)

    func testScanAppliesOffsetAndComputesCrcWithoutMutating() async throws {
        let a = try makeFile("A.jpg", Data([0x01, 0x02]))
        let b = try makeFile("B.arw", Data("123456789".utf8))
        let noDate = try makeFile("C.jpg", Data([0x03]))
        _ = try makeFile("D.mp4", Data([0x04])) // not in the raws set
        let formatter = FixExifDateNaming.exifDateFormat
        let reader = FakeDateReader(dates: [
            a.path: formatter.date(from: "2019:03:04 12:34:56")!,
            b.path: formatter.date(from: "2019:03:04 12:34:56")!,
        ])
        let logs: LockedBox<[String]> = .init([])
        let scan = await FixExifDateScanner(dateReader: reader, log: { logs.append($0) })
            .scan(root: source, offsetSeconds: -86400)

        XCTAssertEqual(scan.files.map(\.name), ["A.jpg", "B.arw"])
        XCTAssertEqual(scan.skipped, ["C.jpg"])
        XCTAssertEqual(scan.files[0].originalDateLabel, "2019:03:04 12:34:56")
        XCTAssertEqual(scan.files[0].correctedDateLabel, "2019:03:03 12:34:56")
        XCTAssertEqual(scan.files[0].crc, FixExifDateNaming.crc32(Data([0x01, 0x02])))
        XCTAssertEqual(scan.files[1].crc, 0xCBF43926)
        // Read-only: nothing but the two sources and the directory itself.
        let entries = try FileManager.default.contentsOfDirectory(atPath: source.path).sorted()
        XCTAssertEqual(entries, ["A.jpg", "B.arw", "C.jpg", "D.mp4"])
        XCTAssertTrue(logs.value.contains { $0.hasPrefix("Ignorato C.jpg") })
        XCTAssertTrue(logs.value.contains { $0.hasPrefix("Analizzati 2 file") })
    }

    func testScanWithPositiveOffsetMovesDateForward() async throws {
        let a = try makeFile("A.jpg", Data([0x01]))
        let formatter = FixExifDateNaming.exifDateFormat
        let reader = FakeDateReader(dates: [a.path: formatter.date(from: "2019:03:04 23:30:00")!])
        let scan = await FixExifDateScanner(dateReader: reader, log: logRecorder())
            .scan(root: source, offsetSeconds: 3600)
        XCTAssertEqual(scan.files.first?.correctedDateLabel, "2019:03:05 00:30:00")
        XCTAssertEqual(scan.files.first?.finalURL?.lastPathComponent,
                       "\(FixExifDateNaming.compactDate(scan.files[0].correctedDate))_\(scan.files[0].crc!).jpg")
    }

    // MARK: - Planning rejections

    private func scanWith(reader: FakeDateReader, offset: Int = 3600) async -> FixExifDateScanResult {
        await FixExifDateScanner(dateReader: reader, log: logRecorder())
            .scan(root: source, offsetSeconds: offset)
    }

    func testPlanRejectsExistingBackupExistingFinalAndDuplicateFinals() async throws {
        let a = try makeFile("A.jpg", Data("same-bytes".utf8))
        let b = try makeFile("B.jpg", Data("same-bytes".utf8)) // same crc + date → same final name
        let c = try makeFile("C.jpg", Data("other-bytes".utf8))
        let d = try makeFile("D.jpg", Data("fourth-bytes".utf8))
        let formatter = FixExifDateNaming.exifDateFormat
        let date = formatter.date(from: "2019:03:04 12:00:00")!
        let reader = FakeDateReader(dates: [a.path: date, b.path: date, c.path: date, d.path: date])

        // Pre-existing backup for C, pre-existing final for D.
        try FileManager.default.createDirectory(
            at: source.appendingPathComponent("backup", isDirectory: true), withIntermediateDirectories: true)
        try Data("backup-bytes".utf8).write(to: source.appendingPathComponent("backup/C.jpg"))
        let finalForD = FixExifDateNaming.finalName(
            correctedDate: date.addingTimeInterval(3600),
            crc: FixExifDateNaming.crc32(Data("fourth-bytes".utf8)), url: d)
        try Data("existing".utf8).write(to: source.appendingPathComponent(finalForD))

        let (steps, rejections) = FixExifDatePlan.steps(scan: await scanWith(reader: reader))
        XCTAssertEqual(steps.map(\.name), ["A.jpg"])
        XCTAssertEqual(rejections, [
            "B.jpg: nome finale già pianificato (\(steps[0].finalURL.lastPathComponent))",
            "C.jpg: backup già presente",
            "D.jpg: nome finale già presente (\(finalForD))",
        ])
        // Preview rows are namespaced and carry the planned step.
        XCTAssertTrue(steps[0].previewItem.path.hasPrefix("fixexif|"))
        XCTAssertEqual(steps[0].correctedDateValue, "2019:03:04 13:00:00")
        XCTAssertEqual(steps[0].backup,
                       source.appendingPathComponent("backup/A.jpg"))
    }

    // MARK: - Execution

    func testExecutorBackupsThenWritesExactArgumentsThenRenames() async throws {
        let a = try makeFile("A.jpg", Data("payload-a".utf8))
        let formatter = FixExifDateNaming.exifDateFormat
        let original = formatter.date(from: "2019:03:04 12:34:56")!
        let scan = FixExifDateScanResult(files: [
            FixExifDateFile(url: a, originalDate: original,
                            correctedDate: original.addingTimeInterval(-86400),
                            crc: FixExifDateNaming.crc32(Data("payload-a".utf8)))
        ])
        let (steps, rejections) = FixExifDatePlan.steps(scan: scan)
        XCTAssertEqual(rejections, [])
        let step = steps[0]

        let engine = FakeMetadataEngine(queue: [FakeMetadataEngine.ok()])
        let results = await FixExifDateExecutor(engine: engine, log: logRecorder())
            .execute(items: [step.previewItem], steps: steps)

        XCTAssertEqual(results, [FileResult(item: step.previewItem, outcome: .succeeded)])
        // One write call, the script's exact flags and value, last arg the source.
        let calls = engine.argumentsLog
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls[0], [
            "-P", "-overwrite_original",
            "-EXIF:DateTimeOriginal=2019:03:03 12:34:56",
            a.path,
        ])
        // Backup holds the original bytes, rename landed, source is gone.
        let backup = source.appendingPathComponent("backup/A.jpg")
        XCTAssertEqual(try Data(contentsOf: backup), Data("payload-a".utf8))
        let final = source.appendingPathComponent(step.finalURL.lastPathComponent)
        XCTAssertTrue(FileManager.default.fileExists(atPath: final.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
    }

    func testFailedWriteLeavesOriginalIntactAndBackupPresent() async throws {
        let a = try makeFile("A.jpg", Data("payload-a".utf8))
        let formatter = FixExifDateNaming.exifDateFormat
        let original = formatter.date(from: "2019:03:04 12:34:56")!
        let scan = FixExifDateScanResult(files: [
            FixExifDateFile(url: a, originalDate: original,
                            correctedDate: original.addingTimeInterval(60),
                            crc: FixExifDateNaming.crc32(Data("payload-a".utf8)))
        ])
        let (steps, _) = FixExifDatePlan.steps(scan: scan)
        let engine = FakeMetadataEngine(queue: [FakeMetadataEngine.failure(SimulatedWriteFailure())])

        let results = await FixExifDateExecutor(engine: engine, log: logRecorder())
            .execute(items: [steps[0].previewItem], steps: steps)

        guard case .failed(let reason) = results[0].outcome else {
            return XCTFail("Expected .failed, got \(results[0].outcome)")
        }
        XCTAssertTrue(reason.contains("A.jpg"))
        // Original bytes and name untouched; backup exists; no rename.
        XCTAssertEqual(try Data(contentsOf: a), Data("payload-a".utf8))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: source.appendingPathComponent("backup/A.jpg").path))
        let final = source.appendingPathComponent(steps[0].finalURL.lastPathComponent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: final.path))
    }

    func testFailedRenameKeepsCorrectedFileWithBackupAvailable() async throws {
        let a = try makeFile("A.jpg", Data("payload-a".utf8))
        let formatter = FixExifDateNaming.exifDateFormat
        let original = formatter.date(from: "2019:03:04 12:34:56")!
        let scan = FixExifDateScanResult(files: [
            FixExifDateFile(url: a, originalDate: original,
                            correctedDate: original.addingTimeInterval(60),
                            crc: FixExifDateNaming.crc32(Data("payload-a".utf8)))
        ])
        let (steps, _) = FixExifDatePlan.steps(scan: scan)
        // Force a rename failure: plant an empty directory at the final path
        // after planning (a file there would be caught as a collision).
        let final = source.appendingPathComponent(steps[0].finalURL.lastPathComponent)
        try FileManager.default.createDirectory(at: final, withIntermediateDirectories: true)
        let engine = FakeMetadataEngine(queue: [FakeMetadataEngine.ok()])

        let results = await FixExifDateExecutor(engine: engine, log: logRecorder())
            .execute(items: [steps[0].previewItem], steps: steps)

        guard case .failed = results[0].outcome else {
            return XCTFail("Expected .failed, got \(results[0].outcome)")
        }
        // The write happened (corrected bytes under the old name) and the
        // backup preserves the pre-correction original.
        XCTAssertEqual(engine.argumentsLog.count, 1)
        XCTAssertEqual(try Data(contentsOf: a), Data("payload-a".utf8))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: source.appendingPathComponent("backup/A.jpg").path))
    }

    func testExecutorIgnoresForeignPreviewRows() async throws {
        let a = try makeFile("A.jpg", Data("payload-a".utf8))
        let formatter = FixExifDateNaming.exifDateFormat
        let original = formatter.date(from: "2019:03:04 12:34:56")!
        let scan = FixExifDateScanResult(files: [
            FixExifDateFile(url: a, originalDate: original,
                            correctedDate: original.addingTimeInterval(60),
                            crc: FixExifDateNaming.crc32(Data("payload-a".utf8)))
        ])
        let (steps, _) = FixExifDatePlan.steps(scan: scan)
        let engine = FakeMetadataEngine()
        let foreign = OperationPreviewItem(path: "copy|/elsewhere/x.jpg", action: "Copia")

        let results = await FixExifDateExecutor(engine: engine, log: logRecorder())
            .execute(items: [foreign], steps: steps)

        XCTAssertEqual(results, [])
        XCTAssertEqual(engine.argumentsLog, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path), ["A.jpg"])
    }

    // MARK: - Shared confirmation gate

    func testSharedRunnerBlocksMutationWithoutConfirmation() async throws {
        let a = try makeFile("A.jpg", Data("payload-a".utf8))
        let formatter = FixExifDateNaming.exifDateFormat
        let original = formatter.date(from: "2019:03:04 12:34:56")!
        let scan = FixExifDateScanResult(files: [
            FixExifDateFile(url: a, originalDate: original,
                            correctedDate: original.addingTimeInterval(60),
                            crc: FixExifDateNaming.crc32(Data("payload-a".utf8)))
        ])
        let (steps, _) = FixExifDatePlan.steps(scan: scan)
        let preview = OperationPreview(items: steps.map(\.previewItem))
        let engine = FakeMetadataEngine()
        let logs: LockedBox<[String]> = .init([])
        let runner = OperationRunner(log: { logs.append($0) }) { _, _, mutate in
            try await mutate { items in
                await FixExifDateExecutor(engine: engine, log: { logs.append($0) })
                    .execute(items: items, steps: steps)
            }
        }

        let rejected = try await runner.run(preview: preview, confirmation: nil)
        XCTAssertEqual(rejected.status, .rejected(.missingConfirmation))
        XCTAssertEqual(engine.argumentsLog, []) // no ExifTool write was ever issued
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: source.path), ["A.jpg"])

        let confirmed = try await runner.run(
            preview: preview, confirmation: runner.issueConfirmation(for: preview).accepted())
        XCTAssertEqual(confirmed.status, .completed)
        XCTAssertEqual(engine.argumentsLog.count, 1)
        XCTAssertTrue(logs.value.contains { $0.hasPrefix("Backup A.jpg") })
    }
}

// MARK: - Test doubles

/// Paths with an EXIF `DateTimeOriginal`; anything else reports the tag
/// absent, exactly as exiftool would with `-s -s -s`.
private struct FakeDateReader: FixExifDateReading, @unchecked Sendable {
    let dates: [String: Date]
    func exifDateTimeOriginal(for url: URL) async -> Date? { dates[url.path] }
}

/// Records every `run(arguments:)` and replays queued behaviors, mirroring
/// the `StubProcessRunner` pattern in `ExifToolEngineTests`.
private final class FakeMetadataEngine: MetadataQuerying, @unchecked Sendable {
    struct Behavior { let result: ExifToolProcessResult?; let error: Error? }
    static func ok(stdout: String = "") -> Behavior {
        .init(result: ExifToolProcessResult(stdout: stdout, stderr: "", exitStatus: 0), error: nil)
    }
    static func failure(_ error: Error) -> Behavior { .init(result: nil, error: error) }

    private let lock = NSLock()
    private var queue: [Behavior]
    private var _argumentsLog: [[String]] = []

    init(queue: [Behavior] = []) { self.queue = queue }

    var argumentsLog: [[String]] {
        lock.lock(); defer { lock.unlock() }
        return _argumentsLog
    }

    func run(arguments: [String]) async throws -> ExifToolProcessResult {
        lock.lock()
        _argumentsLog.append(arguments)
        let behavior = queue.isEmpty ? Self.ok() : queue.removeFirst()
        lock.unlock()
        if let error = behavior.error { throw error }
        return behavior.result ?? ExifToolProcessResult(stdout: "", stderr: "", exitStatus: 0)
    }
}

private struct SimulatedWriteFailure: Error, LocalizedError {
    var errorDescription: String? { "simulated exiftool write failure" }
}

/// Minimal thread-safe log sink (the workflow logs from an executor
/// context while tests assert on the main thread).
private final class LockedBox<T>: @unchecked Sendable where T: Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ initial: T) { storage = initial }
    var value: T { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ element: T.Element) where T: RangeReplaceableCollection {
        lock.lock(); defer { lock.unlock() }
        storage.append(element)
    }
}
