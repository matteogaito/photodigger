import XCTest
@testable import PhotoDigger

final class CopyMarkTests: XCTestCase {

    private var tempRoot: URL!
    private var sourceDirectory: URL!
    private var destinations: [URL] = []
    private var recordedLog: [LogMessage] = []

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath() // enumerator returns /private/var; keep keys comparable
            .appendingPathComponent("CopyMarkTests-\(UUID().uuidString)")
        sourceDirectory = tempRoot.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        destinations = ["photos-a", "photos-b"].map { tempRoot.appendingPathComponent($0) }
        try destinations.forEach { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true) }
        recordedLog = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func logRecorder() -> (String) -> Void {
        return { message in self.recordedLog.append(LogMessage(message: message)) }
    }

    private func makeSource(_ name: String) throws -> URL {
        let url = sourceDirectory.appendingPathComponent(name)
        try Data([0x41]).write(to: url)
        return url
    }

    private static func fixedDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day))!
    }

    // MARK: - Extension matching

    func testExtensionMatchingRecognizesScriptTypes() {
        // The script's `raws` set, sampled plus every extension the plan
        // calls out (RAW, JPG/JPEG). JPG/JPEG live in `raws`, so they
        // classify as .raw.
        for name in [
            "a.raw", "b.dng", "c.cr2", "d.nef", "e.arw", "f.raf", "g.orf",
            "h.pef", "i.srw", "j.sr2", "k.x3f", "l.nrw", "m.gpr", "n.kdc",
            "o.dcr", "p.fff", "q.3fr", "r.mos", "s.erf", "t.rw2", "u.eip",
            "v.bay", "w.cr3", "x.jpg", "y.jpeg", "z.JPG",
        ] {
            XCTAssertEqual(CopyMarkType.type(for: URL(fileURLWithPath: "/x/\(name)"), recopy: false), .raw, name)
        }
        // The script's `videos` set: MP4 and MOV only.
        for name in ["a.mp4", "b.MOV", "c.mov"] {
            XCTAssertEqual(CopyMarkType.type(for: URL(fileURLWithPath: "/x/\(name)"), recopy: false), .video, name)
        }
        // Not in either list.
        for name in ["a.txt", "b.xmp", "c.png"] {
            XCTAssertNil(CopyMarkType.type(for: URL(fileURLWithPath: "/x/\(name)"), recopy: false), name)
        }
        // A `.copied` mark is only recognized while recopying (the script
        // appends `.COPIED` to `raws` only when `--recopy` is set).
        let copied = URL(fileURLWithPath: "/x/IMG_1.raw.copied")
        XCTAssertNil(CopyMarkType.type(for: copied, recopy: false))
        XCTAssertEqual(CopyMarkType.type(for: copied, recopy: true), .raw)
    }

    // MARK: - Generated names

    func testPhotoDestinationNameUsesDateAndUnderscoreFreeIdentifier() {
        let date = Self.fixedDate(2019, 3, 4)
        // `f.stem.replace("_", "")` strips underscores only; other
        // characters (spaces included) stay, extension is uppercased.
        XCTAssertEqual(
            CopyMarkNaming.destinationName(for: URL(fileURLWithPath: "/x/IMG_1.raw"),
                                           type: .raw, date: CopyMarkNaming.date(date)),
            "2019-03-04_IMG1.RAW"
        )
        XCTAssertEqual(
            CopyMarkNaming.destinationName(for: URL(fileURLWithPath: "/x/shot_01.dng"),
                                           type: .raw, date: CopyMarkNaming.date(date)),
            "2019-03-04_shot01.DNG"
        )
        // JPG rides the RAW branch with the same scheme.
        XCTAssertEqual(
            CopyMarkNaming.destinationName(for: URL(fileURLWithPath: "/x/IMG_2.jpeg"),
                                           type: .raw, date: CopyMarkNaming.date(date)),
            "2019-03-04_IMG2.JPEG"
        )
    }

    func testRecopyDestinationForCopiedSourceForcesArwExtension() {
        let date = Self.fixedDate(2019, 3, 4)
        let label = CopyMarkNaming.date(date)
        // A `.copied` source in recopy mode: the script overrides
        // `file_ext` to `.ARW` and the identifier keeps the middle
        // extension of the stem (`IMG_1.raw` -> `IMG1.raw`).
        XCTAssertEqual(
            CopyMarkNaming.destinationName(for: URL(fileURLWithPath: "/x/IMG_1.raw.copied"),
                                           type: .raw, date: label, recopy: true),
            "2019-03-04_IMG1.raw.ARW"
        )
        // The 3-arg dispatch auto-detects the recopy form for `.copied`.
        XCTAssertEqual(
            CopyMarkNaming.destinationName(for: URL(fileURLWithPath: "/x/IMG_1.raw.copied"),
                                           type: .raw, date: label),
            "2019-03-04_IMG1.raw.ARW"
        )
    }

    func testVideoDestinationNameKeepsOriginalName() {
        // The script copies video with `shutil.copy(v, dest)`: original
        // name, no date prefix.
        XCTAssertEqual(
            CopyMarkNaming.destinationName(for: URL(fileURLWithPath: "/x/CLIP.mov"),
                                           type: .video, date: "2019-03-04"),
            "CLIP.mov"
        )
    }

    func testMarkNameIsScriptRename() {
        // RAW/JPG: `f.with_name(f.name + '.copied')` — full original name
        // plus the terminal `.copied` suffix.
        XCTAssertEqual(CopyMarkPlan.markedName(for: URL(fileURLWithPath: "/x/IMG_1.raw"), type: .raw),
                       "IMG_1.raw.copied")
        XCTAssertEqual(CopyMarkPlan.markedName(for: URL(fileURLWithPath: "/x/IMG_2.jpeg"), type: .raw),
                       "IMG_2.jpeg.copied")
        // Video: `v.with_suffix('.copied')` — the extension is replaced.
        XCTAssertEqual(CopyMarkPlan.markedName(for: URL(fileURLWithPath: "/x/CLIP.mov"), type: .video),
                       "CLIP.copied")
        // Recopying a marked file appends once more, as the script does.
        XCTAssertEqual(CopyMarkPlan.markedName(for: URL(fileURLWithPath: "/x/IMG_1.raw.copied"), type: .raw),
                       "IMG_1.raw.copied.copied")
    }

    // MARK: - Planning: multiple destinations

    func testMultipleDestinationsGenerateOneCopyRowPerPair() async throws {
        let file = try makeSource("IMG_1.raw")
        let resolver = FixedCopyMarkDateResolver([file.path: Self.fixedDate(2019, 3, 4)])
        let scan = await CopyMarkScanner(dateResolver: resolver, log: logRecorder()).scan(root: sourceDirectory)
        // Compare by name: in this sandbox the enumerator yields `/private/var`
        // paths while constructed URLs stay `/var`.
        XCTAssertEqual(scan.files.map { $0.url.lastPathComponent }, ["IMG_1.raw"])
        XCTAssertEqual(scan.files.map { $0.type }, [CopyMarkType.raw])
        XCTAssertEqual(scan.files.map { $0.date }, [Self.fixedDate(2019, 3, 4)])
        XCTAssertFalse(scan.files[0].dateSourceIsFallback)

        let copies = CopyMarkPlan.copyItems(scan: scan, destinations: destinations)
        XCTAssertEqual(copies.map { $0.destination.lastPathComponent },
                       ["2019-03-04_IMG1.RAW", "2019-03-04_IMG1.RAW"])
        XCTAssertEqual(Set(copies.map { $0.destinationDirectory.path }),
                       Set(destinations.map { $0.path }))

        let (marks, collisions) = CopyMarkPlan.markItems(scan: scan)
        XCTAssertEqual(collisions, [])
        XCTAssertEqual(marks.map { $0.markedName }, ["IMG_1.raw.copied"])
        XCTAssertEqual(marks.map { $0.markedURL.lastPathComponent }, ["IMG_1.raw.copied"])
    }

    // MARK: - Recopy

    func testRecopyReplansAlreadyMarkedInputsAndRemarksThemIdempotently() async throws {
        let marked = try makeSource("IMG_1.raw.copied")
        // A `.copied` file is invisible without recopy (the script only
        // adds `.COPIED` to `raws` when `--recopy` is passed).
        let resolver = FixedCopyMarkDateResolver([marked.path: Self.fixedDate(2019, 3, 4)])
        let scanner = CopyMarkScanner(dateResolver: resolver, log: logRecorder())
        let withoutRecopy = await scanner.scan(root: sourceDirectory)
        XCTAssertEqual(withoutRecopy.files, [])

        let scan = await scanner.scan(root: sourceDirectory, recopy: true)
        XCTAssertEqual(scan.files.map { $0.url.lastPathComponent }, ["IMG_1.raw.copied"])
        XCTAssertEqual(scan.files.map { $0.type }, [CopyMarkType.raw])
        XCTAssertEqual(scan.files.map { $0.date }, [Self.fixedDate(2019, 3, 4)])
        XCTAssertFalse(scan.files[0].dateSourceIsFallback)

        let first = destinations[0]
        // First pass copies the marked input to the .ARW name and marks it
        // again (the script renames the already-marked file to x.copied.copied).
        let copies = CopyMarkPlan.copyItems(scan: scan, destinations: [first])
        XCTAssertEqual(copies.map { $0.destination.lastPathComponent }, ["2019-03-04_IMG1.raw.ARW"])
        let (marks, collisions) = CopyMarkPlan.markItems(scan: scan)
        XCTAssertEqual(collisions, [])
        XCTAssertEqual(marks.map { $0.markedName }, ["IMG_1.raw.copied.copied"])

        let preview = OperationPreview(items: copies.map { $0.previewItem } + marks.map { $0.previewItem })
        let runner = OperationRunner(log: logRecorder()) { _, _, mutate in
            try await mutate { items in
                CopyMarkExecutor(log: self.logRecorder()).execute(items: items, copies: copies, marks: marks)
        }
        }
        let outcome = try await runner.run(preview: preview, confirmation: runner.issueConfirmation(for: preview).accepted())
        XCTAssertEqual(outcome.results, [
            FileResult(item: copies[0].previewItem, outcome: .succeeded),
            FileResult(item: marks[0].previewItem, outcome: .succeeded),
        ])
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.appendingPathComponent("2019-03-04_IMG1.raw.ARW").path))
        // The source was renamed a second time, exactly as the script does.
        XCTAssertTrue(FileManager.default.fileExists(atPath: sourceDirectory.appendingPathComponent("IMG_1.raw.copied.copied").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marked.path))

        // Second pass on the re-marked input: the source date still
        // resolves and the name is generated again — the script's "rerun
        // to copy more" semantics, idempotent in naming.
        let reMarked = sourceDirectory.appendingPathComponent("IMG_1.raw.copied.copied")
        let secondResolver = FixedCopyMarkDateResolver([reMarked.path: Self.fixedDate(2019, 3, 4)])
        let secondScan = await CopyMarkScanner(dateResolver: secondResolver, log: logRecorder())
            .scan(root: sourceDirectory, recopy: true)
        XCTAssertEqual(secondScan.files.map { $0.url.lastPathComponent }, ["IMG_1.raw.copied.copied"])
        let secondCopies = CopyMarkPlan.copyItems(scan: secondScan, destinations: [first])
        XCTAssertEqual(secondCopies.map { $0.destination.lastPathComponent }, ["2019-03-04_IMG1.raw.copied.ARW"])
        let (secondMarks, secondCollisions) = CopyMarkPlan.markItems(scan: secondScan)
        XCTAssertEqual(secondCollisions, [])
        XCTAssertEqual(secondMarks.map { $0.markedName }, ["IMG_1.raw.copied.copied.copied"])
    }

    // MARK: - Collisions

    func testExistingDestinationBecomesCollisionSkipWithoutOverwrite() async throws {
        let file = try makeSource("IMG_1.raw")
        let destination = destinations[0].appendingPathComponent("2019-03-04_IMG1.RAW")
        try Data([0x42]).write(to: destination) // existing content, different bytes

        let resolver = FixedCopyMarkDateResolver([file.path: Self.fixedDate(2019, 3, 4)])
        let scan = await CopyMarkScanner(dateResolver: resolver, log: logRecorder()).scan(root: sourceDirectory)
        let copies = CopyMarkPlan.copyItems(scan: scan, destinations: destinations)

        // The occupied destination drops out of the plan: no overwrite.
        XCTAssertEqual(copies.map { $0.destinationDirectory.lastPathComponent }, ["photos-b"])

        let (marks, _) = CopyMarkPlan.markItems(scan: scan)
        let preview = OperationPreview(items: copies.map { $0.previewItem } + marks.map { $0.previewItem })
        let runner = OperationRunner(log: logRecorder()) { _, _, mutate in
            try await mutate { items in
                CopyMarkExecutor(log: self.logRecorder()).execute(items: items, copies: copies, marks: marks)
        }
        }
        let outcome = try await runner.run(preview: preview, confirmation: runner.issueConfirmation(for: preview).accepted())
        XCTAssertEqual(outcome.results, [
            FileResult(item: copies[0].previewItem, outcome: .succeeded),
            FileResult(item: marks[0].previewItem, outcome: .succeeded),
        ])
        // Existing file kept its content.
        XCTAssertEqual(try Data(contentsOf: destination), Data([0x42]))
    }

    func testExistingMarkNameIsACollisionNotAnOverwrite() async throws {
        let file = try makeSource("IMG_1.raw")
        let markedURL = sourceDirectory.appendingPathComponent("IMG_1.raw.copied")
        try Data([0x42]).write(to: markedURL)

        let resolver = FixedCopyMarkDateResolver([file.path: Self.fixedDate(2019, 3, 4)])
        let scan = await CopyMarkScanner(dateResolver: resolver, log: logRecorder()).scan(root: sourceDirectory)
        let copies = CopyMarkPlan.copyItems(scan: scan, destinations: [destinations[0]])
        let (marks, collisions) = CopyMarkPlan.markItems(scan: scan)

        // The mark target is occupied: the mark step is omitted and the
        // name is reported; nothing overwrites.
        XCTAssertEqual(marks, [])
        XCTAssertEqual(collisions, ["IMG_1.raw.copied"])

        let preview = OperationPreview(items: copies.map { $0.previewItem } + marks.map { $0.previewItem })
        let runner = OperationRunner(log: logRecorder()) { _, _, mutate in
            try await mutate { items in
                CopyMarkExecutor(log: self.logRecorder()).execute(items: items, copies: copies, marks: marks)
        }
        }
        let outcome = try await runner.run(preview: preview, confirmation: runner.issueConfirmation(for: preview).accepted())
        XCTAssertEqual(outcome.results, [FileResult(item: copies[0].previewItem, outcome: .succeeded)])
        XCTAssertEqual(try Data(contentsOf: markedURL), Data([0x42]))
    }

    // MARK: - Partial failure

    func testPartialDestinationFailurePreventsMarking() async throws {
        let file = try makeSource("IMG_1.raw")
        let resolver = FixedCopyMarkDateResolver([file.path: Self.fixedDate(2019, 3, 4)])
        let scan = await CopyMarkScanner(dateResolver: resolver, log: logRecorder()).scan(root: sourceDirectory)
        let copies = CopyMarkPlan.copyItems(scan: scan, destinations: destinations)
        let (marks, _) = CopyMarkPlan.markItems(scan: scan)
        let blockedTarget = copies[0].destination
        XCTAssertEqual(copies.map { $0.destination.lastPathComponent },
                       ["2019-03-04_IMG1.RAW", "2019-03-04_IMG1.RAW"])

        let preview = OperationPreview(items: copies.map { $0.previewItem } + marks.map { $0.previewItem })
        let runner = OperationRunner(log: logRecorder()) { _, _, mutate in
            try await mutate { items in
                CopyMarkExecutor(log: self.logRecorder()).execute(items: items, copies: copies, marks: marks)
        }
        }
        // Race after planning: a directory now occupies one destination.
        try FileManager.default.createDirectory(at: blockedTarget, withIntermediateDirectories: true)
        let outcome = try await runner.run(preview: preview, confirmation: runner.issueConfirmation(for: preview).accepted())

        let results = outcome.results ?? []
        let copyResults = results.filter { $0.item.path.hasPrefix("copy|") }
        XCTAssertEqual(copyResults.map { $0.outcome }, [.failed(reason: "Destinazione già presente: 2019-03-04_IMG1.RAW"), .succeeded])
        let markResult = results.first { $0.item.path.hasPrefix("mark|") }
        XCTAssertEqual(markResult?.outcome, .skipped(reason: "copia fallita: \(blockedTarget.path)"))
        // The source is untouched: one failed destination blocked the mark.
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: sourceDirectory.appendingPathComponent("IMG_1.raw.copied").path))
    }

    // MARK: - Confirmation gating

    func testNoMutationWithoutConfirmedPreview() async throws {
        let file = try makeSource("IMG_1.raw")
        let resolver = FixedCopyMarkDateResolver([file.path: Self.fixedDate(2019, 3, 4)])
        let scan = await CopyMarkScanner(dateResolver: resolver, log: logRecorder()).scan(root: sourceDirectory)
        let copies = CopyMarkPlan.copyItems(scan: scan, destinations: [destinations[0]])
        let (marks, _) = CopyMarkPlan.markItems(scan: scan)
        let preview = OperationPreview(items: copies.map { $0.previewItem } + marks.map { $0.previewItem })
        let runner = OperationRunner(log: logRecorder()) { _, _, mutate in
            try await mutate { items in
                CopyMarkExecutor(log: self.logRecorder()).execute(items: items, copies: copies, marks: marks)
        }
        }

        // An unconfirmed token rejects the run before the executor runs.
        let unconfirmed = runner.issueConfirmation(for: preview)
        let cancelled = try await runner.run(preview: preview, confirmation: unconfirmed)
        XCTAssertEqual(cancelled.status, .rejected(.cancelled))
        XCTAssertNil(cancelled.results)
        // A token from another preview is a mismatch.
        let otherPreview = OperationPreview(items: [OperationPreviewItem(path: "copy|/other", action: "altro")])
        let mismatched = try await runner.run(preview: preview,
                                              confirmation: OperationConfirmation(token: otherPreview.token, confirmed: true))
        XCTAssertEqual(mismatched.status, .rejected(.mismatchedToken))
        XCTAssertNil(mismatched.results)
        // No copy and no mark happened.
        for destination in destinations {
            var contents: [URL] = []
            if let enumerator = FileManager.default.enumerator(at: destination, includingPropertiesForKeys: nil) {
                contents = enumerator.compactMap { $0 as? URL }
            }
            XCTAssertEqual(contents, [])
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }
}

/// Deterministic stand-in for `ExifToolEngine` in tests: per-path capture
/// dates, no real ExifTool executable needed.
private struct FixedCopyMarkDateResolver: CopyMarkDateResolving {
    private let dates: [String: Date]

    init(_ dates: [String: Date]) {
        // Key by name: in this sandbox the enumerator yields `/private/var`
        // paths while constructed URLs stay `/var` (symlink resolution is
        // unreliable), but the file names are identical.
        self.dates = Dictionary(uniqueKeysWithValues: dates.map { (URL(fileURLWithPath: $0.key).lastPathComponent, $0.value) })
    }

    func exifCaptureDate(for url: URL) async -> Date? { dates[url.lastPathComponent] }
}
