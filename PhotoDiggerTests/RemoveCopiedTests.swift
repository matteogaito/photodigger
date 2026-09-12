import Foundation
import Testing
@testable import PhotoDigger

/// `remove_copied.sh` port: only the terminal `.copied` suffix is removed,
/// direct folder scan, collision rejection, and no rename without a
/// matching confirmed preview row.
struct RemoveCopiedTests {

    /// `failed` carries a reason payload, so it cannot be compared with `==`.
    private func isFailed(_ outcome: FileOutcome?) -> Bool {
        guard let outcome else { return false }
        if case .failed = outcome { return true }
        return false
    }

    // MARK: Suffix rules (pure)

    @Test
    func onlyTerminalCopiedSuffixIsRemoved() {
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "IMG_0001.jpg.copied") == "IMG_0001.jpg")
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "a.b.copied") == "a.b")
        // Only the last suffix goes: "a.copied.copied" → "a.copied".
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "a.copied.copied") == "a.copied")
        // The bash test is case-sensitive: ".COPIED" does not match.
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "a.COPIED") == nil)
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "a.jpg") == nil)
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "a.copiedx") == nil)
        // A name that is exactly ".copied" would rename to "" — not a candidate.
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: ".copied") == nil)
        #expect(RemoveCopiedNaming.removeCopiedSuffix(from: "") == nil)
    }

    // MARK: Fixture scan

    private let tempBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("photodigger-test-\(UUID().uuidString)")

    private func makeDir(_ name: String) -> URL {
        let url = tempBase.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func write(in folder: URL, _ name: String) -> URL {
        let url = folder.appendingPathComponent(name)
        try! Data().write(to: url)
        return url
    }

    private func cleanup() {
        try? FileManager.default.removeItem(at: tempBase)
    }

    @Test
    func directScanFindsOnlyTerminalCopiedFiles() {
        let folder = makeDir("work")
        write(in: folder, "a.jpg.copied")
        write(in: folder, "b.mov.copied")
        write(in: folder, "c.jpg.copied.copied")
        write(in: folder, "d.jpg")          // no suffix
        write(in: folder, "e.copiedx")      // wrong suffix
        write(in: folder, ".d.copied")        // hidden (leading dot): skipped
        let sub = folder.appendingPathComponent("sub")
        try! FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        write(in: sub, "nested.jpg.copied") // not direct: skipped

        let result = RemoveCopiedScanner().scan(folder: folder)

        cleanup()
        let byName = Dictionary(uniqueKeysWithValues: result.files.map { ($0.name, $0) })
        #expect(result.files.count == 3)
        #expect(byName["a.jpg.copied"]?.destination.lastPathComponent == "a.jpg")
        #expect(byName["b.mov.copied"]?.destination.lastPathComponent == "b.mov")
        #expect(byName["c.jpg.copied.copied"]?.destination.lastPathComponent == "c.jpg.copied")
        #expect(result.collisions.isEmpty)
    }

    @Test
    func collisionIsReportedAndNeverOverwritten() {
        let folder = makeDir("work")
        write(in: folder, "a.jpg")           // existing target
        write(in: folder, "a.jpg.copied")
        write(in: folder, "ok.jpg.copied")
        try! FileManager.default.createDirectory(
            at: folder.appendingPathComponent("dir"),
            withIntermediateDirectories: true
        )
        write(in: folder, "dir.copied") // target name is a directory: collision

        let result = RemoveCopiedScanner().scan(folder: folder)

        cleanup()
        #expect(result.files.count == 1)
        #expect(result.files.first?.name == "ok.jpg.copied")
        #expect(result.collisions.count == 2)
        #expect(result.collisions.contains("a.jpg.copied"))
        #expect(result.collisions.contains("dir.copied"))
    }

    @Test
    func planRejectsCollisionsAndKeepsTheRest() {
        let folder = tempBase.appendingPathComponent("work")
        let scan = RemoveCopiedScanResult(
            files: [
                RemoveCopiedFile(
                    source: folder.appendingPathComponent("a.jpg.copied"),
                    destination: folder.appendingPathComponent("a.jpg")
                ),
                RemoveCopiedFile(
                    source: folder.appendingPathComponent("b.jpg.copied"),
                    destination: folder.appendingPathComponent("b.jpg")
                ),
            ]
        )
        let (steps, rejections) = RemoveCopiedPlan.steps(
            scan: scan,
            existing: { $0.lastPathComponent == "a.jpg" }
        )

        cleanup()
        #expect(steps.count == 1)
        #expect(steps.first?.name == "b.jpg.copied")
        #expect(rejections.count == 1)
        #expect(rejections.first?.contains("a.jpg.copied") == true)
    }

    // MARK: Execution safety

    @Test
    func executorRenamesOnlyConfirmedRows() {
        let folder = makeDir("work")
        _ = write(in: folder, "a.jpg.copied")
        _ = write(in: folder, "b.mov.copied")
        let scan = RemoveCopiedScanner().scan(folder: folder)
        let (steps, _) = RemoveCopiedPlan.steps(scan: scan)
        let executor = RemoveCopiedExecutor()

        // No confirmation → no mutation.
        #expect(executor.execute(items: [], steps: steps).isEmpty)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.jpg.copied").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.jpg").path))

        // Confirm only the first row → only that one is renamed.
        let aItem = steps.first { $0.name == "a.jpg.copied" }!.previewItem
        let results = executor.execute(items: [aItem], steps: steps)
        #expect(results.count == 1)
        #expect(results.first?.outcome == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.jpg.copied").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.jpg").path))
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("b.mov.copied").path))

        // An unrelated preview row is ignored.
        #expect(executor.execute(
            items: [OperationPreviewItem(path: "selectedxmp|/x/y", action: "x")],
            steps: steps
        ).isEmpty)

        cleanup()
    }

    @Test
    func executorFailsRowOnLateCollision() {
        let folder = makeDir("work")
        _ = write(in: folder, "a.jpg")          // already present
        _ = write(in: folder, "a.jpg.copied")
        let scan = RemoveCopiedScanResult(
            files: [
                RemoveCopiedFile(
                    source: folder.appendingPathComponent("a.jpg.copied"),
                    destination: folder.appendingPathComponent("a.jpg")
                ),
            ]
        )
        // Plan as if nothing exists yet; the executor must still refuse.
        let (steps, _) = RemoveCopiedPlan.steps(scan: scan, existing: { _ in false })

        let results = RemoveCopiedExecutor().execute(items: [steps[0].previewItem], steps: steps)

        #expect(results.count == 1)
        #expect(isFailed(results.first?.outcome))
        // The existing file must still be there, untouched.
        #expect(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("a.jpg").path
        ))
        #expect(FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("a.jpg.copied").path
        ))

        cleanup()
    }
}
