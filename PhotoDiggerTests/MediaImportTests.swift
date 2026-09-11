import Foundation
import XCTest
@testable import PhotoDigger

/// Fixture-backed tests for the shared import-by-date / Live Photo core:
/// date precedence and fallback, supported extensions, year/month
/// destinations, collision-safe naming, ContentIdentifier matching, the
/// optional basename fallback, and archive-only-after-success.
final class MediaImportTests: XCTestCase {
    private var tempDir: URL!
    private var sourceDir: URL!
    private var destDir: URL!
    private var logLines: [String] = []

    private static let validDate = "2024:03:15 10:30:00"

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MediaImport-\(UUID().uuidString)", isDirectory: true)
        sourceDir = tempDir.appendingPathComponent("source", isDirectory: true)
        destDir = tempDir.appendingPathComponent("dest", isDirectory: true)
        try! FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        logLines = []
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        tempDir = nil
        sourceDir = nil
        destDir = nil
        super.tearDown()
    }

    private var logRecorder: (String) -> Void {
        { [self] in self.logLines.append($0) }
    }

    private func makeFile(_ path: String, contents: Data = Data([0x42])) -> URL {
        let url = sourceDir.appendingPathComponent(path)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try! contents.write(to: url)
        return url
    }

    private func input(_ name: String, kind: MediaKind, identifier: String? = nil,
                       metadata: MediaMetadata? = nil) -> MediaInput {
        MediaInput(
            classification: MediaClassification(
                url: sourceDir.appendingPathComponent(name),
                kind: kind,
                contentIdentifier: identifier
            ),
            metadata: metadata
        )
    }

    private func metadata(_ value: String, source: DateSource) -> MediaMetadata? {
        MediaMetadata.resolve(exiftoolValue: value, source: source)
    }

    // MARK: - Supported extensions

    func testSupportedExtensions() {
        for name in ["a.jpg", "b.JPEG", "c.png", "d.heic", "e.mov", "f.MP4"] {
            XCTAssertNotNil(MediaClassificationRules.kind(for: URL(fileURLWithPath: "/x/\(name)")), name)
        }
        for name in ["a.txt", "b.gif", "c.tif", "d", "e.heifs"] {
            XCTAssertNil(MediaClassificationRules.kind(for: URL(fileURLWithPath: "/x/\(name)")), name)
        }
        XCTAssertEqual(MediaClassificationRules.kind(for: URL(fileURLWithPath: "/x/a.jpg")), .photo)
        XCTAssertEqual(MediaClassificationRules.kind(for: URL(fileURLWithPath: "/x/a.mov")), .video)
    }

    // MARK: - ExifTool arguments and value parsing

    func testExifToolArgumentsMatchShellScript() {
        let file = URL(fileURLWithPath: "/tmp/photo.jpg")
        XCTAssertEqual(
            MediaMetadata.exifToolArguments(tagName: "DateTimeOriginal", file: file),
            ["-q", "-q", "-s", "-s", "-s", "-DateTimeOriginal", "/tmp/photo.jpg"]
        )
    }

    func testResolveAcceptsValidValue() {
        let meta = metadata(Self.validDate, source: .dateTimeOriginal)
        XCTAssertEqual(meta?.source, .dateTimeOriginal)
        XCTAssertEqual(meta?.yearMonth, YearMonth(year: 2024, month: 3))
    }

    func testResolveRejectsEpochEmptyAndInvalid() {
        XCTAssertNil(metadata("1970:01:01 00:00:00", source: .dateTimeOriginal))
        XCTAssertNil(metadata("", source: .createDate))
        XCTAssertNil(MediaMetadata.resolve(exiftoolValue: nil, source: .createDate))
        XCTAssertNil(metadata("2024-03-15 10:30:00", source: .createDate))
        XCTAssertNil(metadata("not a date", source: .createDate))
    }

    // MARK: - Date precedence and fallback

    func testDatePrecedencePrefersDateTimeOriginal() async {
        let stub = StubMetadataQuery(tagValues: [
            "DateTimeOriginal": Self.validDate,
            "CreateDate": "2020:01:02 03:04:05",
        ])
        let scanner = MediaScanner(engine: stub, log: { _ in })
        let url = makeFile("a.jpg")
        let meta = await scanner.metadata(for: url)
        XCTAssertEqual(meta?.source, .dateTimeOriginal)
        XCTAssertEqual(meta?.yearMonth, YearMonth(year: 2024, month: 3))
    }

    func testDatePrecedenceSkipsEpochToNextTag() async {
        let stub = StubMetadataQuery(tagValues: [
            "DateTimeOriginal": "1970:01:01 00:00:00",
            "CreateDate": "2020:01:02 03:04:05",
        ])
        let meta = await MediaScanner(engine: stub, log: { _ in }).metadata(for: makeFile("a.jpg"))
        XCTAssertEqual(meta?.source, .createDate)
        XCTAssertEqual(meta?.yearMonth, YearMonth(year: 2020, month: 1))
    }

    func testDatePrecedenceFallsThroughToTrackCreateDate() async {
        let stub = StubMetadataQuery(tagValues: [
            "MediaCreateDate": "1970:01:01 00:00:00",
            "TrackCreateDate": "2022:11:30 23:59:59",
        ])
        let meta = await MediaScanner(engine: stub, log: { _ in }).metadata(for: makeFile("a.mp4"))
        XCTAssertEqual(meta?.source, .trackCreateDate)
        XCTAssertEqual(meta?.yearMonth, YearMonth(year: 2022, month: 11))
    }

    func testFileManagerModificationIsFinalFallback() async {
        let stub = StubMetadataQuery(tagValues: [:])
        let url = makeFile("a.jpg")
        // 12:00 UTC: ±12h of timezone shift can't cross the month boundary.
        let utc = Calendar(identifier: .gregorian).date(
            from: DateComponents(year: 2000, month: 1, day: 15, hour: 12)
        )!
        let fixed = Date(timeIntervalSince1970: utc.timeIntervalSince1970)
        try! FileManager.default.setAttributes([.modificationDate: fixed], ofItemAtPath: url.path)
        let scanner = MediaScanner(engine: stub, log: { _ in })
        let meta = await scanner.metadata(for: url)
        XCTAssertEqual(meta?.source, .fileManager)
        XCTAssertEqual(meta?.yearMonth, YearMonth(year: 2000, month: 1))
        XCTAssertEqual(meta?.date, fixed)
    }

    // MARK: - Year/month destinations

    func testYearMonthDirectoryAndDisplay() {
        XCTAssertEqual(YearMonth(year: 2024, month: 3).directory, "2024/03")
        XCTAssertEqual(YearMonth(year: 2024, month: 3).display, "2024/03")
        XCTAssertEqual(YearMonth(year: 1999, month: 12).directory, "1999/12")
    }

    // MARK: - Collision-safe naming

    func testCollisionSafeReturnsUnchangedWhenFree() {
        let url = destDir.appendingPathComponent("a.jpg")
        XCTAssertEqual(MediaImportPlan.collisionSafe(url), url)
    }

    func testCollisionSafeRenamesAroundExistingTargets() {
        let base = destDir.appendingPathComponent("a.jpg")
        try! Data().write(to: base)
        let existing: Set<String> = ["a.jpg", "a (1).jpg"]
        let existingCheck: (URL) -> Bool = { existing.contains($0.lastPathComponent) }
        XCTAssertEqual(MediaImportPlan.collisionSafe(base, existing: existingCheck).lastPathComponent, "a (2).jpg")
    }

    // MARK: - Import plan

    func testImportPlanCopiesIntoYearMonth() {
        let plan = MediaImportPlan.importPlan(
            inputs: [input("a.jpg", kind: .photo, metadata: metadata(Self.validDate, source: .dateTimeOriginal))],
            destination: destDir
        )
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].destination, destDir.appendingPathComponent("2024/03/a.jpg"))
        XCTAssertEqual(plan[0].step, .copy)
    }

    func testImportPlanSkipsFilesWithoutMetadata() {
        let plan = MediaImportPlan.importPlan(
            inputs: [
                input("a.jpg", kind: .photo, metadata: nil),
                input("b.jpg", kind: .photo, metadata: metadata(Self.validDate, source: .createDate)),
            ],
            destination: destDir
        )
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].source.lastPathComponent, "b.jpg")
    }

    func testImportPlanMarksHeicLimitation() {
        let plan = MediaImportPlan.importPlan(
            inputs: [input("a.heic", kind: .photo, metadata: metadata(Self.validDate, source: .dateTimeOriginal))],
            destination: destDir
        )
        XCTAssertTrue(plan[0].notes.contains("HEIC mantenuto senza conversione"))
        XCTAssertTrue(plan[0].stepDescription.contains("HEIC mantenuto senza conversione"))
    }

    // MARK: - Execution: copy, archive only after success

    func testExecuteCopiesAndArchivesSourceOnlyAfterCopy() {
        makeFile("a.jpg")
        let plan = MediaImportPlan.importPlan(
            inputs: [input("a.jpg", kind: .photo, metadata: metadata(Self.validDate, source: .dateTimeOriginal))],
            destination: destDir
        )
        let executor = MediaImportExecutor(log: logRecorder)
        let results = try! executor.execute(items: plan.map {
            OperationPreviewItem(path: $0.previewPath, action: $0.stepDescription)
        }, plan: plan)

        XCTAssertEqual(results.count, 1)
        guard case .succeeded = results[0].outcome else {
            return XCTFail("expected success, got \(results[0].outcome)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("2024/03/a.jpg").path))
        let archived = sourceDir.appendingPathComponent("archived/a.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archived.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("a.jpg").path))
        XCTAssertTrue(logLines.joined(separator: "\n").contains("Archiviato"))
    }

    func testExecuteDoesNotArchiveWhenCopyFails() {
        makeFile("a.jpg")
        // Block the destination with a regular file so the copy cannot happen.
        let yearMonthDir = destDir.appendingPathComponent("2024/03")
        try! FileManager.default.createDirectory(
            at: destDir.appendingPathComponent("2024", isDirectory: true),
            withIntermediateDirectories: true)
        try! Data().write(to: yearMonthDir)
        let plan = MediaImportPlan.importPlan(
            inputs: [input("a.jpg", kind: .photo, metadata: metadata(Self.validDate, source: .dateTimeOriginal))],
            destination: destDir
        )
        let results = MediaImportExecutor(log: logRecorder).execute(items: plan)

        XCTAssertEqual(results.count, 1)
        guard case .failed = results[0].outcome else {
            return XCTFail("expected failure, got \(results[0].outcome)")
        }
        // Source must stay in place: nothing is archived without a successful copy.
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("a.jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("archived/a.jpg").path))
    }

    func testExecuteFailsCleanlyWhenSourceDisappeared() {
        let plan = MediaImportPlan.importPlan(
            inputs: [input("gone.jpg", kind: .photo, metadata: metadata(Self.validDate, source: .dateTimeOriginal))],
            destination: destDir
        )
        let results = MediaImportExecutor(log: logRecorder).execute(items: plan)
        XCTAssertEqual(results.count, 1)
        guard case .failed(let reason) = results[0].outcome else {
            return XCTFail("expected failure, got \(results[0].outcome)")
        }
        XCTAssertEqual(reason, MediaImportError.missingSource.message)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("archived").path))
    }

    // MARK: - Live Photo planning

    private func livePhotoInputs() -> (photo: MediaInput, video: MediaInput) {
        (
            input("a.jpg", kind: .photo),
            input("a.mov", kind: .video, identifier: "ABC123")
        )
    }

    func testLivePhotoPlanMatchesContentIdentifier() {
        let (photo, video) = livePhotoInputs()
        let plan = MediaImportPlan.livePhotoPlan(inputs: [photo, video], destination: destDir, useBasenameFallback: false)
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].source, video.classification.url)
        XCTAssertEqual(plan[0].destination, destDir.appendingPathComponent("livephoto/a.mov"))
        XCTAssertEqual(plan[0].step, .moveLivePhoto)
        XCTAssertTrue(plan[0].stepDescription.contains("ContentIdentifier: ABC123"))
    }

    func testLivePhotoPlanIgnoresPhotosEvenWithIdentifier() {
        // The classification init discards identifiers on non-videos, so a
        // "photo with an identifier" is simply a photo.
        let photo = input("a.jpg", kind: .photo, identifier: "ABC123")
        XCTAssertFalse(photo.classification.isLivePhoto)
        let plan = MediaImportPlan.livePhotoPlan(inputs: [photo], destination: destDir, useBasenameFallback: true)
        XCTAssertTrue(plan.isEmpty)
    }

    func testLivePhotoPlanSkipsVideoWithoutIdentifierWhenFallbackOff() {
        let video = input("a.mov", kind: .video)
        let (photo, _) = livePhotoInputs()
        let plan = MediaImportPlan.livePhotoPlan(inputs: [photo, video], destination: destDir, useBasenameFallback: false)
        XCTAssertTrue(plan.isEmpty)
    }

    func testLivePhotoBasenameFallbackPairsWithSameNamedPhoto() {
        let video = input("b.mov", kind: .video)
        let photo = input("b.jpg", kind: .photo)
        let plan = MediaImportPlan.livePhotoPlan(inputs: [video, photo], destination: destDir, useBasenameFallback: true)
        XCTAssertEqual(plan.count, 1)
        XCTAssertTrue(plan[0].stepDescription.contains("senza ContentIdentifier"))
    }

    func testLivePhotoBasenameFallbackRequiresSameNamedPhoto() {
        let video = input("lonely.mov", kind: .video)
        let photo = input("other.jpg", kind: .photo)
        let plan = MediaImportPlan.livePhotoPlan(inputs: [video, photo], destination: destDir, useBasenameFallback: true)
        XCTAssertTrue(plan.isEmpty)
    }

    func testLivePhotoPlanCollisionSafeMove() {
        let (_, video) = livePhotoInputs()
        let livePhotoDir = destDir.appendingPathComponent("livephoto", isDirectory: true)
        try! FileManager.default.createDirectory(at: livePhotoDir, withIntermediateDirectories: true)
        try! Data().write(to: livePhotoDir.appendingPathComponent("a.mov"))
        let plan = MediaImportPlan.livePhotoPlan(inputs: [video], destination: destDir, useBasenameFallback: false)
        XCTAssertEqual(plan.count, 1)
        XCTAssertEqual(plan[0].destination.lastPathComponent, "a (1).mov")
    }

    func testLivePhotoMoveExecutesWithoutArchiving() {
        makeFile("a.mov")
        let (_, video) = livePhotoInputs()
        let plan = MediaImportPlan.livePhotoPlan(inputs: [video], destination: destDir, useBasenameFallback: false)
        let results = MediaImportExecutor(log: logRecorder).execute(items: plan)
        XCTAssertEqual(results.count, 1)
        guard case .succeeded = results[0].outcome else {
            return XCTFail("expected success, got \(results[0].outcome)")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: destDir.appendingPathComponent("livephoto/a.mov").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("a.mov").path))
        // The video is moved, never copied: there is nothing to archive.
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceDir.appendingPathComponent("archived").path))
    }

    // MARK: - Discovery

    func testDiscoverMediaClassifiesAndResolves() async {
        makeFile("one.jpg")
        makeFile("nested/two.png")
        makeFile("three.mov")
        makeFile("notes.txt")
        let stub = StubMetadataQuery(tagValues: ["DateTimeOriginal": Self.validDate],
                                     identifiers: ["three.mov": "LIVE1"])
        let scanner = MediaScanner(engine: stub, log: logRecorder)
        let inputs = await scanner.discoverMedia(in: sourceDir)

        XCTAssertEqual(inputs.count, 3)
        // Stable full-path order from the scanner.
        XCTAssertEqual(inputs.map { $0.classification.url.lastPathComponent },
                       ["two.png", "one.jpg", "three.mov"])
        // Assert by content, not order:
        let mov = inputs.first { $0.classification.url.lastPathComponent == "three.mov" }
        XCTAssertEqual(mov?.classification.isLivePhoto, true)
        XCTAssertEqual(mov?.classification.contentIdentifier, "LIVE1")
        let jpg = inputs.first { $0.classification.url.lastPathComponent == "one.jpg" }
        XCTAssertEqual(jpg?.metadata?.source, .dateTimeOriginal)
        XCTAssertTrue(logLines.joined(separator: "\n").contains("Trovati 3 file multimediali"))
        // Only videos are probed for a ContentIdentifier.
        XCTAssertTrue(stub.calls.allSatisfy { !$0.contains("-ContentIdentifier") || ($0.last ?? "").hasSuffix("/three.mov") })
    }

    func testDiscoverMediaReturnsEmptyForMissingRoot() async {
        let scanner = MediaScanner(engine: StubMetadataQuery(), log: logRecorder)
        let inputs = await scanner.discoverMedia(in: tempDir.appendingPathComponent("nope"))
        XCTAssertTrue(inputs.isEmpty)
    }
}

/// Scripted `MetadataQuerying` fixture: canned values per tag, recorded calls.
private final class StubMetadataQuery: MetadataQuerying, @unchecked Sendable {
    struct Canned: Sendable {
        var tagValues: [String: String]
        var identifiers: [String: String]
    }

    private let canned: Canned
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var calls: [[String]] {
        lock.lock(); defer { lock.unlock() }
        return _calls
    }

    init(tagValues: [String: String] = [:], identifiers: [String: String] = [:]) {
        canned = Canned(tagValues: tagValues, identifiers: identifiers)
    }

    func run(arguments: [String]) async throws -> ExifToolProcessResult {
        lock.lock()
        _calls.append(arguments)
        lock.unlock()
        let file = arguments.last ?? ""
        if arguments.contains("-ContentIdentifier") {
            return ExifToolProcessResult(stdout: (canned.identifiers[URL(fileURLWithPath: file).lastPathComponent].map { "\($0)\n" }) ?? "",
                                         stderr: "", exitStatus: 0)
        }
        guard arguments.count > 5 else { return ExifToolProcessResult(stdout: "", stderr: "", exitStatus: 0) }
        let name = String(arguments[5].dropFirst())
        return ExifToolProcessResult(stdout: (canned.tagValues[name].map { "\($0)\n" }) ?? "", stderr: "", exitStatus: 0)
    }
}
