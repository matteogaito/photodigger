import CryptoKit
import Foundation

/// Shared core for the duplicate cleanup workflow, ported from
/// `photo_cleanup.py`. Scanning is strictly read-only: it enumerates,
/// hashes (SHA-256 in 4 MiB chunks) and groups files by content hash, in
/// memory. All mutations are planned as collision-safe moves into the
/// sibling `photo_cleanup_review/` folder and are executed only through the
/// shared preview-bound confirmation path.

// MARK: - Exclusions

enum DuplicateExclusions {
    /// The review/quarantine folder created by this workflow and by
    /// `photo_cleanup.py`. Never scanned, never a source.
    static let reviewDirectoryName = "photo_cleanup_review"
    /// Thumbnail directories produced by classic macOS tools.
    static let thumbDirectoryName = ".@__thumb"
    /// `photo_cleanup.py` stores its own index in a SQLite database; those
    /// files are excluded from duplicate scanning so the script's artifacts
    /// never appear as content. (The app keeps its index in memory.)
    static let scriptDatabaseNames: Set<String> = [
        "photo_cleanup.sqlite3", ".photo_cleanup.sqlite3",
    ]

    /// True when a file under `root` is not duplicate-scannable content:
    /// AppleDouble `._` sidecars, anything inside the review or a thumbnail
    /// directory, or the Python script's own SQLite database files.
    static func isExcluded(_ url: URL, root: URL) -> Bool {
        let name = url.lastPathComponent
        if name.hasPrefix("._") { return true }
        if scriptDatabaseNames.contains(name) { return true }
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath), path.count > rootPath.count else { return true }
        return String(path.dropFirst(rootPath.count + 1))
            .split(separator: "/")
            .contains { $0 == reviewDirectoryName || $0 == thumbDirectoryName }
    }
}

// MARK: - Hashing

/// SHA-256 of a file's content, read in 4 MiB chunks exactly like
/// `photo_cleanup.py`.
struct DuplicateHasher {
    static let chunkSize = 4 * 1024 * 1024

    /// Returns the lowercase hex digest, or throws the underlying
    /// filesystem error when the file is unreadable.
    static func sha256(of url: URL) throws -> String {
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hasher = SHA256()
            while true {
                let chunk = handle.readData(ofLength: chunkSize)
                if chunk.isEmpty { break }
                hasher.update(data: chunk)
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        } catch let error as DuplicateScanError {
            throw error
        } catch {
            throw DuplicateScanError.unreadableFile(url, underlying: error)
        }
    }
}

// MARK: - Scan

/// One file that participates in duplicate grouping.
struct DuplicateFile: Identifiable, Equatable, Sendable {
    let url: URL
    let contentHash: String

    var id: String { "\(url.path)|\(contentHash)" }
    var name: String { url.lastPathComponent }
    var directory: URL { url.deletingLastPathComponent() }

    var hashShort: String {
        contentHash.count > 12 ? String(contentHash.prefix(12)) : contentHash
    }
}

/// A group of files with identical content, sorted by path.
struct DuplicateGroup: Identifiable, Equatable, Sendable {
    let contentHash: String
    let files: [DuplicateFile]

    var id: String { contentHash }
    /// A group only matters when at least one extra copy exists.
    var isDuplicateGroup: Bool { files.count > 1 }
}

enum DuplicateScanError: LocalizedError {
    case unreadableFile(URL, underlying: Error)
    case unreadableDirectory(URL)

    var message: String {
        switch self {
        case .unreadableFile(let url, _): "File non leggibile: \(url.lastPathComponent)"
        case .unreadableDirectory(let url): "Cartella non leggibile: \(url.lastPathComponent)"
        }
    }

    var errorDescription: String? { message }
}

/// The result of one read-only scan: every file with its hash and the
/// derived groups. The index is in memory only; nothing is written.
struct DuplicateScanResult {
    var files: [DuplicateFile]
    var groups: [DuplicateGroup]
    /// Paths that failed to hash and were skipped, in scan order.
    var skipped: [(path: String, reason: String)]

    var groupsWorthReviewing: [DuplicateGroup] {
        groups.filter { $0.isDuplicateGroup }
    }
}

/// Recursive, non-mutating duplicate discovery with the
/// `photo_cleanup.py` exclusions. Every file is hashed; hashing failures
/// are logged and skipped so one unreadable file never aborts the scan.
struct DuplicateScanner {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    /// Walks `root` recursively and returns every readable file with its
    /// SHA-256 plus the content groups, in a stable (sorted) order.
    func scan(root: URL) async -> DuplicateScanResult {
        let fileManager = self.fileManager
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            log("Scansione non riuscita: \(root.lastPathComponent) non è una cartella")
            return DuplicateScanResult(files: [], groups: [], skipped: [])
        }
        let urls: [URL]
        if let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            // Materialize synchronously: the enumerator is not usable from
            // async contexts.
            urls = enumerator.compactMap { $0 as? URL }
        } else {
            log("Scansione non riuscita: impossibile leggere \(root.path)")
            return DuplicateScanResult(files: [], groups: [], skipped: [])
        }
        var files: [DuplicateFile] = []
        var skipped: [(path: String, reason: String)] = []
        for url in urls {
            guard duplicateContentType(of: url) else { continue }
            guard !DuplicateExclusions.isExcluded(url, root: root) else { continue }
            do {
                let hash = try DuplicateHasher.sha256(of: url)
                files.append(DuplicateFile(url: url, contentHash: hash))
            } catch {
                let reason = (error as? DuplicateScanError)?.message
                    ?? error.localizedDescription
                log("Ignorato \(url.lastPathComponent): \(reason)")
                skipped.append((path: url.path, reason: reason))
            }
        }
        files.sort { $0.url.path < $1.url.path }
        let groups = Self.group(byHash: files)
        let groupCount = groups.filter(\.isDuplicateGroup).count
        log("Analizzati \(files.count) file: \(groupCount) gruppi di duplicati")
        return DuplicateScanResult(files: files, groups: groups, skipped: skipped)
    }

    /// Groups by content hash, files sorted by path, groups sorted by the
    /// first member's path so the order is deterministic.
    static func group(byHash files: [DuplicateFile]) -> [DuplicateGroup] {
        var buckets: [String: [DuplicateFile]] = [:]
        for file in files {
            buckets[file.contentHash, default: []].append(file)
        }
        var groups = buckets.values
            .map { sorted in
                let ordered = sorted.sorted { $0.url.path < $1.url.path }
                return DuplicateGroup(contentHash: ordered[0].contentHash, files: ordered)
            }
        groups.sort { $0.files[0].url.path < $1.files[0].url.path }
        return groups
    }

    /// Duplicate scanning covers regular files only; directories and
    /// non-regular items (symlinks, sockets, ...) are not content here.
    func duplicateContentType(of url: URL) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeRegular
    }
}

// MARK: - Planning

/// One concrete, previewable filesystem step: moving one non-kept file into
/// the review folder under its deterministic, collision-safe name (flat
/// layout, same as `MediaImportPlan`).
struct DuplicateMoveItem: Identifiable, Equatable, Sendable {
    let groupID: String
    let source: URL
    let destination: URL
    /// The other copies of the same content, as displayed in the UI.
    let siblings: [String]
    /// The copy the user chose to keep, as displayed in the UI.
    let keeper: String

    var id: String { "\(source.path)|\(destination.path)" }
    var previewPath: String { source.path }

    var destinationName: String { destination.lastPathComponent }

    var stepDescription: String {
        "Sposta in \(DuplicateExclusions.reviewDirectoryName)/\(destinationName)"
    }

    var note: String {
        "Mantiene: \(keeper) · \(siblings.count) copia/e identiche"
    }
}

/// Pure plan builders. No filesystem access beyond existence checks for
/// collision-safe naming, so the preview and the mutation never disagree.
enum DuplicatePlan {

    /// The sibling review folder next to `root` (never inside it).
    static func reviewDirectory(for root: URL) -> URL {
        root.deletingLastPathComponent()
            .appendingPathComponent(DuplicateExclusions.reviewDirectoryName, isDirectory: true)
    }

    /// Returns `url`, or `name (1).ext`, `name (2).ext`, ... when the target
    /// already exists, so the move never overwrites (same rule as
    /// `MediaImportPlan.collisionSafe`).
    static func collisionSafe(_ url: URL,
                              existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> URL {
        guard existing(url) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var index = 1
        while true {
            var candidate = url.deletingLastPathComponent()
                .appendingPathComponent("\(base) (\(index))")
            if !ext.isEmpty {
                candidate = URL(fileURLWithPath: candidate.path + "." + ext)
            }
            if !existing(candidate) { return candidate }
            index += 1
        }
    }

    /// One move per non-kept file of every duplicate group. The keeper is
    /// chosen by the user per group; when none is chosen the first file
    /// (path order) keeps, matching `photo_cleanup.py`'s default.
    ///
    /// Destinations are flat under the review folder (same layout as
    /// `MediaImportPlan`); names are collision-safe against the filesystem
    /// and against other moves in the same plan, so no file is ever
    /// overwritten.
    static func movePlan(scan: DuplicateScanResult,
                         root: URL,
                         keepers: [String: String],
                         existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [DuplicateMoveItem] {
        let review = reviewDirectory(for: root)
        // Reserve the planned names in memory so files moving into the same
        // review folder never collide with each other either.
        var reserved = Set<String>()
        var items: [DuplicateMoveItem] = []
        for group in scan.groups where group.isDuplicateGroup {
            let keeperPath = keepers[group.id] ?? group.files[0].url.path
            let keeperName = URL(fileURLWithPath: keeperPath).lastPathComponent
            let others = group.files.filter { $0.url.path != keeperPath }
            for file in others {
                let base = review.appendingPathComponent(file.url.lastPathComponent)
                var destination = base
                if existing(destination) || reserved.contains(destination.path) {
                    destination = collisionSafe(
                        base,
                        existing: { existing($0) || reserved.contains($0.path) }
                    )
                }
                reserved.insert(destination.path)
                let siblings = group.files
                    .filter { $0.url.path != file.url.path }
                    .map { $0.url.lastPathComponent }
                items.append(DuplicateMoveItem(
                    groupID: group.id,
                    source: file.url,
                    destination: destination,
                    siblings: siblings,
                    keeper: keeperName
                ))
            }
        }
        return items
    }
}

// MARK: - Execution

/// Performs the confirmed moves. Never deletes and never overwrites: each
/// source is moved to its planned, collision-safe destination; per-file
/// failures are retained and logged and the remaining files continue.
struct DuplicateMoveExecutor {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    /// `items` are the confirmed preview rows, matched back to their plan
    /// entries by source path. Returns one result per confirmed item.
    func execute(items: [OperationPreviewItem], plan: [DuplicateMoveItem]) throws -> [FileResult] {
        let byPath = Dictionary(uniqueKeysWithValues: plan.map { ($0.source.path, $0) })
        // ponytail: sequential moves — the Python script was too;
        // parallelize with TaskGroup if large libraries get slow.
        var results: [FileResult] = []
        for item in items {
            guard let step = byPath[item.path] else {
                results.append(FileResult(
                    item: item,
                    outcome: .failed(reason: "Voci non trovata nel piano")
                ))
                continue
            }
            do {
                try perform(step)
                results.append(FileResult(item: item, outcome: .succeeded))
            } catch {
                let message = (error as? DuplicateMoveError)?.message
                    ?? error.localizedDescription
                log("Fallito \(step.source.lastPathComponent): \(message)")
                results.append(FileResult(item: item, outcome: .failed(reason: message)))
            }
        }
        return results
    }

    private func perform(_ step: DuplicateMoveItem) throws {
        guard fileManager.fileExists(atPath: step.source.path) else {
            throw DuplicateMoveError.missingSource(step.source)
        }
        try fileManager.createDirectory(
            at: step.destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        // Guarded move: refuse to overwrite even if the destination came
        // into existence after planning (defense in depth over the
        // collision-safe name computed in the plan).
        if fileManager.fileExists(atPath: step.destination.path) {
            throw DuplicateMoveError.destinationExists(step.destination)
        }
        try fileManager.moveItem(at: step.source, to: step.destination)
        log("Spostato \(step.source.lastPathComponent) → \(step.destination.path)")
    }
}

enum DuplicateMoveError: LocalizedError {
    case missingSource(URL)
    case destinationExists(URL)

    var message: String {
        switch self {
        case .missingSource(let url): "Sorgente non più presente: \(url.lastPathComponent)"
        case .destinationExists(let url): "Destinazione già presente: \(url.lastPathComponent)"
        }
    }

    var errorDescription: String? { message }
}
