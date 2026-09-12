import Foundation

/// Focused port of `remove_copied.sh`.
///
/// The script renames, in the working directory only, every regular file
/// whose name ends in `.copied`, removing exactly that final suffix. A
/// target name that already exists (file or folder) is skipped — never
/// overwritten. The app generalizes "current directory" to the folder the
/// user selects; the rename rules stay the script's. Scanning is
/// read-only; every rename runs only through the shared preview-bound
/// confirmation path.

// MARK: - Suffix rules

enum RemoveCopiedNaming {

    /// The script's `[[ "$filename" == *.copied ]]`: terminal, lowercase
    /// suffix only. A name that is exactly `.copied` yields an empty new
    /// name and is not a candidate (the script's `mv` to "" would fail).
    static func removeCopiedSuffix(from name: String) -> String? {
        guard name.hasSuffix(".copied"), name.count > ".copied".count else { return nil }
        return String(name.dropLast(".copied".count))
    }
}

// MARK: - Scan

/// One rename candidate: a file ending in `.copied` and its new name.
struct RemoveCopiedFile: Identifiable, Equatable, Sendable {
    let source: URL
    /// `source` with only the final `.copied` removed.
    let destination: URL

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    var id: String { source.path }
    var name: String { source.lastPathComponent }
}

/// The result of one read-only directory scan. Nothing is renamed.
struct RemoveCopiedScanResult: Equatable {
    var files: [RemoveCopiedFile]
    /// Candidate names whose destination already exists: the script's
    /// "File exists, skipping" case, surfaced instead of skipped silently.
    var collisions: [String]

    init(files: [RemoveCopiedFile] = [], collisions: [String] = []) {
        self.files = files
        self.collisions = collisions
    }
}

/// Direct (non-recursive) scan of one folder, mirroring the script's
/// `for file in ./*` loop over regular files.
struct RemoveCopiedScanner {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    func scan(folder: URL) -> RemoveCopiedScanResult {
        let fileManager = self.fileManager
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            log("Scansione non riuscita: \(folder.lastPathComponent) non è una cartella")
            return RemoveCopiedScanResult()
        }
        // Direct children by construction: no parent comparison, so the
        // /var ↔ /private/var path remapping FileManager reports is
        // irrelevant here.
        let children: [URL]
        do {
            children = try fileManager.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )
        } catch {
            log("Scansione non riuscita: impossibile leggere \(folder.path)")
            return RemoveCopiedScanResult()
        }
        var files: [RemoveCopiedFile] = []
        var collisions: [String] = []
        for url in children {
            guard Self.isRegularFile(fileManager, url),
                  let newName = RemoveCopiedNaming.removeCopiedSuffix(from: url.lastPathComponent)
            else { continue }
            let destination = folder.appendingPathComponent(newName)
            if fileManager.fileExists(atPath: destination.path) {
                log("File già presente: \(newName) — salto \(url.lastPathComponent)")
                collisions.append(url.lastPathComponent)
                continue
            }
            files.append(RemoveCopiedFile(source: url, destination: destination))
        }
        files.sort { $0.source.path < $1.source.path }
        log("Trovati \(files.count) file da rinominare")
        return RemoveCopiedScanResult(files: files, collisions: collisions)
    }

    private static func isRegularFile(_ fileManager: FileManager, _ url: URL) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeRegular
    }
}

// MARK: - Planning

/// One confirmable rename.
struct RemoveCopiedStep: Identifiable, Equatable, Sendable {
    let source: URL
    let destination: URL

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    var id: String { source.path }
    var name: String { source.lastPathComponent }
    var stepDescription: String { "→ \(destination.lastPathComponent)" }

    /// The shared safety path identifies this row by the source path.
    var previewItem: OperationPreviewItem {
        OperationPreviewItem(
            path: "removecopied|\(source.path)",
            action: stepDescription
        )
    }
}

/// Pure plan builder. A collision — a destination already present — rejects
/// that row into `rejections`; nothing is ever overwritten, and no rename
/// is planned twice (the scan already excludes them).
enum RemoveCopiedPlan {
    static func steps(
        scan: RemoveCopiedScanResult,
        existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> (steps: [RemoveCopiedStep], rejections: [String]) {
        var steps: [RemoveCopiedStep] = []
        var rejections: [String] = []
        for file in scan.files {
            if existing(file.destination) {
                rejections.append("\(file.name): destinazione già presente (\(file.destination.lastPathComponent))")
            } else {
                steps.append(RemoveCopiedStep(source: file.source, destination: file.destination))
            }
        }
        return (steps, rejections)
    }
}

// MARK: - Execution

/// Performs the confirmed renames. `items` are the confirmed preview rows
/// (`removecopied|<sourcePath>`), matched back to their plan steps. A row
/// whose source vanished or whose destination appeared since planning
/// fails that row only; the remaining rows continue.
struct RemoveCopiedExecutor {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    func execute(items: [OperationPreviewItem], steps: [RemoveCopiedStep]) -> [FileResult] {
        let bySource = Dictionary(uniqueKeysWithValues: steps.map { ($0.source.path, $0) })
        var results: [FileResult] = []
        for item in items {
            guard item.path.hasPrefix("removecopied|"),
                  let step = bySource[String(item.path.dropFirst("removecopied|".count))] else {
                continue // not a removecopied row
            }
            do {
                try perform(step)
                results.append(FileResult(item: item, outcome: .succeeded))
            } catch {
                let message = (error as? RemoveCopiedError)?.message ?? error.localizedDescription
                log("Rinomina fallita \(step.name): \(message)")
                results.append(FileResult(item: item, outcome: .failed(reason: message)))
            }
        }
        return results
    }

    private func perform(_ step: RemoveCopiedStep) throws {
        guard fileManager.fileExists(atPath: step.source.path) else {
            throw RemoveCopiedError.missingSource(step.source)
        }
        guard !fileManager.fileExists(atPath: step.destination.path) else {
            throw RemoveCopiedError.collision(step.destination)
        }
        try fileManager.moveItem(at: step.source, to: step.destination)
        log("Rinominato \(step.name) → \(step.destination.lastPathComponent)")
    }
}

enum RemoveCopiedError: LocalizedError {
    case missingSource(URL)
    case collision(URL)

    var message: String {
        switch self {
        case .missingSource(let url): "Sorgente non più presente: \(url.lastPathComponent)"
        case .collision(let url): "Destinazione già presente (nessun sovrascrittura): \(url.lastPathComponent)"
        }
    }

    var errorDescription: String? { message }
}
