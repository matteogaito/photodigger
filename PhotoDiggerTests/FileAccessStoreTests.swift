import AppKit
import XCTest
@testable import PhotoDigger

/// Selection stub: returns a preset URL (OK) or cancels.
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

/// Plain (non-scoped) bookmark IO: exercises the store's persistence,
/// resolution, staleness and access-lifetime logic without the
/// ScopedBookmarksAgent XPC service, which headless test hosts lack.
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

/// `make` tags the payload with a version counter so a renewal is
/// observable in the saved data. The first resolve of a just-made version
/// reports stale (the resource moved since the bookmark was saved);
/// resolves of renewed versions are clean.
private final class StaleOnceBookmarks: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var makeCount = 0
    private var firstResolveStale = true

    func make(_ url: URL) throws -> Data {
        lock.lock()
        makeCount += 1
        let count = makeCount
        lock.unlock()
        var data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        data.insert(UInt8(min(count, 255)), at: 0)
        return data
    }

    func resolve(_ data: Data) throws -> (URL, Bool) {
        lock.lock()
        let stale = firstResolveStale
        firstResolveStale = false
        lock.unlock()
        var systemStale = false
        let url = try URL(
            resolvingBookmarkData: Data(data.dropFirst()), // strip version tag
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &systemStale
        )
        return (url, stale || systemStale)
    }
}

/// Records the log sink's calls so tests can assert failures are visible.
private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _messages: [String] = []
    var messages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _messages
    }
    func append(_ message: String) {
        lock.lock()
        _messages.append(message)
        lock.unlock()
    }
}

@MainActor
final class FileAccessStoreTests: XCTestCase {
    private var suite: UserDefaults!
    private var suiteName: String!
    private var tempDir: URL!
    private var panel: StubPanel!
    private var store: FileAccessStore!
    private var recorder: LogRecorder = LogRecorder()

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "PhotoDiggerTests.\(UUID().uuidString)"
        suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileAccess-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        // Canonicalize: bookmarks resolve to real paths (/var -> /private/var),
        // so expected URLs must use the same spelling to compare equal.
        if let canonical = realpath(tempDir.path, nil) {
            defer { free(canonical) }
            tempDir = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        }
        let panel = StubPanel()
        self.panel = panel
        let recorder = LogRecorder()
        self.recorder = recorder
        store = FileAccessStore(
            defaults: suite,
            panelProvider: { panel },
            bookmarks: plainBookmarks,
            log: { recorder.append($0) }
        )
    }

    override func tearDown() async throws {
        store?.closeAccess()
        try? FileManager.default.removeItem(at: tempDir)
        suite?.removePersistentDomain(forName: suiteName!)
        suite = nil
        tempDir = nil
        panel = nil
        store = nil
        try await super.tearDown()
    }

    /// Second store over the same isolated defaults: the restoration path.
    private func freshStore(bookmarks: BookmarkIO = plainBookmarks) -> FileAccessStore {
        FileAccessStore(defaults: suite, panelProvider: { [panel] in panel }, bookmarks: bookmarks)
    }

    // MARK: - Selection and cancellation

    func testSelectSavesBookmarkAndAuthorizes() {
        panel.result = tempDir

        XCTAssertTrue(store.select(.sourceDirectory), recorder.messages.joined(separator: " | "))
        XCTAssertEqual(store.status(for: .sourceDirectory), .authorized)
        XCTAssertEqual(store.url(for: .sourceDirectory), tempDir)
        XCTAssertNotNil(suite.data(forKey: "sourceDirectory"), "bookmark must be persisted")
        XCTAssertTrue(store.isOpen(.sourceDirectory))
    }

    func testSelectCancelChangesNothing() {
        panel.result = nil

        XCTAssertFalse(store.select(.sourceDirectory))
        XCTAssertEqual(store.status(for: .sourceDirectory), .missing)
        XCTAssertNil(suite.data(forKey: "sourceDirectory"))
    }

    // MARK: - Persistence and restoration

    func testSavedBookmarkRestoresInFreshStore() {
        panel.result = tempDir
        XCTAssertTrue(store.select(.sourceDirectory))
        store.closeAccess()

        let restored = freshStore()
        restored.restoreAll()
        XCTAssertEqual(restored.status(for: .sourceDirectory), .authorized)
        XCTAssertEqual(restored.url(for: .sourceDirectory), tempDir)
        XCTAssertTrue(restored.isOpen(.sourceDirectory))
        restored.closeAccess()
        XCTAssertFalse(restored.hasOpenAccess)
    }

    // MARK: - Stale bookmarks and renewal

    func testRefreshOfDeletedResourceIsStale() {
        panel.result = tempDir
        XCTAssertTrue(store.select(.sourceDirectory))
        try? FileManager.default.removeItem(at: tempDir) // the resource vanished

        store.refresh(.sourceDirectory)
        XCTAssertEqual(store.status(for: .sourceDirectory), .stale)
        XCTAssertNil(store.url(for: .sourceDirectory))
        XCTAssertFalse(store.isOpen(.sourceDirectory))
    }

    func testStaleBookmarkIsRenewedOnRefresh() throws {
        let staleOnce = StaleOnceBookmarks()
        let store = FileAccessStore(
            defaults: suite,
            panelProvider: { [panel] in panel },
            bookmarks: BookmarkIO(
                make: { try staleOnce.make($0) },
                resolve: { try staleOnce.resolve($0) }
            )
        )
        panel.result = tempDir
        _ = store.select(.sourceDirectory)
        XCTAssertEqual(store.status(for: .sourceDirectory), .authorized)

        // Stale resolution must rewrite a fresh bookmark so the next
        // resolution is clean.
        store.refresh(.sourceDirectory)
        XCTAssertNotEqual(suite.data(forKey: "sourceDirectory")?.first, 0,
                          "the stale bookmark must have been renewed")
        XCTAssertEqual(staleOnce.makeCount, 2, "select must have renewed the stale bookmark")
        XCTAssertEqual(store.status(for: .sourceDirectory), .authorized)

        store.closeAccess()
        let cleanBookmarks = BookmarkIO(
            make: { try staleOnce.make($0) },
            resolve: { try staleOnce.resolve($0) }
        )
        let clean = freshStore(bookmarks: cleanBookmarks)
        clean.refresh(.sourceDirectory)
        XCTAssertEqual(clean.status(for: .sourceDirectory), .authorized,
                       "the renewed bookmark must resolve clean")
        clean.closeAccess()
    }

    // MARK: - Missing bookmarks and visible failures

    func testMissingSlotHasNoBookmark() {
        store.refresh(.destinationDirectory)
        XCTAssertEqual(store.status(for: .destinationDirectory), .missing)
    }

    func testCorruptBookmarkIsStaleAndLogged() {
        suite.set(Data([0x00, 0x01, 0x02]), forKey: "destinationDirectory")

        store.refresh(.destinationDirectory)
        XCTAssertEqual(store.status(for: .destinationDirectory), .stale)
        XCTAssertFalse(recorder.messages.isEmpty, "a failed resolution must reach the shared log, not vanish")
    }

    // MARK: - Balanced scope release

    func testCloseThenRefreshReopensAccess() {
        panel.result = tempDir
        XCTAssertTrue(store.select(.sourceDirectory))
        store.closeAccess()
        XCTAssertFalse(store.isOpen(.sourceDirectory))

        store.refresh(.sourceDirectory)
        XCTAssertEqual(store.status(for: .sourceDirectory), .authorized)
        XCTAssertTrue(store.isOpen(.sourceDirectory))
        store.closeAccess()
        XCTAssertFalse(store.hasOpenAccess)
    }

    func testOpenAccessForOperationBalancesStartAndStop() {
        panel.result = tempDir
        XCTAssertTrue(store.select(.sourceDirectory))

        // destinationDirectory has no bookmark: the operation must not start.
        XCTAssertFalse(store.openAccessForOperation(slots: [.sourceDirectory, .destinationDirectory]))
        XCTAssertTrue(store.openAccessForOperation(slots: [.sourceDirectory]))
        XCTAssertTrue(store.isOpen(.sourceDirectory))
        XCTAssertFalse(store.isOpen(.destinationDirectory))

        store.closeAccess()
        XCTAssertFalse(store.hasOpenAccess)
        // Repeated close must be a no-op, not an imbalance.
        store.closeAccess()
        XCTAssertFalse(store.hasOpenAccess)
    }
}
