import Foundation

/// Shared core for the copy/mark workflow, ported from `photodigger.py`
/// (`copy` and `recopy` subcommands). Scanning is strictly read-only: it
/// enumerates the authorized source directory, classifies RAW/JPG/JPEG/video
/// files and resolves each capture date through the shared ExifTool client
/// (script field order, `FileManager` fallback). Every mutation is planned
/// as one row per (source, destination) copy plus the source `.copied`
/// marking, and executes only through the shared preview-bound confirmation
/// path.

// MARK: - File types

/// One recognized source file type, in the priority order the script
/// classifies with: RAW first, then video. JPG/JPEG are members of the
/// script's `raws` list and ride the RAW branch.
enum CopyMarkType: String, CaseIterable, Sendable {
    case raw
    case video

    /// The `photodigger.py` extension sets (`raws`, `videos`), matched
    /// case-insensitively exactly like the script's `.upper()` checks.
    /// `.jpg`/`.jpeg` belong to `raws` in the script, so they classify as
    /// RAW (same destination and mark naming as every other raw).
    static let rawExtensions: Set<String> = [
        ".raf", ".cr2", ".nrw", ".erf", ".rw2", ".nef", ".arw", ".rwz",
        ".eip", ".dng", ".bay", ".dcr", ".raw", ".crw", ".3fr", ".k25",
        ".kc2", ".mef", ".cs1", ".orf", ".ari", ".sr2", ".mos", ".cr3",
        ".gpr", ".srw", ".mfw", ".srf", ".fff", ".kdc", ".mrw", ".j6i",
        ".rwl", ".x3f", ".pef", ".iiq", ".cxi", ".nksc", ".mdc",
        ".jpg", ".jpeg",
    ]
    static let videoExtensions: Set<String> = [".mp4", ".mov"]
    /// The `.copied` mark suffix, only recognized while recopying.
    static let copiedExtension = ".copied"

    /// `recopy` mirrors the script's `--recopy`: `.copied` files join the
    /// raw set so already-marked inputs can be copied again.
    static func type(for url: URL, recopy: Bool) -> CopyMarkType? {
        let ext = "." + url.pathExtension.lowercased()
        if rawExtensions.contains(ext) { return .raw }
        if recopy && ext == copiedExtension { return .raw }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }
}

// MARK: - Naming

/// Pure date → destination-name builders, mirroring the `copy` branch of
/// `photodigger.py`: `{date}_{identifier}{ext}` for raw/JPG (the RAW
/// branch), and the same shape with the script's video behavior applied.
/// Recopying a `.copied` source forces the destination extension to `.ARW`
/// (the script's `file_ext = '.ARW'` line).
enum CopyMarkNaming {

    static func date(_ date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    /// The script's `file_identifier = f.stem.replace("_", "")`: the stem
    /// with every underscore removed, which is what the new name builds on.
    static func identifier(for url: URL) -> String {
        url.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: "")
    }

    /// `{date}_{identifier}{ext}`, mirroring the script's
    /// `"{}_{}{}".format(createdate, file_identifier, file_ext)`: the
    /// script's `file_ext` is uppercased, and for a `.copied` source in
    /// recopy mode it is forced to `.ARW` (the script's
    /// `file_ext = '.ARW'` line).
    static func destinationName(for url: URL, type: CopyMarkType, date: String, recopy: Bool = false) -> String {
        var extensionPart = url.pathExtension.uppercased()
        if type == .raw, recopy, url.pathExtension.lowercased() == "copied" {
            extensionPart = "ARW"
        }
        let base = "\(date)_\(identifier(for: url))"
        return extensionPart.isEmpty ? base : "\(base).\(extensionPart)"
    }

    /// The script's dispatch: the RAW branch (which also carries JPG/JPEG)
    /// builds `{date}_{identifier}{EXT}`; video is copied to each dest
    /// under its original name.
    static func destinationName(for url: URL, type: CopyMarkType, date: String) -> String {
        switch type {
        case .video: return url.lastPathComponent
        case .raw: return destinationName(for: url, type: .raw, date: date,
                                          recopy: url.pathExtension.lowercased() == "copied")
        }
    }
}

// MARK: - Scan

/// One classified, readable source file with its resolved capture date.
struct CopyMarkFile: Identifiable, Equatable, Sendable {
    let url: URL
    let type: CopyMarkType
    /// Capture date in the script's resolution order: ExifTool
    /// DateTimeOriginal → CreateDate → MediaCreateDate → TrackCreateDate,
    /// then the `FileManager` creation-date fallback.
    let date: Date
    /// True when only the `FileManager` fallback produced the date.
    let dateSourceIsFallback: Bool
    /// The `photodigger.py` "original name identifier": the stem with
    /// every underscore removed (`f.stem.replace("_", "")`).
    var identifier: String { CopyMarkNaming.identifier(for: url) }
    var id: String { url.path }
    var name: String { url.lastPathComponent }

    var dateLabel: String { CopyMarkNaming.date(date) }

    var summary: String {
        dateSourceIsFallback ? "data da file system" : "data EXIF"
    }
}

enum CopyMarkScanError: LocalizedError {
    case unreadableDirectory(URL)

    var message: String {
        switch self {
        case .unreadableDirectory(let url): "Cartella non leggibile: \(url.lastPathComponent)"
        }
    }

    var errorDescription: String? { message }
}

/// The result of one read-only source scan: every classified file with its
/// resolved capture date. Nothing is written.
struct CopyMarkScanResult: Equatable {
    var files: [CopyMarkFile]
    /// Classified names that were unreadable as files and skipped.
    var skipped: [String]

    init(files: [CopyMarkFile] = [], skipped: [String] = []) {
        self.files = files
        self.skipped = skipped
    }
}

/// Resolves the capture date of one file with the script's fallback chain.
protocol CopyMarkDateResolving {
    /// ExifTool capture date in the script's field order, or nil when no
    /// field carried a usable value.
    func exifCaptureDate(for url: URL) async -> Date?
}

extension ExifToolEngine: CopyMarkDateResolving {
    /// `DateTimeOriginal` → `CreateDate` → `MediaCreateDate` →
    /// `TrackCreateDate`, the exact order of `photodigger.py`. Reuses the
    /// shared MediaImport per-tag query and parsing (one tag per call, so a
    /// `-s -s -s` value can be attributed to its tag); the `FileManager`
    /// creation-date fallback lives in `CopyMarkScanner`.
    func exifCaptureDate(for url: URL) async -> Date? {
        for tag in MediaMetadata.exifToolDateTags {
            guard let result = try? await run(
                arguments: MediaMetadata.exifToolArguments(tagName: tag.label, file: url)
            ) else { continue }
            if let metadata = MediaMetadata.resolve(
                exiftoolValue: MediaScanner.firstValueLine(result.stdout),
                source: tag
            ) {
                return metadata.date
            }
        }
        return nil
    }
}

/// Recursive, non-mutating source scan with per-file date resolution.
/// Failures (unreadable file, no date at all) are logged and skipped so one
/// bad file never aborts the run — the script's behavior.
struct CopyMarkScanner {
    var fileManager: FileManager
    var dateResolver: any CopyMarkDateResolving
    /// `FileManager` fallback, injectable for tests.
    var fileDate: (URL) -> Date?
    var log: (String) -> Void

    init(fileManager: FileManager = .default,
         dateResolver: any CopyMarkDateResolving,
         fileDate: @escaping (URL) -> Date? = { url in
            (try? FileManager.default.attributesOfItem(atPath: url.path))?[.creationDate] as? Date
         },
         log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.dateResolver = dateResolver
        self.fileDate = fileDate
        self.log = log
    }

    /// Walks `root` recursively, classifies every regular file and resolves
    /// its capture date. `recopy` mirrors the script's `--recopy`: already
    /// marked `.copied` inputs join the RAW set. Results are sorted by path
    /// for a stable preview.
    func scan(root: URL, recopy: Bool = false) async -> CopyMarkScanResult {
        let fileManager = self.fileManager
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            log("Scansione non riuscita: \(root.lastPathComponent) non è una cartella")
            return CopyMarkScanResult()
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
            return CopyMarkScanResult()
        }
        var files: [CopyMarkFile] = []
        var skipped: [String] = []
        for url in urls {
            guard let type = CopyMarkType.type(for: url, recopy: recopy),
                  Self.isRegularFile(fileManager, url) else { continue }
            guard let (date, usedFallback) = await resolveDate(for: url) else {
                log("Ignorato \(url.lastPathComponent): nessuna data di acquisizione")
                skipped.append(url.lastPathComponent)
                continue
            }
            files.append(CopyMarkFile(url: url,
                                      type: type,
                                      date: date,
                                      dateSourceIsFallback: usedFallback))
        }
        files.sort { $0.url.path < $1.url.path }
        log("Analizzati \(files.count) file da copiare")
        return CopyMarkScanResult(files: files, skipped: skipped)
    }

    /// ExifTool first, `FileManager` fallback (the script's
    /// `os.path.getctime` / birth time) when the tool finds nothing.
    func resolveDate(for url: URL) async -> (date: Date, usedFallback: Bool)? {
        if let exif = await dateResolver.exifCaptureDate(for: url) {
            return (exif, false)
        }
        guard let file = fileDate(url) else { return nil }
        return (file, true)
    }

    private static func isRegularFile(_ fileManager: FileManager, _ url: URL) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeRegular
    }
}

// MARK: - Planning

/// One previewable filesystem step: copying one source file to one
/// destination directory (RAW branch: `{date}_{identifier}{EXT}`; video:
/// original name, as the script's `shutil.copy` leaves it).
struct CopyMarkCopyItem: Identifiable, Equatable, Sendable {
    let source: URL
    let destinationDirectory: URL
    let destination: URL

    var id: String { "\(source.path)|\(destination.path)" }

    var destinationName: String { destination.lastPathComponent }

    var stepDescription: String {
        "Copia in \(destinationDirectory.lastPathComponent)/\(destinationName)"
    }

    /// The shared safety path identifies this row by destination path.
    var previewItem: OperationPreviewItem {
        OperationPreviewItem(
            path: "copy|\(destination.path)",
            action: "\(source.lastPathComponent) → \(stepDescription)"
        )
    }
}

/// The post-copy source marking, exactly as the script performs it:
/// RAW/JPG append `.copied` to the full original name
/// (`f.with_name(f.name + '.copied')`), video replaces the extension
/// (`v.with_suffix('.copied')`). No date, no underscore stripping.
struct CopyMarkMarkItem: Identifiable, Equatable, Sendable {
    let source: URL
    /// The script's mark name: original name plus terminal `.copied`
    /// (photos/raw) or original extension replaced by `.copied` (video).
    let markedName: String
    let markedURL: URL

    var id: String { markedURL.path }

    var stepDescription: String {
        "Marca \(source.lastPathComponent) → \(markedName)"
    }

    /// The shared safety path identifies this row by the marked URL.
    var previewItem: OperationPreviewItem {
        OperationPreviewItem(
            path: "mark|\(markedURL.path)",
            action: "\(source.lastPathComponent) → \(stepDescription)"
        )
    }
}

/// Pure plan builders. Existence checks run against the passed
/// `existing` closure so the preview and the executor never disagree and
/// the plan is testable without touching a real directory.
enum CopyMarkPlan {

    /// The script's mark name: RAW/JPG append `.copied` to the stored
    /// name (recopying a `.copied` file therefore becomes `x.copied.copied`,
    /// exactly as the script does); video replaces the extension.
    static func markedName(for url: URL, type: CopyMarkType) -> String {
        switch type {
        case .raw: return url.lastPathComponent + ".copied"
        case .video:
            return url.deletingPathExtension().lastPathComponent + ".copied"
        }
    }

    /// One copy step per (file, destination) pair. A destination that
    /// already exists (or is already reserved by another step of the same
    /// plan) turns the whole step into an explicit collision skip: no
    /// silent overwrite, no renumbering.
    static func copyItems(scan: CopyMarkScanResult,
                          destinations: [URL],
                          existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [CopyMarkCopyItem] {
        var reserved = Set<String>()
        var items: [CopyMarkCopyItem] = []
        for file in scan.files {
            let date = CopyMarkNaming.date(file.date)
            for destinationDirectory in destinations {
                let destination = destinationDirectory
                    .appendingPathComponent(CopyMarkNaming.destinationName(for: file.url, type: file.type, date: date))
                if existing(destination) || reserved.contains(destination.path) {
                    continue
                }
                reserved.insert(destination.path)
                items.append(CopyMarkCopyItem(source: file.url,
                                              destinationDirectory: destinationDirectory,
                                              destination: destination))
            }
        }
        return items
    }

    /// One mark step per scanned file, computed from the scan (so marked
    /// names are stable even when every copy of a file is a collision
    /// skip). A name already present is a collision: the mark step is
    /// omitted rather than overwriting, and the caller reports it.
    static func markItems(scan: CopyMarkScanResult,
                          existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> (marks: [CopyMarkMarkItem], collisions: [String]) {
        var marks: [CopyMarkMarkItem] = []
        var collisions: [String] = []
        for file in scan.files {
            let markedName = markedName(for: file.url, type: file.type)
            let markedURL = file.url.deletingLastPathComponent().appendingPathComponent(markedName)
            if existing(markedURL) {
                collisions.append(markedName)
                continue
            }
            marks.append(CopyMarkMarkItem(source: file.url, markedName: markedName, markedURL: markedURL))
        }
        return (marks, collisions)
    }
}

// MARK: - Execution

/// Performs the confirmed steps. Copies first — every source file marks
/// only when all of its required destination copies succeeded (the
/// script's invariant); marking is the plain, unguarded rename the script
/// uses, so a stale `.copied` name is replaced and re-copying an already
/// marked input (recopy) re-marks it idempotently. Per-file failures are
/// retained and logged; the remaining files continue.
struct CopyMarkExecutor {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    /// `items` are the confirmed preview rows (`copy|<dest>` for copy
    /// steps, `mark|<markedURL>` for mark steps), matched back to their
    /// plan entries. Returns one result per executed step.
    func execute(items: [OperationPreviewItem],
                 copies: [CopyMarkCopyItem],
                 marks: [CopyMarkMarkItem]) -> [FileResult] {
        var results = executeCopies(items, copies: copies)
        results.append(contentsOf: executeMarks(items, marks: marks, copies: copies, copyResults: results))
        return results
    }

    func executeCopies(_ items: [OperationPreviewItem], copies: [CopyMarkCopyItem]) -> [FileResult] {
        let byDestination = Dictionary(uniqueKeysWithValues: copies.map { ($0.destination.path, $0) })
        // ponytail: sequential copies — the Python script was too;
        // parallelize with TaskGroup if large libraries get slow.
        var results: [FileResult] = []
        for item in items {
            guard let step = copyStep(for: item, byDestination: byDestination) else {
                continue // not a copy row
            }
            do {
                try copy(step)
                results.append(FileResult(item: item, outcome: .succeeded))
            } catch {
                let message = (error as? CopyMarkError)?.message ?? error.localizedDescription
                log("Copia fallita \(step.source.lastPathComponent): \(message)")
                results.append(FileResult(item: item, outcome: .failed(reason: message)))
            }
        }
        return results
    }

    /// One mark row per scanned file. The mark runs only when every
    /// confirmed copy row of that source succeeded; files without any
    /// confirmed copy row (all destinations collided) still mark, matching
    /// the script, which marks whatever it scanned.
    func executeMarks(_ items: [OperationPreviewItem],
                      marks: [CopyMarkMarkItem],
                      copies: [CopyMarkCopyItem],
                      copyResults: [FileResult]) -> [FileResult] {
        var results: [FileResult] = []
        for mark in marks {
            guard let item = items.first(where: { $0.path == "mark|\(mark.id)" }) else {
                continue // mark row not in the confirmed preview
            }
            let copiesForSource = copies
                .filter { $0.source.path == mark.source.path }
            if let failed = failedCopyDestination(in: copyResults, copies: copiesForSource) {
                log("Non marcato \(mark.source.lastPathComponent): copia fallita in \(failed)")
                results.append(FileResult(item: item, outcome: .skipped(reason: "copia fallita: \(failed)")))
                continue
            }
            do {
                try markFile(mark)
                results.append(FileResult(item: item, outcome: .succeeded))
            } catch {
                let message = (error as? CopyMarkError)?.message ?? error.localizedDescription
                log("Marcatura fallita \(mark.source.lastPathComponent): \(message)")
                results.append(FileResult(item: item, outcome: .failed(reason: message)))
            }
        }
        return results
    }

    private func copyStep(for item: OperationPreviewItem,
                          byDestination: [String: CopyMarkCopyItem]) -> CopyMarkCopyItem? {
        guard item.path.hasPrefix("copy|") else { return nil }
        return byDestination[String(item.path.dropFirst("copy|".count))]
    }

    /// The destination of the first confirmed copy row of `copies` that did
    /// not succeed, or nil when all confirmed copies of the file passed.
    private func failedCopyDestination(in copyResults: [FileResult],
                                       copies: [CopyMarkCopyItem]) -> String? {
        for copy in copies {
            let rowPath = "copy|\(copy.destination.path)"
            if let result = copyResults.first(where: { $0.item.path == rowPath }),
               result.outcome != .succeeded {
                return copy.destination.path
            }
        }
        return nil
    }

    private func copy(_ step: CopyMarkCopyItem) throws {
        guard fileManager.fileExists(atPath: step.source.path) else {
            throw CopyMarkError.missingSource(step.source)
        }
        try fileManager.createDirectory(
            at: step.destinationDirectory,
            withIntermediateDirectories: true
        )
        // Guarded copy: refuse to overwrite even if the destination came
        // into existence after planning (defense in depth over the
        // collision skip computed in the plan).
        if fileManager.fileExists(atPath: step.destination.path) {
            throw CopyMarkError.destinationExists(step.destination)
        }
        try fileManager.copyItem(at: step.source, to: step.destination)
        log("Copiato \(step.source.lastPathComponent) → \(step.destination.path)")
    }

    /// The script's unguarded rename: `os.rename` replaces whatever is at
    /// the target, so an old `.copied` mark is overwritten — recopy works.
    private func markFile(_ mark: CopyMarkMarkItem) throws {
        guard fileManager.fileExists(atPath: mark.source.path) else {
            throw CopyMarkError.missingSource(mark.source)
        }
        try fileManager.moveItem(at: mark.source, to: mark.markedURL)
        log("Marcato \(mark.source.lastPathComponent) → \(mark.markedURL.path)")
    }
}

enum CopyMarkError: LocalizedError {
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
