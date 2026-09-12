import Foundation

/// Focused port of `get_selected.py`.
///
/// The workflow copies the RAW + JPEG pairs that a user marked with
/// `XMP:Label == "Select"` (read through the shared ExifTool client). The
/// script's layout contract: a JPEG lives at `<base>/<album>/<jpeg>` and its
/// RAW at `<base>/<same-stem>.ARW` — the JPEG's parent's parent, same stem.
/// Each confirmed pair is copied per destination: RAW to `selected/`, JPEG
/// to `photos/`. Scanning is strictly read-only; collisions (a target name
/// already present) reject the copy row; every copy runs only through the
/// shared preview-bound confirmation path, never overwriting.

// MARK: - XMP:Label reading (script tag: XMP:Label only)

/// Resolves one file's `XMP:Label` with a single `ExifToolEngine` call,
/// exactly the tag the script reads (`exiftool -XMP:Label <file>`).
protocol SelectedXMPLabelReading: Sendable {
    /// The file's `XMP:Label` value, or nil when the tag is absent or
    /// unreadable. The matching decision (exact "Select") lives in the
    /// scanner, so this returns the raw value.
    func xmpLabel(for url: URL) async -> String?
}

extension ExifToolEngine: SelectedXMPLabelReading {
    func xmpLabel(for url: URL) async -> String? {
        guard let result = try? await run(
            arguments: MediaMetadata.exifToolArguments(tagName: "XMP:Label", file: url)
        ) else { return nil }
        return MediaScanner.firstValueLine(result.stdout)
    }
}

// MARK: - Pair model

/// One selected JPEG with its derived RAW partner.
struct SelectedXMPPair: Identifiable, Equatable, Sendable {
    let jpeg: URL
    /// The RAW the script expects at `<parent-of-parent>/<stem>.ARW`.
    let expectedRaw: URL
    /// The actual partner found on disk, or nil when missing.
    let partnerRaw: URL?

    init(jpeg: URL, expectedRaw: URL, partnerRaw: URL?) {
        self.jpeg = jpeg
        self.expectedRaw = expectedRaw
        self.partnerRaw = partnerRaw
    }

    var id: String { jpeg.path }
    var jpegName: String { jpeg.lastPathComponent }
    /// The script's `file[:-4] + ".ARW"`: drop the last extension, add ARW.
    static func expectedRaw(for jpeg: URL) -> URL {
        jpeg.deletingPathExtension()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(jpeg.deletingPathExtension().lastPathComponent + ".ARW")
    }
}

/// The result of one read-only source scan. Nothing is written.
struct SelectedXMPScanResult: Equatable {
    var pairs: [SelectedXMPPair]
    /// Selected JPEGs whose expected RAW is missing.
    var missingPartners: [String]

    init(pairs: [SelectedXMPPair] = [], missingPartners: [String] = []) {
        self.pairs = pairs
        self.missingPartners = missingPartners
    }
}

// MARK: - Scan

/// Recursive, non-mutating discovery of selected pairs.
///
/// The script lists the JPEG directory once per call; the app generalizes
/// that to a recursive walk so whole libraries can be marked at once. The
/// matching rules stay the script's: only files named `*.jpg`/`*.jpeg` are
/// considered, and a JPEG is selected when its `XMP:Label` is exactly
/// `"Select"` (a label like `"Select2"` must not match).
struct SelectedXMPScanner {
    var fileManager: FileManager
    var labelReader: any SelectedXMPLabelReading
    var log: (String) -> Void

    init(fileManager: FileManager = .default,
         labelReader: any SelectedXMPLabelReading,
         log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.labelReader = labelReader
        self.log = log
    }

    /// The script's `file.endswith(('.jpg', '.jpeg'))`, case-insensitive on
    /// macOS file systems.
    static func isJpeg(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "jpg" || ext == "jpeg"
    }

    /// Walks `root` recursively; every JPEG whose `XMP:Label` is exactly
    /// "Select" becomes a pair with its expected RAW. Pairs are sorted by
    /// JPEG path for a stable preview.
    func scan(root: URL) async -> SelectedXMPScanResult {
        let fileManager = self.fileManager
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            log("Scansione non riuscita: \(root.lastPathComponent) non è una cartella")
            return SelectedXMPScanResult()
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
            return SelectedXMPScanResult()
        }
        var pairs: [SelectedXMPPair] = []
        var missing: [String] = []
        for url in urls {
            guard Self.isJpeg(url),
                  Self.isRegularFile(fileManager, url) else { continue }
            let label = await labelReader.xmpLabel(for: url)
            guard label == "Select" else { continue }
            let expected = SelectedXMPPair.expectedRaw(for: url)
            if fileManager.fileExists(atPath: expected.path) {
                pairs.append(SelectedXMPPair(jpeg: url, expectedRaw: expected, partnerRaw: expected))
            } else {
                log("Mancante RAW per \(url.lastPathComponent): \(expected.lastPathComponent)")
                missing.append(url.lastPathComponent)
            }
        }
        pairs.sort { $0.jpeg.path < $1.jpeg.path }
        log("Trovate \(pairs.count) coppie selezionate (XMP:Label = Select)")
        return SelectedXMPScanResult(pairs: pairs, missingPartners: missing)
    }

    private static func isRegularFile(_ fileManager: FileManager, _ url: URL) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path) else { return false }
        return (attributes[.type] as? FileAttributeType) == .typeRegular
    }
}

// MARK: - Planning

/// One confirmable copy row: one file, one destination.
struct SelectedXMPCopyStep: Identifiable, Equatable, Sendable {
    let source: URL
    let destination: URL

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
    }

    var id: String { "\(source.path)|\(destination.path)" }

    /// `selected/` holds the RAW, `photos/` the JPEG — the script's layout.
    static func subfolder(for url: URL) -> String {
        SelectedXMPScanner.isJpeg(url) ? "photos" : "selected"
    }

    var stepDescription: String {
        "copia \(source.lastPathComponent) → \(Self.subfolder(for: source))/"
    }

    /// The shared safety path identifies this row by `selectedxmp|<source>`.
    var previewItem: OperationPreviewItem {
        OperationPreviewItem(
            path: "selectedxmp|\(source.path)",
            action: stepDescription
        )
    }
}

/// Pure plan builder. One row per (file, destination): the RAW goes to
/// `<destination>/selected/`, the JPEG to `<destination>/photos/`. A
/// collision — a target name already present — rejects that row; nothing is
/// ever overwritten.
enum SelectedXMPPlan {
    static func steps(
        scan: SelectedXMPScanResult,
        destinations: [URL],
        existing: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> (steps: [SelectedXMPCopyStep], rejections: [String]) {
        var steps: [SelectedXMPCopyStep] = []
        var rejections: [String] = []
        for pair in scan.pairs {
            for file in [pair.partnerRaw, pair.jpeg].compactMap({ $0 }) {
                for destination in destinations {
                    let target = destination
                        .appendingPathComponent(SelectedXMPCopyStep.subfolder(for: file), isDirectory: true)
                        .appendingPathComponent(file.lastPathComponent)
                    if existing(target) {
                        rejections.append(
                            "\(file.lastPathComponent) → \(destination.lastPathComponent)/\(SelectedXMPCopyStep.subfolder(for: file)): già presente"
                        )
                    } else {
                        steps.append(SelectedXMPCopyStep(source: file, destination: target))
                    }
                }
            }
        }
        return (steps, rejections)
    }
}

// MARK: - Execution

/// Performs the confirmed copy rows. `items` are the confirmed preview rows
/// (`selectedxmp|<sourcePath>`), matched back to their plan steps. A row
/// whose source vanished or whose target appeared since planning fails that
/// row only; the remaining rows continue.
struct SelectedXMPExecutor {
    var fileManager: FileManager
    var log: (String) -> Void

    init(fileManager: FileManager = .default, log: @escaping (String) -> Void = { _ in }) {
        self.fileManager = fileManager
        self.log = log
    }

    func execute(items: [OperationPreviewItem], steps: [SelectedXMPCopyStep]) -> [FileResult] {
        let bySource = Dictionary(uniqueKeysWithValues: steps.map { ($0.source.path, $0) })
        var results: [FileResult] = []
        for item in items {
            guard item.path.hasPrefix("selectedxmp|"),
                  let step = bySource[String(item.path.dropFirst("selectedxmp|".count))] else {
                continue // not a selectedxmp row
            }
            do {
                try perform(step)
                results.append(FileResult(item: item, outcome: .succeeded))
            } catch {
                let message = (error as? SelectedXMPError)?.message ?? error.localizedDescription
                log("Copia fallita \(step.source.lastPathComponent): \(message)")
                results.append(FileResult(item: item, outcome: .failed(reason: message)))
            }
        }
        return results
    }

    private func perform(_ step: SelectedXMPCopyStep) throws {
        guard fileManager.fileExists(atPath: step.source.path) else {
            throw SelectedXMPError.missingSource(step.source)
        }
        guard !fileManager.fileExists(atPath: step.destination.path) else {
            throw SelectedXMPError.collision(step.destination)
        }
        try fileManager.createDirectory(
            at: step.destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try fileManager.copyItem(at: step.source, to: step.destination)
        log("Copiato \(step.source.lastPathComponent) → \(step.destination.path)")
    }
}

enum SelectedXMPError: LocalizedError {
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
