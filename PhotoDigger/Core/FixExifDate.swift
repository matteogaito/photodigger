import Foundation

/// Focused port of the `photodigger.py` `fixexifdate` branch.
///
/// The workflow applies a signed seconds offset to every file's EXIF
/// `DateTimeOriginal`. Scanning is strictly read-only: it enumerates the
/// authorized source directory, classifies files with the script's `raws`
/// extension set and resolves each original EXIF date through the shared
/// ExifTool client. Every mutation is planned as three steps per file —
/// (1) backup copy into `backup/` under the source, (2) the ExifTool
/// `DateTimeOriginal` write with the script's `-P -overwrite_original`
/// flags, (3) rename to `{compact date}_{CRC32}{ext}` — and executes only
/// through the shared preview-bound confirmation path. The backup always
/// happens before the write, a final-name collision rejects the whole file,
/// and a failed write/rename leaves the original recoverable (the backup
/// keeps the untouched bytes; the rename is skipped when the write fails).

// MARK: - Naming, CRC32 and date arithmetic

enum FixExifDateNaming {

    /// The exiftool `DateTimeOriginal` wire format, shared with the import
    /// pipeline (`MediaMetadata` uses the same `en_US_POSIX` shape).
    /// Parsing is faithful to the script's `strptime`: no 1970 rejection.
    static let exifDateFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    /// The script's `corrected_date.replace(':', '').replace(' ', '')`:
    /// `YYYYMMDDHHMMSS` in the local zone (the script's naive-datetime
    /// equivalent).
    static func compactDate(_ date: Date) -> String {
        exifDateFormat.string(from: date)
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: " ", with: "")
    }

    /// `zlib.crc32` of the raw bytes, as the script computes it.
    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    /// The script's final name: `{compact date}_{CRC32 as unsigned int}{ext}`.
    static func finalName(correctedDate: Date, crc: UInt32, url: URL) -> String {
        let ext = url.pathExtension
        let base = "\(compactDate(correctedDate))_\(crc)"
        return ext.isEmpty ? base : "\(base).\(ext)"
    }
}

// MARK: - EXIF reading (script field: DateTimeOriginal only)

/// Resolves the EXIF `DateTimeOriginal` of one file with a single
/// `ExifToolEngine` call, exactly the tag the script reads for this
/// workflow (no CreateDate chain, no file-system fallback).
protocol FixExifDateReading: Sendable {
    /// The file's EXIF `DateTimeOriginal`, or nil when the tag is absent,
    /// unreadable or not in exiftool's `YYYY:MM:DD HH:MM:SS` shape.
    func exifDateTimeOriginal(for url: URL) async -> Date?
}

extension ExifToolEngine: FixExifDateReading {
    func exifDateTimeOriginal(for url: URL) async -> Date? {
        guard let result = try? await run(
            arguments: MediaMetadata.exifToolArguments(tagName: "DateTimeOriginal", file: url)
        ) else { return nil }
        guard let value = MediaScanner.firstValueLine(result.stdout) else { return nil }
        return FixExifDateNaming.exifDateFormat.date(from: value)
    }
}

// MARK: - Scan

/// One classified source file with its original EXIF date and the planned
/// correction.
struct FixExifDateFile: Identifiable, Equatable, Sendable {
    let url: URL
    /// The EXIF `DateTimeOriginal` as read before the correction.
    let originalDate: Date
    /// `originalDate + offset` seconds.
    let correctedDate: Date
    /// The CRC32 of the original bytes, computed in the scan because the
    /// final name must be previewable before anything mutates.
    let crc: UInt32?

    init(url: URL, originalDate: Date, correctedDate: Date, crc: UInt32?) {
        self.url = url
        self.originalDate = originalDate
        self.correctedDate = correctedDate
        self.crc = crc
    }

    var id: String { url.path }
    var name: String { url.lastPathComponent }

    /// `backup/` destination of the pre-write copy.
    var backupURL: URL {
        url.deletingLastPathComponent()
            .appendingPathComponent("backup", isDirectory: true)
            .appendingPathComponent(url.lastPathComponent)
    }
    /// Rename destination once the corrected EXIF date is written.
    var finalURL: URL? {
        guard let crc else { return nil }
        return url.deletingLastPathComponent()
            .appendingPathComponent(FixExifDateNaming.finalName(correctedDate: correctedDate, crc: crc, url: url))
    }

    var originalDateLabel: String { FixExifDateNaming.exifDateFormat.string(from: originalDate) }
    var correctedDateLabel: String { FixExifDateNaming.exifDateFormat.string(from: correctedDate) }

    var stepDescription: String {
        "\(originalDateLabel) → \(correctedDateLabel)"
    }
}

/// The result of one read-only source scan. Nothing is written.
struct FixExifDateScanResult: Equatable {
    var files: [FixExifDateFile]
    /// Classified names that were unreadable and skipped.
    var skipped: [String]

    init(files: [FixExifDateFile] = [], skipped: [String] = []) {
        self.files = files
        self.skipped = skipped
    }
}

/// Recursive, non-mutating source scan. A file is skipped (and logged) when
/// its EXIF `DateTimeOriginal` is missing or its bytes cannot be read for
/// the CRC32 — the script's fail-and-continue behavior.
struct FixExifDateScanner {
    var fileManager: FileManager
    var dateReader: any FixExifDateReading
    var log: (String) -> Void

    init(fileManager: FileManager = .default,
         dateReader: any FixExifDateReading,
         log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.dateReader = dateReader
        self.log = log
    }

    /// Walks `root` recursively and classifies every regular file against
    /// the script's `raws` set (the same set the copy workflow reuses).
    /// Results are sorted by path for a stable preview.
    func scan(root: URL, offsetSeconds: Int) async -> FixExifDateScanResult {
        let fileManager = self.fileManager
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            log("Scansione non riuscita: \(root.lastPathComponent) non è una cartella")
            return FixExifDateScanResult()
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
            return FixExifDateScanResult()
        }
        var files: [FixExifDateFile] = []
        var skipped: [String] = []
        for url in urls {
            // The script's `raws` membership check (case-insensitive).
            let ext = "." + url.pathExtension.lowercased()
            guard CopyMarkType.rawExtensions.contains(ext),
                  Self.isRegularFile(fileManager, url) else { continue }
            guard let originalDate = await dateReader.exifDateTimeOriginal(for: url) else {
                log("Ignorato \(url.lastPathComponent): nessuna data EXIF (DateTimeOriginal)")
                skipped.append(url.lastPathComponent)
                continue
            }
            guard let data = try? fileManager.contents(atPath: url.path) else {
                log("Ignorato \(url.lastPathComponent): file non leggibile")
                skipped.append(url.lastPathComponent)
                continue
            }
            let crc = FixExifDateNaming.crc32(data)
            files.append(FixExifDateFile(
                url: url,
                originalDate: originalDate,
                correctedDate: originalDate.addingTimeInterval(TimeInterval(offsetSeconds)),
                crc: crc
            ))
        }
        files.sort { $0.url.path < $1.url.path }
        log("Analizzati \(files.count) file per la correzione data EXIF")
        return FixExifDateScanResult(files: files, skipped: skipped)
    }

    private static func isRegularFile(_ fileManager: FileManager, _ url: URL) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeRegular
    }
}

// MARK: - Planning

/// The confirmed-per-file step set: backup copy, EXIF write, rename.
struct FixExifDateStep: Identifiable, Equatable, Sendable {
    let source: URL
    let backup: URL
    let finalURL: URL
    let correctedDate: Date
    /// The exact `DateTimeOriginal` value written, in exiftool wire format.
    let correctedDateValue: String

    var id: String { source.path }
    var name: String { source.lastPathComponent }

    var stepDescription: String {
        "backup → data \(correctedDateValue) → \(finalURL.lastPathComponent)"
    }

    /// The shared safety path identifies this row by the source path.
    var previewItem: OperationPreviewItem {
        OperationPreviewItem(
            path: "fixexif|\(source.path)",
            action: "\(source.lastPathComponent) \(stepDescription)"
        )
    }
}

/// Pure plan builder. A collision — a `backup/` entry already present, a
/// final name already taken, a planned final name claimed twice inside the
/// same plan, or an unreadable file with no CRC — rejects that whole file
/// into `rejections` (human-readable, for the preview): no partial file, no
/// silent overwrite. Everything else becomes a confirmable step.
enum FixExifDatePlan {
    static func steps(
        scan: FixExifDateScanResult,
        existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> (steps: [FixExifDateStep], rejections: [String]) {
        var reservedFinal = Set<String>()
        var steps: [FixExifDateStep] = []
        var rejections: [String] = []
        for file in scan.files {
            guard let finalURL = file.finalURL else {
                rejections.append("\(file.name): file non leggibile")
                continue
            }
            if existing(file.backupURL) {
                rejections.append("\(file.name): backup già presente")
                continue
            }
            if existing(finalURL) {
                rejections.append("\(file.name): nome finale già presente (\(finalURL.lastPathComponent))")
                continue
            }
            if reservedFinal.contains(finalURL.path) {
                rejections.append("\(file.name): nome finale già pianificato (\(finalURL.lastPathComponent))")
                continue
            }
            reservedFinal.insert(finalURL.path)
            steps.append(FixExifDateStep(
                source: file.url,
                backup: file.backupURL,
                finalURL: finalURL,
                correctedDate: file.correctedDate,
                correctedDateValue: FixExifDateNaming.exifDateFormat.string(from: file.correctedDate)
            ))
        }
        return (steps, rejections)
    }
}

// MARK: - Execution

/// Performs the confirmed steps per file, in the script's order: backup
/// copy first, then the EXIF write, then the rename. A failed step stops
/// that file only — the remaining files continue — and the file is left
/// recoverable: on write failure the original keeps its bytes and name, on
/// rename failure the corrected bytes stay in place with a backup of the
/// original under `backup/`.
struct FixExifDateExecutor {
    var fileManager: FileManager
    var engine: any MetadataQuerying
    var log: (String) -> Void

    init(fileManager: FileManager = .default,
         engine: any MetadataQuerying,
         log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.engine = engine
        self.log = log
    }

    /// `items` are the confirmed preview rows (`fixexif|<sourcePath>`),
    /// matched back to their plan steps. Returns one result per executed
    /// step, in plan order.
    func execute(items: [OperationPreviewItem], steps: [FixExifDateStep]) async -> [FileResult] {
        let bySource = Dictionary(uniqueKeysWithValues: steps.map { ($0.source.path, $0) })
        // ponytail: sequential, one file at a time — the Python script was
        // too; parallelize with TaskGroup if large libraries get slow.
        var results: [FileResult] = []
        for item in items {
            guard item.path.hasPrefix("fixexif|"),
                  let step = bySource[String(item.path.dropFirst("fixexif|".count))] else {
                continue // not a fixexif row
            }
            do {
                try await perform(step)
                results.append(FileResult(item: item, outcome: .succeeded))
            } catch {
                let message = (error as? FixExifDateError)?.message ?? error.localizedDescription
                log("Correzione fallita \(step.name): \(message)")
                results.append(FileResult(item: item, outcome: .failed(reason: message)))
            }
        }
        return results
    }

    private func perform(_ step: FixExifDateStep) async throws {
        guard fileManager.fileExists(atPath: step.source.path) else {
            throw FixExifDateError.missingSource(step.source)
        }
        // 1. Backup copy — always before any byte of the original changes.
        guard !fileManager.fileExists(atPath: step.backup.path) else {
            throw FixExifDateError.backupExists(step.backup)
        }
        try fileManager.createDirectory(
            at: step.backup.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.copyItem(at: step.source, to: step.backup)
        log("Backup \(step.name) → \(step.backup.path)")

        // 2. EXIF write, the script's exact flags: -P -overwrite_original.
        do {
            let writeArguments = ["-P", "-overwrite_original",
                                  "-EXIF:DateTimeOriginal=\(step.correctedDateValue)",
                                  step.source.path]
            _ = try await engine.run(arguments: writeArguments)
            log("Data EXIF corretta per \(step.name): \(step.correctedDateValue)")
        } catch {
            // The original bytes are untouched and the backup preserves
            // them: the file is fully recoverable as it was before.
            throw FixExifDateError.exifWriteFailed(step.source, error.localizedDescription)
        }

        // 3. Rename to {compact date}_{CRC32}{ext}.
        guard !fileManager.fileExists(atPath: step.finalURL.path) else {
            // Rare: the name appeared after planning. Bytes are corrected;
            // the pre-correction original is still the backup.
            throw FixExifDateError.finalNameCollision(step.finalURL)
        }
        do {
            try fileManager.moveItem(at: step.source, to: step.finalURL)
            log("Rinominato \(step.name) → \(step.finalURL.lastPathComponent)")
        } catch {
            // The corrected file stays in place under its old name and the
            // original bytes are in the backup: nothing is lost.
            throw FixExifDateError.renameFailed(step.source, error.localizedDescription)
        }
    }
}

enum FixExifDateError: LocalizedError {
    case missingSource(URL)
    case backupExists(URL)
    case finalNameCollision(URL)
    case exifWriteFailed(URL, String)
    case renameFailed(URL, String)

    var message: String {
        switch self {
        case .missingSource(let url): "Sorgente non più presente: \(url.lastPathComponent)"
        case .backupExists(let url): "Backup già presente: \(url.lastPathComponent)"
        case .finalNameCollision(let url): "Nome finale già presente: \(url.lastPathComponent)"
        case .exifWriteFailed(let url, let detail):
            "Scrittura EXIF fallita (originale intatto, backup in backup/): \(url.lastPathComponent) — \(detail)"
        case .renameFailed(let url, let detail):
            "Rinomina fallita (file corretto presente, backup in backup/): \(url.lastPathComponent) — \(detail)"
        }
    }

    var errorDescription: String? { message }
}
