import Foundation

/// Shared core for the import-by-date and Live Photo workflows.
///
/// Both workflows use the same file classification (`MediaKind`/
/// `MediaClassification`), the same ExifTool metadata-date chain
/// (`MediaScanner` + `MediaMetadata`) and the same planning/execution path
/// (`MediaImportPlan` + `MediaImportExecutor`), ported from `foldafoto.sh3`.
/// ExifTool is abstracted behind `MetadataQuerying` so the planning and
/// metadata resolution stay pure enough for fixture-based tests.

// MARK: - File classification

/// Kinds of media the workflows understand.
enum MediaKind: String, Sendable, Equatable {
    case photo
    case video
}

/// Pure classification rules, ported from `foldafoto.sh3`:
/// JPG / JPEG / PNG / HEIC are photos, MOV / MP4 are videos.
enum MediaClassificationRules {
    static let photoExtensions: Set<String> = ["jpg", "jpeg", "png", "heic"]
    static let videoExtensions: Set<String> = ["mov", "mp4"]

    static func kind(for url: URL) -> MediaKind? {
        let ext = url.pathExtension.lowercased()
        if photoExtensions.contains(ext) { return .photo }
        if videoExtensions.contains(ext) { return .video }
        return nil
    }

    static func isSupported(_ url: URL) -> Bool {
        kind(for: url) != nil
    }
}

/// The result of classifying one file.
struct MediaClassification: Equatable, Sendable {
    let url: URL
    let kind: MediaKind
    /// ExifTool `ContentIdentifier`, present only on MOVs that belong to a
    /// Live Photo. `nil` when the tag is absent, empty, or unreadable.
    let contentIdentifier: String?

    init(url: URL, kind: MediaKind, contentIdentifier: String? = nil) {
        self.url = url
        self.kind = kind
        self.contentIdentifier = (kind == .video && contentIdentifier?.isEmpty == false)
            ? contentIdentifier
            : nil
    }

    var isLivePhoto: Bool {
        kind == .video && contentIdentifier != nil
    }
}

/// One discovered media file plus its resolved metadata.
struct MediaInput: Equatable, Sendable {
    let classification: MediaClassification
    let metadata: MediaMetadata?
}

// MARK: - Metadata date resolution

/// Which source supplied a media file's date, in resolution order.
enum DateSource: String, CaseIterable, Sendable, Equatable {
    case dateTimeOriginal
    case createDate
    case mediaCreateDate
    case trackCreateDate
    case fileManager

    var label: String {
        switch self {
        case .dateTimeOriginal: "DateTimeOriginal"
        case .createDate: "CreateDate"
        case .mediaCreateDate: "MediaCreateDate"
        case .trackCreateDate: "TrackCreateDate"
        case .fileManager: "Data di modifica file"
        }
    }
}

/// A resolved media date with its year/month destination.
struct MediaMetadata: Equatable, Sendable {
    let date: Date
    let source: DateSource
    let yearMonth: YearMonth

    /// The single ExifTool invocation for one tag, exactly as `foldafoto.sh3`
    /// queried it: `-q -q -s -s -s -<Tag> <file>`. One tag per call on
    /// purpose: with `-s -s -s` exiftool omits absent tags, so a multi-tag
    /// query's output lines cannot be mapped back to their tags.
    static func exifToolArguments(tagName: String, file: URL) -> [String] {
        ["-q", "-q", "-s", "-s", "-s", "-\(tagName)", file.path]
    }

    /// Resolution order: DateTimeOriginal, CreateDate, MediaCreateDate,
    /// TrackCreateDate. (FileModifyDate in the shell script is covered by
    /// the `FileManager` modification-date fallback.)
    static let exifToolDateTags: [DateSource] = [
        .dateTimeOriginal, .createDate, .mediaCreateDate, .trackCreateDate,
    ]

    /// Parses one `-s -s -s` output value for `source`. Returns `nil` for
    /// empty output, 1970-epoch values (the shell script's
    /// `grep -v '^1970:'` port), and values not in exiftool's
    /// `YYYY:MM:DD HH:MM:SS` shape.
    static func resolve(exiftoolValue value: String?, source: DateSource) -> MediaMetadata? {
        guard let value, !value.isEmpty, !value.hasPrefix("1970:") else { return nil }
        guard let date = dateFormatter.date(from: value) else { return nil }
        return MediaMetadata(date: date, source: source, yearMonth: YearMonth(date: date))
    }

    /// Final fallback: the `FileManager` modification date.
    static func resolve(fileManagerModification date: Date) -> MediaMetadata {
        MediaMetadata(date: date, source: .fileManager, yearMonth: YearMonth(date: date))
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()
}

/// A YYYY/MM destination folder.
struct YearMonth: Equatable, Sendable {
    let year: Int
    let month: Int

    /// A `Date` always has a Gregorian year/month; the clamping only guards
    /// pathological inputs.
    init(date: Date) {
        let components = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        self.year = components.year ?? 1970
        self.month = min(max(components.month ?? 1, 1), 12)
    }

    init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    /// `YYYY/MM` relative path for the destination.
    var directory: String {
        String(format: "%04d/%02d", year, month)
    }

    /// Display form, e.g. `2024/03`.
    var display: String { directory }
}

// MARK: - Planning

/// One concrete, previewable filesystem step.
struct ImportPlanItem: Identifiable, Equatable, Sendable {
    enum Step: Equatable, Sendable {
        /// Copy the source into `destination/YYYY/MM` (import-by-date).
        case copy
        /// Move the Live Photo video into `destination/livephoto` (the photo
        /// is never touched).
        case moveLivePhoto
    }

    let input: MediaInput
    let destination: URL
    let step: Step
    let notes: [String]

    var id: String { "\(input.classification.url.path)|\(step)|\(destination.path)" }
    var source: URL { input.classification.url }
    var yearMonth: YearMonth? { input.metadata?.yearMonth }
    var previewPath: String { destination.path }

    /// The per-file source note shown in the preview and the results.
    var stepDescription: String {
        var parts: [String]
        switch step {
        case .copy:
            parts = ["Copia in \(destination.path)"]
            if let metadata = input.metadata {
                parts.append("data: \(metadata.source.label)")
            }
        case .moveLivePhoto:
            parts = ["Sposta in livephoto/"]
        }
        parts.append(contentsOf: notes)
        return parts.joined(separator: " · ")
    }

    /// Import-by-date archives successfully processed sources, only, into the
    /// source folder's `archived/`. Live Photo videos are moved, not copied,
    /// so they have nothing left to archive.
    var archiveTarget: URL? {
        guard step == .copy else { return nil }
        let parent = source.deletingLastPathComponent()
        return parent.appendingPathComponent("archived", isDirectory: true)
            .appendingPathComponent(source.lastPathComponent)
    }
}

/// Pure plan builders. No filesystem access happens here beyond existence
/// checks for collision-safe naming; everything else is derived from the
/// scan inputs so the preview and the mutation can never disagree.
enum MediaImportPlan {

    /// Returns `url`, or `name (1).ext`, `name (2).ext`, ... when the target
    /// already exists, so neither copies nor moves ever overwrite.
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

    /// Import-by-date plan: one collision-safe copy per dated file, into
    /// `destination/YYYY/MM`. Files without a resolvable date are skipped.
    /// HEIC files are preserved as-is; that limitation is surfaced in the
    /// preview, the results and the log.
    static func importPlan(inputs: [MediaInput],
                           destination: URL,
                           existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [ImportPlanItem] {
        inputs.compactMap { input in
            guard let metadata = input.metadata else { return nil }
            var notes: [String] = []
            if input.classification.url.pathExtension.lowercased() == "heic" {
                notes.append("HEIC mantenuto senza conversione")
            }
            let target = destination
                .appendingPathComponent(metadata.yearMonth.directory, isDirectory: true)
                .appendingPathComponent(input.classification.url.lastPathComponent)
            return ImportPlanItem(
                input: input,
                destination: collisionSafe(target, existing: existing),
                step: .copy,
                notes: notes
            )
        }
    }

    /// Live Photo plan: one move per matching video, into
    /// `destination/livephoto/`. The photo half is never touched.
    ///
    /// Matching is by ExifTool `ContentIdentifier`; when it is absent, the
    /// basename fallback pairs the video with a same-named photo in the scan,
    /// and only when `useBasenameFallback` is on. Unmatched videos are
    /// skipped. The applied matching rule is always visible in the note.
    static func livePhotoPlan(inputs: [MediaInput],
                              destination: URL,
                              useBasenameFallback: Bool,
                              existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [ImportPlanItem] {
        let photoBasenameStems = Set(
            inputs
                .filter { $0.classification.kind == .photo }
                .map { $0.classification.url.deletingPathExtension().lastPathComponent }
        )
        return inputs.compactMap { input in
            guard input.classification.kind == .video else { return nil }
            let video = input.classification.url
            let stem = video.deletingPathExtension().lastPathComponent
            let note: String
            if let identifier = input.classification.contentIdentifier {
                note = "ContentIdentifier: \(identifier)"
            } else if useBasenameFallback, photoBasenameStems.contains(stem) {
                note = "Coppia per nome file (senza ContentIdentifier)"
            } else {
                return nil
            }
            let target = destination
                .appendingPathComponent("livephoto", isDirectory: true)
                .appendingPathComponent(video.lastPathComponent)
            return ImportPlanItem(
                input: input,
                destination: collisionSafe(target, existing: existing),
                step: .moveLivePhoto,
                notes: [note]
            )
        }
    }
}

// MARK: - Execution

/// Performs a confirmed plan's steps and returns per-file results. Never
/// archives or moves anything before the caller (the shared runner) has
/// verified the confirmation.
struct MediaImportExecutor {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    /// Import-by-date: execute the planned copies and archive each source
    /// only after its own copy succeeded. `items` are the confirmed preview
    /// rows; each is matched back to its plan step.
    func execute(items: [OperationPreviewItem], plan: [ImportPlanItem]) throws -> [FileResult] {
        try executeSteps(plan)
    }

    /// Live Photo: execute the planned video moves.
    func execute(items: [ImportPlanItem]) -> [FileResult] {
        (try? executeSteps(items)) ?? []
    }

    private func executeSteps(_ plan: [ImportPlanItem]) throws -> [FileResult] {
        // ponytail: sequential, one at a time — the shell script was too;
        // parallelize with TaskGroup if large libraries get slow.
        var results: [FileResult] = []
        for step in plan {
            do {
                try perform(step)
                results.append(FileResult(
                    item: OperationPreviewItem(path: step.previewPath, action: step.stepDescription),
                    outcome: .succeeded
                ))
            } catch let error as MediaImportError {
                log("Fallito \(step.source.lastPathComponent): \(error.message)")
                results.append(FileResult(
                    item: OperationPreviewItem(path: step.previewPath, action: step.stepDescription),
                    outcome: .failed(reason: error.message)
                ))
            } catch {
                let message = error.localizedDescription
                log("Fallito \(step.source.lastPathComponent): \(message)")
                results.append(FileResult(
                    item: OperationPreviewItem(path: step.previewPath, action: step.stepDescription),
                    outcome: .failed(reason: message)
                ))
            }
        }
        return results
    }

    private func perform(_ step: ImportPlanItem) throws {
        guard fileManager.fileExists(atPath: step.source.path) else {
            throw MediaImportError.missingSource
        }
        switch step.step {
        case .copy:
            let folder = step.destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try fileManager.copyItem(at: step.source, to: step.destination)
            log("Copiato \(step.source.lastPathComponent) → \(step.destination.path)")
            if let archiveTarget = step.archiveTarget {
                let archiveFolder = archiveTarget.deletingLastPathComponent()
                try fileManager.createDirectory(at: archiveFolder, withIntermediateDirectories: true)
                try fileManager.moveItem(at: step.source, to: archiveTarget)
                log("Archiviato \(step.source.lastPathComponent) → \(archiveTarget.path)")
            }
        case .moveLivePhoto:
            let folder = step.destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
            try fileManager.moveItem(at: step.source, to: step.destination)
            log("Spostato \(step.source.lastPathComponent) → \(step.destination.path)")
        }
    }
}

enum MediaImportError: LocalizedError {
    case missingSource

    var message: String {
        switch self {
        case .missingSource: "Sorgente non più presente"
        }
    }

    var errorDescription: String? { message }
}

// MARK: - Scanning

/// Metadata queries as the scanner sees them: argument lists in, one
/// exiftool result out. `ExifToolEngine` conforms directly.
protocol MetadataQuerying: Sendable {
    func run(arguments: [String]) async throws -> ExifToolProcessResult
}

extension ExifToolEngine: MetadataQuerying {}

/// Recursive, non-mutating discovery of supported media, with the shared
/// metadata-date chain and Live Photo ContentIdentifier detection.
struct MediaScanner {
    var engine: any MetadataQuerying
    var log: (String) -> Void
    var fileManager: FileManager

    init(engine: any MetadataQuerying,
         log: @escaping (String) -> Void = { _ in },
         fileManager: FileManager = .default) {
        self.engine = engine
        self.log = log
        self.fileManager = fileManager
    }

    /// Walks `root` recursively and returns every supported file with its
    /// resolved metadata, in a stable (sorted) order. Videos are probed for
    /// a Live Photo `ContentIdentifier`.
    func discoverMedia(in root: URL) async -> [MediaInput] {
        let fileManager = self.fileManager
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
            log("Analisi non riuscita: impossibile leggere \(root.path)")
            return []
        }
        var inputs: [MediaInput] = []
        for url in urls {
            guard let kind = MediaClassificationRules.kind(for: url) else { continue }
            var identifier: String?
            if kind == .video {
                identifier = await contentIdentifier(of: url)
            }
            let classification = MediaClassification(url: url, kind: kind, contentIdentifier: identifier)
            inputs.append(MediaInput(classification: classification, metadata: await metadata(for: url)))
        }
        inputs.sort { $0.classification.url.path < $1.classification.url.path }
        log("Trovati \(inputs.count) file multimediali in \(root.path)")
        return inputs
    }

    /// The full metadata-date chain for one file: the ExifTool tags in
    /// precedence order (first non-1970 value wins), then the `FileManager`
    /// modification date as final fallback.
    func metadata(for url: URL) async -> MediaMetadata? {
        for tag in MediaMetadata.exifToolDateTags {
            guard let result = try? await engine.run(
                arguments: MediaMetadata.exifToolArguments(tagName: tag.label, file: url)
            ) else { continue }
            if let metadata = MediaMetadata.resolve(exiftoolValue: Self.firstValueLine(result.stdout), source: tag) {
                return metadata
            }
        }
        if let attributes = try? fileManager.attributesOfItem(atPath: url.path),
           let modified = attributes[.modificationDate] as? Date {
            return MediaMetadata.resolve(fileManagerModification: modified)
        }
        return nil
    }

    /// The `ContentIdentifier` of a Live Photo video, or `nil` when the tag
    /// is absent or empty.
    func contentIdentifier(of url: URL) async -> String? {
        guard let result = try? await engine.run(arguments: ["-q", "-q", "-s", "-s", "-s", "-ContentIdentifier", url.path])
        else { return nil }
        return Self.firstValueLine(result.stdout)
    }

    /// `-s -s -s` prints bare values; the first non-empty line is the value.
    static func firstValueLine(_ stdout: String) -> String? {
        stdout
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }
}
