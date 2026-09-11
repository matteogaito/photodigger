import AppKit
import Foundation
import Observation

/// State of a saved user-selected resource, as shown to the UI.
public enum AccessStatus: Equatable, Sendable {
    /// Nothing saved yet: the user must pick the resource.
    case missing
    /// Bookmark resolved and security-scoped access granted.
    case authorized
    /// A bookmark exists but no longer resolves (moved/deleted): re-pick needed.
    case stale
    /// Resolves, but the resource is inaccessible right now (revoked, vanished,
    /// or the security scope could not be started).
    case unavailable
}

/// Minimal panel seam so `FileAccessStore` is testable without instantiating
/// AppKit objects (NSOpenPanel cannot be constructed in headless processes).
public protocol OpenPaneling {
    var canChooseFiles: Bool { get set }
    var canChooseDirectories: Bool { get set }
    var allowsMultipleSelection: Bool { get set }
    var prompt: String! { get set }
    var message: String! { get set }
    var url: URL? { get }
    func runModal() -> NSApplication.ModalResponse
}

extension NSOpenPanel: OpenPaneling {}

/// Pluggable bookmark encoding/resolving so the store's flow is testable in
/// environments where security-scoped bookmarks cannot be created (headless
/// processes). Production default is the real scoped API.
public struct BookmarkIO: Sendable {
    public var make: @Sendable (URL) throws -> Data
    public var resolve: @Sendable (Data) throws -> (URL, Bool)

    public static let securityScoped = BookmarkIO(
        make: { url in
            try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        },
        resolve: { data in
            var stale = false
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            return (url, stale)
        }
    )
}

/// Persists security-scoped bookmarks for user-selected resources in
/// `UserDefaults` and keeps the security scope open across an operation.
/// No AppKit in here beyond the `OpenPaneling` seam: the UI reads `status`
/// and `urls` and calls `select`/`closeAccess`.
@MainActor
@Observable
public final class FileAccessStore {
    /// The resources the app needs. Slot names double as UserDefaults keys,
    /// so the workflow source/destination/ExifTool slots have stable identity.
    public enum Slot: String, CaseIterable, Identifiable, Sendable {
        case sourceDirectory
        case destinationDirectory
        case exiftoolExecutable

        public var id: String { rawValue }
        public var isExecutable: Bool { self == .exiftoolExecutable }
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let panelProvider: @MainActor () -> any OpenPaneling
    @ObservationIgnored private let bookmarks: BookmarkIO
    /// Failure sink: the app wires this to the shared LogStore so nothing is
    /// dropped silently.
    @ObservationIgnored private let log: @MainActor (String) -> Void

    private(set) var status: [Slot: AccessStatus] = [:]
    private(set) var urls: [Slot: URL] = [:]

    /// Slots whose security scope is currently open.
    /// `startAccessingSecurityScopedResource` is reference-counted per URL by
    /// the system; access stays open until we call
    /// `stopAccessingSecurityScopedResource`, so this set (not a token) keeps
    /// the scope alive across the whole operation. Only `closeAccess` stops it.
    @ObservationIgnored private var openAccess: Set<Slot> = []

    public init(defaults: UserDefaults = .standard,
                panelProvider: @escaping @MainActor () -> any OpenPaneling = { NSOpenPanel() },
                bookmarks: BookmarkIO = .securityScoped,
                log: @escaping @MainActor (String) -> Void = { print($0) }) {
        self.defaults = defaults
        self.panelProvider = panelProvider
        self.bookmarks = bookmarks
        self.log = log
    }

    // MARK: - State for the UI

    public func status(for slot: Slot) -> AccessStatus {
        status[slot] ?? .missing
    }

    public func url(for slot: Slot) -> URL? {
        urls[slot]
    }

    // MARK: - Selection (NSOpenPanel)

    /// Shows a panel to pick the slot's resource, saves a security-scoped
    /// bookmark and opens access. Cancelling is a no-op.
    @discardableResult
    public func select(_ slot: Slot) -> Bool {
        var panel = panelProvider()
        panel.canChooseFiles = slot.isExecutable
        panel.canChooseDirectories = !slot.isExecutable
        panel.allowsMultipleSelection = false
        panel.prompt = slot.isExecutable ? "Scegli" : "Seleziona"
        panel.message = slot.isExecutable ? "Seleziona il binario ExifTool." : "Seleziona una cartella."
        guard panel.runModal() == .OK, let url = panel.url else { return false }

        closeAccess(to: slot)
        do {
            let bookmark = try bookmarks.make(url)
            defaults.set(bookmark, forKey: slot.rawValue)
        } catch {
            defaults.removeObject(forKey: slot.rawValue)
            log("Sequenzializzazione del bookmark non riuscita per \(url.path): \(error.localizedDescription)")
        }
        // The security scope only attaches to URLs produced by resolving a
        // bookmark, so grant access on the just-saved bookmark's URL: this
        // also proves the bookmark round-trips before we claim .authorized.
        if let saved = defaults.data(forKey: slot.rawValue),
           let (resolved, isStale) = try? bookmarks.resolve(saved) {
            if isStale, let fresh = try? bookmarks.make(resolved) {
                defaults.set(fresh, forKey: slot.rawValue)
            }
            if !grantAccess(to: slot, url: resolved) {
                log("Accesso non disponibile per \(resolved.path): autorizzazione rifiutata o risorsa inacessibile.")
                status[slot] = .unavailable
            } else {
                status[slot] = .authorized
            }
        } else {
            log("Accesso non disponibile per \(url.path): bookmark non risolvibile.")
            status[slot] = .stale
        }
        return status(for: slot) == .authorized
    }

    public func clear(_ slot: Slot) {
        closeAccess(to: slot)
        defaults.removeObject(forKey: slot.rawValue)
        status[slot] = .missing
        urls[slot] = nil
    }

    // MARK: - Restore / refresh

    /// Re-resolves every saved bookmark. Call at launch and before each
    /// operation: stale bookmarks become `.stale` and need a fresh pick.
    public func restoreAll() {
        for slot in Slot.allCases {
            refresh(slot)
        }
    }

    /// Re-resolves one slot's bookmark. A stale or vanishing resource
    /// downgrades the slot to `.stale`; a granted resolve re-authorizes it
    /// (renewing the saved bookmark when the system reports it stale).
    public func refresh(_ slot: Slot) {
        guard let data = defaults.data(forKey: slot.rawValue) else {
            closeAccess(to: slot)
            status[slot] = .missing
            urls[slot] = nil
            return
        }
        do {
            let (url, isStale) = try bookmarks.resolve(data)
            if !FileManager.default.fileExists(atPath: url.path) {
                // The resource vanished; the bookmark cannot be renewed.
                closeAccess(to: slot)
                status[slot] = .stale
                urls[slot] = nil
                log("Risorsa \(url.path) non più presente: bookmark di \(slot.rawValue) segnato come scaduto.")
                return
            }
            if grantAccess(to: slot, url: url) {
                if isStale {
                    // Renew immediately: the saved data no longer reflects
                    // where the resource lives.
                    if let fresh = try? bookmarks.make(url) {
                        defaults.set(fresh, forKey: slot.rawValue)
                    } else {
                        closeAccess(to: slot)
                        status[slot] = .stale
                        log("Impossibile rinnovare il bookmark scaduto per \(slot.rawValue).")
                        return
                    }
                }
                status[slot] = .authorized
            } else {
                status[slot] = .unavailable
                log("Accesso non disponibile per \(slot.rawValue): autorizzazione rifiutata.")
            }
        } catch {
            closeAccess(to: slot)
            status[slot] = .stale
            urls[slot] = nil
            log("Bookmark per \(slot.rawValue) non più risolvibile: \(error.localizedDescription)")
        }
    }

    // MARK: - Scoped access lifetime

    @discardableResult
    private func grantAccess(to slot: Slot, url: URL) -> Bool {
        closeAccess(to: slot)
        // Best effort: URLs without a security scope (e.g. a non-sandboxed
        // test host) report false from `start` but are fully accessible.
        // The real denial gate is bookmark resolution, which throws above.
        url.startAccessingSecurityScopedResource()
        openAccess.insert(slot)
        urls[slot] = url
        return true
    }

    /// Closes the security scope for one slot (or all) at the end of the
    /// operation. Safe to call repeatedly: every `start` has exactly one
    /// matching `stop`.
    public func closeAccess(to slot: Slot? = nil) {
        if let slot {
            guard openAccess.remove(slot) != nil else { return }
            url(for: slot)?.stopAccessingSecurityScopedResource()
            // Status stays as-is: the bookmark is still saved, so the next
            // operation re-grants it via `refresh`.
        } else {
            for slot in openAccess {
                urls[slot]?.stopAccessingSecurityScopedResource()
            }
            openAccess.removeAll()
        }
    }

    public func isOpen(_ slot: Slot) -> Bool { openAccess.contains(slot) }

    public var hasOpenAccess: Bool { !openAccess.isEmpty }

    // MARK: - Operation support

    /// Starts access for every slot that has a saved bookmark. Returns false if
    /// any slot that should be authorized is not, so callers can abort.
    /// Callers bracket work with this + `closeAccess(to:)`.
    @discardableResult
    public func openAccessForOperation(slots: some Sequence<Slot>) -> Bool {
        var ok = true
        for slot in slots {
            refresh(slot)
            if status(for: slot) != .authorized { ok = false }
        }
        return ok
    }
}
