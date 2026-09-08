import AppKit
import XCTest
@testable import PhotoDigger

/// Stub process runner: records every call and returns queued results.
/// Lets tests assert exactly which binary and arguments the engine executes
/// without requiring a system or bundled ExifTool.
private actor StubProcessRunner: ExifToolProcessRunning {
    struct Call: Equatable, Sendable {
        let url: URL
        let arguments: [String]
        let timeout: TimeInterval
    }

    enum Behavior: Sendable {
        case result(ExifToolProcessResult)
        case failure(ExifToolLaunchFailure)
    }

    private(set) var calls: [Call] = []
    private var queue: [Behavior]

    init(results: [Behavior] = []) {
        self.queue = results
    }

    func run(_ url: URL, arguments: [String], timeout: TimeInterval) async throws -> ExifToolProcessResult {
        calls.append(Call(url: url, arguments: arguments, timeout: timeout))
        let behavior = queue.isEmpty
            ? .result(ExifToolProcessResult(stdout: "", stderr: "", exitStatus: 0))
            : queue.removeFirst()
        switch behavior {
        case .result(let r): return r
        case .failure(let f): throw f
        }
    }
}

/// Selection stub mirroring FileAccessStoreTests: returns a preset URL (OK)
/// or cancels.
private final class StubPanel: OpenPaneling {
    var canChooseFiles = true
    var canChooseDirectories = false
    var allowsMultipleSelection = false
    var prompt: String!
    var message: String!
    var result: URL?
    var url: URL? { result }
    func runModal() -> NSApplication.ModalResponse { result == nil ? .cancel : .OK }
}

/// Plain (non-scoped) bookmark IO: the test host is not sandboxed, so
/// security-scoped bookmarks are not needed to exercise the store's flow.
private let plainBookmarks = BookmarkIO(
    make: { try $0.bookmarkData() },
    resolve: { data in
        var stale = false
        let url = try URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
        return (url, stale)
    }
)

@MainActor
final class ExifToolEngineTests: XCTestCase {
    private var suite: UserDefaults!
    private var suiteName: String!
    private var panel: StubPanel!
    private var store: FileAccessStore!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "PhotoDiggerTests.ExifTool.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        panel = StubPanel()
        store = FileAccessStore(
            defaults: suite,
            panelProvider: { self.panel },
            bookmarks: plainBookmarks,
            log: { _ in }
        )
    }

    override func tearDown() async throws {
        suite?.removePersistentDomain(forName: suiteName)
        suite = nil
        store = nil
        panel = nil
        try await super.tearDown()
    }

    private func makeLocator(runner: any ExifToolProcessRunning,
                             bundledProvider: (@Sendable () -> URL?)? = nil) -> ExifToolLocator {
        ExifToolLocator(
            userDefaults: suite,
            accessStore: store,
            processRunner: runner,
            bundledProvider: bundledProvider
        )
    }

    private func makeEngine(runner: any ExifToolProcessRunning,
                            mode: ExifToolMode? = nil,
                            bundledProvider: (@Sendable () -> URL?)? = nil) -> ExifToolEngine {
        ExifToolEngine(
            userDefaults: suite,
            accessStore: store,
            processRunner: runner,
            mode: mode,
            bundledProvider: bundledProvider
        )
    }

    private func makeFakeExecutable(named: String, body: String) -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pd-exiftool-\(UUID().uuidString)", isDirectory: true)
        let url = dir.appendingPathComponent(named)
        try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = "#!/bin/sh\n" + body
        try! script.write(to: url, atomically: true, encoding: .utf8)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        // Canonical path: security/bookmark resolution returns /private/var/...
        // while temporaryDirectory yields /var/...; resolvingSymlinksInPath
        // does not normalize the /var symlink, so do it explicitly.
        let path = url.resolvingSymlinksInPath().path
        let canonical = path.hasPrefix("/var/") ? "/private" + path : path
        return URL(fileURLWithPath: canonical)
    }

    private func selectExternal(_ url: URL) {
        panel.result = url
        _ = store.select(.exiftoolExecutable)
    }

    // MARK: - Mode persistence & locator precedence

    func testBundledModeIsThePersistedDefault() {
        let locator = makeLocator(runner: StubProcessRunner())
        // Default mode is bundled even though nothing is persisted.
        XCTAssertEqual(locator.mode, .bundled)
        XCTAssertNil(suite.string(forKey: ExifToolLocator.modeDefaultsKey))
    }

    func testModeIsPersistedAcrossInstances() {
        var locator = makeLocator(runner: StubProcessRunner())
        locator.mode = .external
        locator = makeLocator(runner: StubProcessRunner())
        XCTAssertEqual(locator.mode, .external)
    }

    func testBundledModeResolvesPayloadWhenPresent() {
        let payload = makeFakeExecutable(named: "exiftool", body: "13.05\n")
        defer { try? FileManager.default.removeItem(at: payload.deletingLastPathComponent()) }

        let locator = makeLocator(runner: StubProcessRunner(), bundledProvider: { payload })
        XCTAssertEqual(locator.resolve(), .bundled(payload))
    }

    func testMissingBundledPayloadIsUnavailableInBundledMode() {
        let locator = makeLocator(runner: StubProcessRunner())
        XCTAssertEqual(
            locator.resolve(),
            .unavailable(.bundledPayloadMissing)
        )
    }

    func testExternalModeResolvesSelectedExecutable() {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)
        XCTAssertEqual(store.status(for: .exiftoolExecutable), .authorized)

        let locator = makeLocator(runner: StubProcessRunner())
        locator.mode = .external
        XCTAssertEqual(locator.resolve(), .external(path))
    }

    func testExternalModeWithoutSelectionFallsBackToBundled() {
        let payload = makeFakeExecutable(named: "exiftool", body: "13.05\n")
        defer { try? FileManager.default.removeItem(at: payload.deletingLastPathComponent()) }

        let locator = makeLocator(runner: StubProcessRunner(), bundledProvider: { payload })
        locator.mode = .external
        // No selection saved: fall back to the bundled payload.
        XCTAssertEqual(locator.resolve(), .bundled(payload))
    }

    func testExternalModeWithStaleSelectionFallsBackToBundled() {
        // Persist a bookmark for a file that no longer exists.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("pd-tmp-\(UUID().uuidString)/exiftool")
        defer { try? FileManager.default.removeItem(at: tmp.deletingLastPathComponent()) }
        try! FileManager.default.createDirectory(at: tmp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! "x".write(to: tmp, atomically: true, encoding: .utf8)
        let bookmark = try! tmp.bookmarkData()
        suite.set(bookmark, forKey: FileAccessStore.Slot.exiftoolExecutable.rawValue)
        try! FileManager.default.removeItem(at: tmp.deletingLastPathComponent())
        store.refresh(.exiftoolExecutable)
        XCTAssertEqual(store.status(for: .exiftoolExecutable), .stale)

        let payload = makeFakeExecutable(named: "exiftool", body: "13.05\n")
        defer { try? FileManager.default.removeItem(at: payload.deletingLastPathComponent()) }

        let locator = makeLocator(runner: StubProcessRunner(), bundledProvider: { payload })
        locator.mode = .external
        // Stale selection: fall back to the bundled payload.
        XCTAssertEqual(locator.resolve(), .bundled(payload))
    }

    func testExternalModeWithoutSelectionOrPayloadIsUnavailable() {
        let locator = makeLocator(runner: StubProcessRunner())
        locator.mode = .external
        XCTAssertEqual(locator.resolve(), .unavailable(.noExternalSelection))
    }

    // MARK: - Validation (-ver)

    func testValidationRunsVerOnResolvedPathAndCapturesVersion() async {
        let payload = makeFakeExecutable(named: "exiftool", body: "13.05\n")
        defer { try? FileManager.default.removeItem(at: payload.deletingLastPathComponent()) }

        let runner = StubProcessRunner(results: [.result(ExifToolProcessResult(stdout: "13.05\n", stderr: "", exitStatus: 0))])
        let locator = makeLocator(runner: runner, bundledProvider: { payload })

        let status = await locator.status()
        XCTAssertEqual(status, .active(path: payload, version: "13.05"))
        let calls = await runner.calls
        let call = try! XCTUnwrap(calls.first)
        XCTAssertEqual(call.url, payload)
        XCTAssertEqual(call.arguments, ["-ver"])
    }

    func testValidationSucceedsForExternalExecutable() async {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        let runner = StubProcessRunner(results: [.result(ExifToolProcessResult(stdout: "12.99\n", stderr: "", exitStatus: 0))])
        let locator = makeLocator(runner: runner)
        locator.mode = .external

        let status = await locator.status()
        XCTAssertEqual(status, .active(path: path, version: "12.99"))
        let calls = await runner.calls
        let call = try! XCTUnwrap(calls.first)
        XCTAssertEqual(call.url, path)
        XCTAssertEqual(call.arguments, ["-ver"])
    }

    func testValidationFailureIsReportedAsUnavailable() async {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        let runner = StubProcessRunner(results: [.failure(ExifToolLaunchFailure("simulated launch failure"))])
        let locator = makeLocator(runner: runner)
        locator.mode = .external

        let status = await locator.status()
        guard case .unavailable(.validationFailed) = status else {
            return XCTFail("Expected validation failure, got \(status)")
        }
        let calls = await runner.calls
        XCTAssertEqual(calls.first?.arguments, ["-ver"])
    }

    func testValidationRejectsNonZeroExit() async {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        let runner = StubProcessRunner(results: [.result(ExifToolProcessResult(stdout: "", stderr: "boom", exitStatus: 1))])
        let locator = makeLocator(runner: runner)
        locator.mode = .external

        let status = await locator.status()
        guard case .unavailable(.validationFailed) = status else {
            return XCTFail("Expected validation failure for non-zero exit, got \(status)")
        }
    }

    func testVersionIsParsedFromFirstLine() async {
        let path = makeFakeExecutable(named: "exiftool", body: "x\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        // Real exiftool prints its version as the first line of -ver.
        let runner = StubProcessRunner(results: [.result(ExifToolProcessResult(stdout: "12.60\nextra line\n", stderr: "", exitStatus: 0))])
        let locator = makeLocator(runner: runner)
        locator.mode = .external

        let status = await locator.status()
        XCTAssertEqual(status, .active(path: path, version: "12.60"))
    }

    // MARK: - Metadata query API

    func testRunSendsArgumentsUnmodifiedToResolvedBinary() async throws {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        let runner = StubProcessRunner(results: [
            .result(ExifToolProcessResult(stdout: "12.99\n", stderr: "", exitStatus: 0)),
            .result(ExifToolProcessResult(stdout: "JSON payload", stderr: "warning: some file", exitStatus: 0)),
        ])
        let engine = makeEngine(runner: runner, mode: .external)

        let args = ["-json", "-All", "-d", "%Y-%m-%d", "/path/with space/file.jpg"]
        let result = try await engine.run(arguments: args)
        XCTAssertEqual(result.exitStatus, 0)
        XCTAssertEqual(result.stdout, "JSON payload")
        XCTAssertEqual(result.stderr, "warning: some file")

        // First call validates with -ver, second call carries the user
        // arguments verbatim, against the selected binary.
        let calls = await runner.calls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].arguments, ["-ver"])
        XCTAssertEqual(calls[1].url, path)
        XCTAssertEqual(calls[1].arguments, args)
    }

    func testRunValidatesOnlyOncePerInstance() async throws {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        let runner = StubProcessRunner(results: [
            .result(ExifToolProcessResult(stdout: "12.99\n", stderr: "", exitStatus: 0)),
            .result(ExifToolProcessResult(stdout: "A", stderr: "", exitStatus: 0)),
            .result(ExifToolProcessResult(stdout: "B", stderr: "", exitStatus: 0)),
        ])
        let engine = makeEngine(runner: runner, mode: .external)

        _ = try await engine.run(arguments: ["-json", "a.jpg"])
        _ = try await engine.run(arguments: ["-json", "b.jpg"])
        // -ver once, then the two real queries.
        let calls = await runner.calls
        XCTAssertEqual(calls.map(\.arguments).first, ["-ver"])
        XCTAssertEqual(calls.count, 3)
    }

    func testRunFailsFastWhenNoEngineIsAvailable() async {
        let engine = makeEngine(runner: StubProcessRunner(), mode: .bundled)
        do {
            _ = try await engine.run(arguments: ["-ver"])
            XCTFail("Expected unavailable error")
        } catch let error as ExifToolError {
            guard case .unavailable = error else { return XCTFail("Expected .unavailable, got \(error)") }
        } catch {
            XCTFail("Expected ExifToolError, got \(error)")
        }
    }

    func testRunPropagatesLaunchFailure() async {
        let path = makeFakeExecutable(named: "exiftool", body: "12.99\n")
        defer { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        selectExternal(path)

        let runner = StubProcessRunner(results: [
            .result(ExifToolProcessResult(stdout: "12.99\n", stderr: "", exitStatus: 0)),
            .failure(ExifToolLaunchFailure("sandbox denies executable")),
        ])
        let engine = makeEngine(runner: runner, mode: .external)
        do {
            _ = try await engine.run(arguments: ["-json"])
            XCTFail("Expected launch failure")
        } catch let error as ExifToolError {
            guard case .launchFailure = error else { return XCTFail("Expected .launchFailure, got \(error)") }
        } catch {
            XCTFail("Expected ExifToolError, got \(error)")
        }
    }

    // MARK: - Real Process runner (argument preservation & output capture)

    func testDefaultRunnerPreservesArgumentsAndCapturesOutput() async throws {
        // Uses Foundation Process directly against /bin/echo — no ExifTool needed.
        let runner = ProcessExifToolRunner()
        let result = try await runner.run(
            URL(fileURLWithPath: "/bin/echo"),
            arguments: ["a b", "-json", "--x"],
            timeout: 5
        )
        XCTAssertEqual(result.exitStatus, 0)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "a b -json --x")
    }

    func testDefaultRunnerReportsMissingBinaryAsLaunchFailure() async {
        let runner = ProcessExifToolRunner()
        do {
            _ = try await runner.run(
                URL(fileURLWithPath: "/nonexistent/exiftool-\(UUID().uuidString)"),
                arguments: ["-ver"],
                timeout: 5
            )
            XCTFail("Expected launch failure for missing binary")
        } catch let error as ExifToolLaunchFailure {
            _ = error
        } catch {
            XCTFail("Expected ExifToolLaunchFailure, got \(error)")
        }
    }

    func testDefaultRunnerTimesOutAndKillsTheProcess() async {
        let runner = ProcessExifToolRunner()
        let start = Date()
        do {
            _ = try await runner.run(
                URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["5"],
                timeout: 0.3
            )
            XCTFail("Expected timeout failure")
        } catch let error as ExifToolLaunchFailure {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 2, "timeout did not stop the child in time: \(elapsed)s")
            _ = error
        } catch {
            XCTFail("Expected ExifToolLaunchFailure, got \(error)")
        }
    }
}
