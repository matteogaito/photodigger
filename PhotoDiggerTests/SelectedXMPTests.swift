import Foundation
import Testing
@testable import PhotoDigger

/// `get_selected.py` port: exact `XMP:Label == "Select"` matching, the
/// parent's-parent RAW derivation, collision-safe planning, and no mutation
/// without a matching confirmed preview row.
struct SelectedXMPTests {
    private let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("photodigger-test-\(UUID().uuidString)")

    /// `failed` carries a reason payload, so it cannot be compared with `==`.
    private func isFailed(_ outcome: FileOutcome?) -> Bool {
        guard let outcome else { return false }
        if case .failed = outcome { return true }
        return false
    }

    // MARK: Fixtures

    private func makeDirs(_ components: String...) -> URL {
        let url = components.reduce(tempBase) { $0.appendingPathComponent($1) }
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(_ components: String..., data: Data = Data()) -> URL {
        let parent = components.dropLast().reduce(tempBase) { $0.appendingPathComponent($1) }
        try! FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let url = parent.appendingPathComponent(components.last!)
        try! data.write(to: url)
        return url
    }

    private func isFile(_ components: String...) -> Bool {
        FileManager.default.fileExists(atPath: components.reduce(tempBase) { $0.appendingPathComponent($1) }.path)
    }

    private func cleanup() {
        try? FileManager.default.removeItem(at: tempBase)
    }

    /// A label reader backed by a fixed name→label table, standing in for
    /// the real `ExifToolEngine` call in the fixture world.
    private struct TableLabelReader: SelectedXMPLabelReading {
        var table: [String: String]
        func xmpLabel(for url: URL) async -> String? { table[url.lastPathComponent] }
    }

    // MARK: Exact label matching

    @Test @MainActor
    func onlyExactSelectLabelMatches() async {
        // `<base>/album/` holds the selected JPEGs; `<base>/` holds the RAWs.
        _ = write("base", "album", "sel.jpg")
        _ = write("base", "sel.ARW")
        _ = write("base", "album", "other.jpg")
        _ = write("base", "other.ARW")
        _ = write("base", "album", "prefix.jpg")
        _ = write("base", "prefix.ARW")
        _ = write("base", "album", "case.jpg")
        _ = write("base", "case.ARW")
        _ = write("base", "album", "noext.jpgx")

        let reader = TableLabelReader(table: [
            "sel.jpg": "Select",
            "other.jpg": "Select2",
            "prefix.jpg": "xSelect",
            "case.jpg": "select",
            "noext.jpgx": "Select",
        ])
        let result = await SelectedXMPScanner(
            labelReader: reader
        ).scan(root: makeDirs("base"))

        cleanup()
        #expect(result.pairs.count == 1)
        #expect(result.pairs.first?.jpegName == "sel.jpg")
        #expect(result.pairs.first?.partnerRaw?.lastPathComponent == "sel.ARW")
        // "Select2"/"xSelect"/"select" must not match; the wrong extension is not scanned.
        #expect(result.missingPartners.isEmpty)
    }

    // MARK: Pair discovery

    @Test @MainActor
    func findsRawInParentsParentWithSameStem() async {
        // The script's contract, literally: the RAW sits at the JPEG's
        // parent's parent with the same stem — exactly two levels up, so a
        // deeper JPEG looks in its own grandparent, not in the scan root.
        _ = write("base", "album", "a.jpg")
        _ = write("base", "a.ARW")
        _ = write("base", "album2", "sub", "b.jpeg")
        _ = write("base", "album2", "b.ARW")   // two levels up from b.jpeg
        _ = write("base", "album2", "c.jpg")
        // c has no RAW partner at <base>/c.ARW (its grandparent).

        let reader = TableLabelReader(table: ["a.jpg": "Select", "b.jpeg": "Select", "c.jpg": "Select"])
        let result = await SelectedXMPScanner(labelReader: reader).scan(root: makeDirs("base"))

        cleanup()
        #expect(result.pairs.count == 2)
        let byJpeg = Dictionary(uniqueKeysWithValues: result.pairs.map { ($0.jpegName, $0) })
        #expect(byJpeg["a.jpg"]?.partnerRaw?.lastPathComponent == "a.ARW")
        #expect(byJpeg["b.jpeg"]?.partnerRaw?.lastPathComponent == "b.ARW")
        #expect(result.missingPartners == ["c.jpg"])
    }

    // MARK: Planning and collision rejection

    @Test @MainActor
    func planSplitsRawAndJpegSubfolders() {
        let base = tempBase
        let jpeg = base.appendingPathComponent("base/album/a.jpg")
        let raw = base.appendingPathComponent("base/a.ARW")
        let dest = base.appendingPathComponent("out")
        let scan = SelectedXMPScanResult(pairs: [
            SelectedXMPPair(jpeg: jpeg, expectedRaw: raw, partnerRaw: raw),
        ])

        let (steps, rejections) = SelectedXMPPlan.steps(
            scan: scan,
            destinations: [dest],
            existing: { _ in false }
        )

        cleanup()
        #expect(rejections.isEmpty)
        #expect(steps.count == 2)
        let bySource = Dictionary(uniqueKeysWithValues: steps.map { ($0.source.lastPathComponent, $0) })
        #expect(bySource["a.ARW"]?.destination == dest.appendingPathComponent("selected/a.ARW"))
        #expect(bySource["a.jpg"]?.destination == dest.appendingPathComponent("photos/a.jpg"))
        // The preview rows are unique per source.
        #expect(Set(steps.map(\.previewItem.id)).count == 2)
    }

    @Test @MainActor
    func planRejectsExistingTargets() {
        let base = tempBase
        let jpeg = base.appendingPathComponent("base/album/a.jpg")
        let raw = base.appendingPathComponent("base/a.ARW")
        let dest = base.appendingPathComponent("out")
        let scan = SelectedXMPScanResult(pairs: [
            SelectedXMPPair(jpeg: jpeg, expectedRaw: raw, partnerRaw: raw),
        ])

        // Only the RAW target already exists: that row is rejected, the
        // JPEG row still goes through.
        let (steps, rejections) = SelectedXMPPlan.steps(
            scan: scan,
            destinations: [dest],
            existing: { $0 == dest.appendingPathComponent("selected/a.ARW") }
        )

        cleanup()
        #expect(steps.count == 1)
        #expect(steps.first?.source.lastPathComponent == "a.jpg")
        #expect(rejections.count == 1)
        #expect(rejections.first?.contains("a.ARW") == true)
    }

    // MARK: Execution safety

    @Test @MainActor
    func executorCopiesOnlyConfirmedRows() {
        let base = tempBase
        _ = write("base", "album", "a.jpg", data: Data([1, 2, 3]))
        _ = write("base", "a.ARW", data: Data([4, 5, 6]))
        let dest = base.appendingPathComponent("out")
        let scan = SelectedXMPScanResult(pairs: [
            SelectedXMPPair(
                jpeg: base.appendingPathComponent("base/album/a.jpg"),
                expectedRaw: base.appendingPathComponent("base/a.ARW"),
                partnerRaw: base.appendingPathComponent("base/a.ARW")
            ),
        ])
        let (steps, _) = SelectedXMPPlan.steps(scan: scan, destinations: [dest])
        let executor = SelectedXMPExecutor()

        // No confirmation → no mutation.
        let none = executor.execute(items: [], steps: steps)
        #expect(none.isEmpty)
        #expect(!isFile("out", "selected", "a.ARW"))
        #expect(!isFile("out", "photos", "a.jpg"))

        // Only the RAW row confirmed → only the RAW is copied.
        let rawItem = steps.first { $0.source.lastPathComponent == "a.ARW" }!.previewItem
        let partial = executor.execute(items: [rawItem], steps: steps)
        #expect(partial.count == 1)
        #expect(partial.first?.outcome == .succeeded)
        #expect(isFile("out", "selected", "a.ARW"))
        #expect(!isFile("out", "photos", "a.jpg"))

        // An unrelated preview row is ignored.
        let foreign = executor.execute(
            items: [OperationPreviewItem(path: "other|/x/y", action: "x")],
            steps: steps
        )
        #expect(foreign.isEmpty)

        cleanup()
    }

    @Test @MainActor
    func executorFailsRowOnLateCollision() {
        let base = tempBase
        _ = write("base", "album", "a.jpg", data: Data([1]))
        _ = write("base", "a.ARW", data: Data([2]))
        // Target already exists: the plan is told nothing exists (as if it
        // appeared between planning and execution); the executor must still refuse.
        _ = write("out", "photos", "a.jpg", data: Data([9]))
        let dest = base.appendingPathComponent("out")
        let scan = SelectedXMPScanResult(pairs: [
            SelectedXMPPair(
                jpeg: base.appendingPathComponent("base/album/a.jpg"),
                expectedRaw: base.appendingPathComponent("base/a.ARW"),
                partnerRaw: base.appendingPathComponent("base/a.ARW")
            ),
        ])
        // Plan with an existing() that says nothing exists yet, so the row
        // is planned and only caught at execution time.
        let (steps, _) = SelectedXMPPlan.steps(scan: scan, destinations: [dest], existing: { _ in false })
        let jpegItem = steps.first { $0.source.lastPathComponent == "a.jpg" }!.previewItem

        let results = SelectedXMPExecutor().execute(items: [jpegItem], steps: steps)

        #expect(results.count == 1)
        #expect(isFailed(results.first?.outcome))
        // The pre-existing file is untouched (no overwrite).
        #expect(isFile("out", "photos", "a.jpg"))

        cleanup()
    }
}
