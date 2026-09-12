import SwiftUI

/// The seven PhotoDigger workflows, in UI order. Semantic cases, Italian
/// titles aligned to the legacy photodigger.py workflows.
enum Feature: String, CaseIterable, Identifiable {
    case importByDate
    case livePhoto
    case duplicates
    case copyAndMark
    case fixExifDate
    case selectedXMP
    case removeCopied

    var id: String { rawValue }

    var title: String {
        switch self {
        case .importByDate: "Importazione per data"
        case .livePhoto: "Separazione Live Photo"
        case .duplicates: "Ricerca duplicati"
        case .copyAndMark: "Copy/mark"
        case .fixExifDate: "Correzione data EXIF"
        case .selectedXMP: "Copia selezionati via XMP"
        case .removeCopied: "Rimuovi .copied"
        }
    }

    var systemImage: String {
        switch self {
        case .importByDate: "calendar"
        case .livePhoto: "photo.on.rectangle.angled"
        case .duplicates: "doc.on.doc"
        case .copyAndMark: "doc.badge.checkmark"
        case .fixExifDate: "stopwatch"
        case .selectedXMP: "externaldrive"
        case .removeCopied: "trash"
        }
    }
}

/// Sidebar destinations: the seven features, plus Log.
enum SidebarItem: Hashable, Identifiable, CaseIterable {
    case feature(Feature)
    case log

    static var allCases: [SidebarItem] { Feature.allCases.map(Self.feature) + [.log] }

    var id: String {
        switch self {
        case .feature(let feature): feature.rawValue
        case .log: "log"
        }
    }

    var title: String {
        switch self {
        case .feature(let feature): feature.title
        case .log: "Log"
        }
    }

    var systemImage: String {
        switch self {
        case .feature(let feature): feature.systemImage
        case .log: "list.bullet"
        }
    }
}

struct ContentView: View {
    @Environment(LogStore.self) private var logStore
    @Environment(FileAccessStore.self) private var fileAccessStore
    @State private var selection: SidebarItem? = .feature(.importByDate)

    var body: some View {
        NavigationSplitView {
            List(SidebarItem.allCases, selection: $selection) { item in
                Label(item.title, systemImage: item.systemImage)
            }
            .navigationTitle("PhotoDigger")
        } detail: {
            switch selection {
            case .feature(.importByDate):
                ImportByDateView()
            case .feature(.livePhoto):
                LivePhotoView()
            case .feature(.duplicates):
                DuplicatesView()
            case .feature(.copyAndMark):
                CopyAndMarkView()
            case .feature(.fixExifDate):
                FixExifDateView()
            case .feature(.selectedXMP):
                SelectedXMPView()
            case .feature(.removeCopied):
                RemoveCopiedView()
            case .log:
                LogView()
            case nil:
                ContentUnavailableView("Seleziona una voce", systemImage: "sidebar.left")
            }
        }
        .task {
            logStore.log("Avvio di PhotoDigger")
            fileAccessStore.restoreAll()
        }
    }
}

/// Shared presentation for every workflow: preview rows, explicit
/// confirmation, per-file result rows, and a visible log.
/// All mutation-safety decisions are made by `OperationRunner` in Core;
/// this view only renders state and reports the outcome.
struct OperationFlowView: View {
    let title: String
    let preview: OperationPreview
    let mutate: ([OperationPreviewItem]) async throws -> [FileResult]

    @Environment(LogStore.self) private var logStore
    @State private var runner: OperationRunner?
    @State private var runnerToken: String?
    @State private var outcome: OperationOutcome?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.title2)

            // Anteprima: what will change, before anything is allowed to.
            VStack(alignment: .leading, spacing: 4) {
                Text("Anteprima").font(.headline)
                if preview.items.isEmpty {
                    Text("Nessuna modifica da mostrare.").foregroundStyle(.secondary)
                } else {
                    ForEach(preview.items) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.action)
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
                            Text(item.path)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            // Conferma esplicita: the only way in is an accepted, matching,
            // unconsumed confirmation — enforced by the runner, not here.
            if outcome == nil {
                HStack {
                    Button("Conferma") { Task { await run() } }
                        .buttonStyle(.borderedProminent)
                    Button("Annulla") { Task { await cancel() } }
                        .buttonStyle(.bordered)
                }
            }

            // Risultati per file, when a run happened.
            if let results = outcome?.results {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Risultati").font(.headline)
                    ForEach(results) { result in
                        HStack(alignment: .top, spacing: 8) {
                            Text(icon(for: result.outcome))
                                .foregroundStyle(color(for: result.outcome))
                            VStack(alignment: .leading, spacing: 0) {
                                Text(result.item.path).lineLimit(1)
                                Text(detail(for: result.outcome))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } else if case let .rejected(reason) = outcome?.status {
                Text(rejectionText(reason))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            // Registro visibile: timestamped, non-sensitive lines.
            VStack(alignment: .leading, spacing: 4) {
                Text("Registro").font(.headline)
                ForEach(logStore.messages.suffix(8)) { message in
                    HStack(alignment: .top) {
                        Text(message.timestamp, style: .time)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text(message.message)
                    }
                    .font(.caption)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    /// The runner persists for the life of the flow so confirmations stay
    /// single-use; it is recreated if the preview changes. Called only from
    /// event handlers, so mutating state here is safe.
    private var activeRunner: OperationRunner {
        let token = preview.token.value
        if let runner, runnerToken == token {
            return runner
        }
        let fresh = OperationRunner(log: { logStore.log($0) }) { _, _, apply in
            try await apply { items in try await self.mutate(items) }
        }
        runner = fresh
        runnerToken = token
        return fresh
    }

    private func run() async {
        let r = activeRunner
        // The user's explicit acceptance of exactly this preview.
        let confirmation = r.issueConfirmation(for: preview).accepted()
        do {
            outcome = try await r.run(preview: preview, confirmation: confirmation)
        } catch {
            logStore.log("Errore durante l'esecuzione: \(error.localizedDescription)")
        }
    }

    private func cancel() async {
        do {
            // No confirmation provided: the runner refuses, with its own log line.
            outcome = try await activeRunner.run(preview: preview, confirmation: nil)
        } catch {
            logStore.log("Errore durante l'annullamento: \(error.localizedDescription)")
        }
    }

    private func icon(for outcome: FileOutcome) -> String {
        switch outcome {
        case .succeeded: "checkmark.circle.fill"
        case .failed: "xmark.circle.fill"
        case .skipped: "forward.circle.fill"
        }
    }

    private func color(for outcome: FileOutcome) -> Color {
        switch outcome {
        case .succeeded: .green
        case .failed: .red
        case .skipped: .orange
        }
    }

    private func detail(for outcome: FileOutcome) -> String {
        switch outcome {
        case .succeeded: "Completato"
        case .failed(let reason): "Fallito — \(reason)"
        case .skipped(let reason): "Saltato — \(reason)"
        }
    }

    private func rejectionText(_ reason: OperationStatus.RejectionReason) -> String {
        switch reason {
        case .missingConfirmation: "Operazione non eseguita: conferma mancante."
        case .cancelled: "Operazione annullata dall'utente."
        case .stalePreview: "Operazione rifiutata: l'anteprima è cambiata dopo la conferma."
        case .mismatchedToken: "Operazione rifiutata: conferma non valida per questa anteprima."
        case .reusedConfirmation: "Operazione rifiutata: la conferma è già stata usata."
        }
    }
}

// MARK: - Import-by-date workflow

/// "Import by date": recursive source scan, ExifTool date resolution with the
/// file-date fallback, preview of collision-safe copies into YYYY/MM, and
/// archival of the successfully processed sources only after confirmation.
struct ImportByDateView: View {
    @Environment(FileAccessStore.self) private var fileAccessStore
    @Environment(LogStore.self) private var logStore
    @Environment(ExifToolEngine.self) private var engine

    @State private var inputs: [MediaInput]?
    @State private var destination: URL?
    @State private var isScanning = false
    @State private var scanError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Importa per data").font(.title2)
            MediaScopeSelection(authorized: { runScan() })
            if isScanning {
                ProgressView("Analisi in corso…")
            }
            if let error = scanError {
                Text(error).foregroundStyle(.red)
            }
            if let inputs, let destination {
                // Plan and preview are pure derivations of the scan inputs:
                // the two can never disagree.
                let plan = MediaImportPlan.importPlan(inputs: inputs, destination: destination)
                let preview = OperationPreview(items: plan.map {
                    OperationPreviewItem(path: $0.previewPath, action: $0.stepDescription)
                })
                OperationFlowView(title: "Importa per data", preview: preview, mutate: { items in
                    try MediaImportExecutor(log: { logStore.log($0) }).execute(items: items, plan: plan)
                })
            } else if !isScanning, scanError == nil, scopesReady {
                Text("Seleziona le cartelle sorgente e destinazione, poi avvia l'analisi.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle("Importa per data")
        .task { fileAccessStore.restoreAll() }
    }

    private var scopesReady: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.status(for: .destinationDirectory) == .authorized
    }

    private func runScan() {
        guard let source = fileAccessStore.url(for: .sourceDirectory),
              let dest = fileAccessStore.url(for: .destinationDirectory) else {
            logStore.log("Analisi annullata: cartelle non autorizzate.")
            return
        }
        guard fileAccessStore.openAccessForOperation(slots: [.sourceDirectory, .destinationDirectory]) else {
            logStore.log("Analisi annullata: autorizzazioni non disponibili.")
            return
        }
        isScanning = true
        scanError = nil
        Task { [engine, logStore] in
            let scanner = MediaScanner(engine: engine, log: { logStore.log($0) })
            let found = await scanner.discoverMedia(in: source)
            self.isScanning = false
            guard !found.isEmpty else {
                self.scanError = "Nessun file multimediale trovato nella cartella sorgente."
                return
            }
            self.inputs = found
            self.destination = dest
        }
    }
}

// MARK: - Live Photo workflow

/// "Live Photo": the photo is never touched; the matching MOV (via ExifTool
/// ContentIdentifier, with an optional, explicitly visible basename fallback)
/// is previewed for a move into a `livephoto/` folder next to the photo.
struct LivePhotoView: View {
    @Environment(FileAccessStore.self) private var fileAccessStore
    @Environment(LogStore.self) private var logStore
    @Environment(ExifToolEngine.self) private var engine

    @State private var inputs: [MediaInput]?
    @State private var destination: URL?
    @State private var useBasenameFallback = false
    @State private var isScanning = false
    @State private var scanError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Live Photo").font(.title2)
            MediaScopeSelection(authorized: { runScan() })
            Toggle("Corrispondenza per nome file (usata solo senza ContentIdentifier)",
                   isOn: $useBasenameFallback)
                .font(.callout)
            if isScanning {
                ProgressView("Analisi in corso…")
            }
            if let error = scanError {
                Text(error).foregroundStyle(.red)
            }
            if let inputs, let destination {
                // The plan is a pure derivation of scan inputs plus the visible
                // fallback switch, so preview and mutation always agree.
                let plan = MediaImportPlan.livePhotoPlan(
                    inputs: inputs,
                    destination: destination,
                    useBasenameFallback: useBasenameFallback
                )
                let preview = OperationPreview(items: plan.map {
                    OperationPreviewItem(path: $0.previewPath, action: $0.stepDescription)
                })
                OperationFlowView(title: "Live Photo", preview: preview, mutate: { _ in
                    MediaImportExecutor(log: { logStore.log($0) }).execute(items: plan)
                })
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle("Live Photo")
        .task { fileAccessStore.restoreAll() }
    }

    private func runScan() {
        guard let source = fileAccessStore.url(for: .sourceDirectory),
              let dest = fileAccessStore.url(for: .destinationDirectory) else {
            logStore.log("Analisi annullata: cartelle non autorizzate.")
            return
        }
        guard fileAccessStore.openAccessForOperation(slots: [.sourceDirectory, .destinationDirectory]) else {
            logStore.log("Analisi annullata: autorizzazioni non disponibili.")
            return
        }
        isScanning = true
        scanError = nil
        Task { [engine, logStore] in
            let scanner = MediaScanner(engine: engine, log: { logStore.log($0) })
            let found = await scanner.discoverMedia(in: source)
            self.isScanning = false
            guard !found.isEmpty else {
                self.scanError = "Nessun file multimediale trovato nella cartella sorgente."
                return
            }
            self.inputs = found
            self.destination = dest
        }
    }
}

// MARK: - Copy/mark workflow

/// "Copy/mark": recursive scan of one authorized source, capture-date
/// resolution through the shared ExifTool client (with the script's
/// file-date fallback), then a preview of the collision-safe copies into
/// the authorized destination (photos become `YYYY-MM-DD_identifier.EXT`,
/// videos keep their original name) plus the terminal `.copied` mark that
/// is applied to each source only after all of its copies succeed. The
/// recopy toggle re-processes inputs already marked `.copied`, mirroring
/// the script's `--recopy`.
struct CopyAndMarkView: View {
    @Environment(FileAccessStore.self) private var fileAccessStore
    @Environment(LogStore.self) private var logStore
    @Environment(ExifToolEngine.self) private var engine

    @State private var scan: CopyMarkScanResult?
    @State private var destination: URL?
    @State private var recopy = false
    @State private var isScanning = false
    @State private var scanError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(Feature.copyAndMark.title).font(.title2)
            MediaScopeSelection(authorized: { runScan() })
            Toggle("Ricopia i file già marcati .copied", isOn: $recopy)
                .font(.callout)
            if isScanning {
                ProgressView("Analisi in corso…")
            }
            if let error = scanError {
                Text(error).foregroundStyle(.red)
            }
            if let scan, let destination, !scan.files.isEmpty {
                // The plan is a pure derivation of the scan plus the visible
                // recopy switch, so preview and mutation always agree.
                let copies = CopyMarkPlan.copyItems(scan: scan, destinations: [destination])
                let (marks, markCollisions) = CopyMarkPlan.markItems(scan: scan)
                if !markCollisions.isEmpty {
                    Text("Nomi già presenti, marcatura saltata: \(markCollisions.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                OperationFlowView(
                    title: "Copy/mark",
                    preview: OperationPreview(items: copies.map(\.previewItem) + marks.map(\.previewItem)),
                    mutate: { items in
                        try CopyMarkExecutor(log: { logStore.log($0) })
                            .execute(items: items, copies: copies, marks: marks)
                    }
                )
            } else if !isScanning, scanError == nil, scopesReady {
                Text("Seleziona le cartelle sorgente e destinazione, poi avvia l'analisi.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(Feature.copyAndMark.title)
        .task { fileAccessStore.restoreAll() }
    }

    private var scopesReady: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.status(for: .destinationDirectory) == .authorized
    }

    private func runScan() {
        guard let source = fileAccessStore.url(for: .sourceDirectory),
              let dest = fileAccessStore.url(for: .destinationDirectory) else {
            logStore.log("Analisi annullata: cartelle non autorizzate.")
            return
        }
        guard fileAccessStore.openAccessForOperation(slots: [.sourceDirectory, .destinationDirectory]) else {
            logStore.log("Analisi annullata: autorizzazioni non disponibili.")
            return
        }
        isScanning = true
        scanError = nil
        Task { [engine, logStore] in
            let scanner = CopyMarkScanner(dateResolver: engine, log: { logStore.log($0) })
            let found = await scanner.scan(root: source, recopy: recopy)
            self.isScanning = false
            guard !found.files.isEmpty else {
                self.scanError = recopy
                    ? "Nessun file (RAW/JPG/video o .copied) trovato nella cartella sorgente."
                    : "Nessun file (RAW/JPG/video) trovato nella cartella sorgente."
                return
            }
            self.scan = found
            self.destination = dest
        }
    }
}

// MARK: - Shared scope selection

/// Source/destination rows backed by the shared authorized store slots, so
/// both import workflows authorize through the same security-scoped path.
struct MediaScopeSelection: View {
    @Environment(FileAccessStore.self) private var fileAccessStore
    var authorized: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            scopeRow("Cartella sorgente", slot: .sourceDirectory)
            scopeRow("Cartella destinazione", slot: .destinationDirectory)
            if ready {
                Button("Analizza") { authorized() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var ready: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.status(for: .destinationDirectory) == .authorized
    }

    @ViewBuilder
    private func scopeRow(_ label: String, slot: FileAccessStore.Slot) -> some View {
        HStack {
            if let url = fileAccessStore.url(for: slot),
               fileAccessStore.status(for: slot) == .authorized {
                VStack(alignment: .leading) {
                    Text(label)
                    Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .truncationMode(.middle).help(url.path)
                }
            } else {
                Text(label)
            }
            Spacer()
            Button("Cambia") { fileAccessStore.select(slot) }
        }
    }
}

/// Duplicate cleanup: source selection with authorization status, a
/// read-only SHA-256 scan with per-group keeper choice, then the shared
/// preview → confirmation → per-file results → log flow. The confirmed
/// mutation only moves non-kept files into the sibling
/// `photo_cleanup_review/` folder; planning and preview never mutate.
struct DuplicatesView: View {
    @Environment(LogStore.self) private var logStore
    @Environment(FileAccessStore.self) private var fileAccessStore

    @State private var scan: DuplicateScanResult?
    @State private var scanning = false
    /// groupID → path of the file to keep; absent means "first file (path
    /// order)", the `photo_cleanup.py` default.
    @State private var keepers: [String: String] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(Feature.duplicates.title).font(.title2)

            sourceSection

            if scanning {
                ProgressView("Analisi in corso…")
            }

            if let scan, !scanning {
                scanSummary(scan)
                if !scan.skipped.isEmpty {
                    Text("\(scan.skipped.count) file ignorati per errori di lettura (vedi Registro).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                groupsSection(scan)
                flowSection(scan)
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(Feature.duplicates.title)
    }

    // Sorgente + stato di autorizzazione, via the shared security-scoped slot.
    @ViewBuilder
    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                if let url = fileAccessStore.url(for: .sourceDirectory),
                   fileAccessStore.status(for: .sourceDirectory) == .authorized {
                    VStack(alignment: .leading) {
                        Text("Cartella sorgente")
                        Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .truncationMode(.middle).help(url.path)
                    }
                } else {
                    Text("Cartella sorgente: \(authorizationText)")
                }
                Spacer()
                Button("Cambia") { fileAccessStore.select(.sourceDirectory) }
            }
            if ready, let url = fileAccessStore.url(for: .sourceDirectory) {
                Button("Analizza") { analyze(url) }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var ready: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.url(for: .sourceDirectory) != nil
    }

    private var authorizationText: String {
        switch fileAccessStore.status(for: .sourceDirectory) {
        case .missing: "nessuna cartella selezionata"
        case .stale: "cartella non più raggiungibile: risedila"
        case .unavailable: "autorizzazione non disponibile: risedi la cartella"
        case .authorized: "autorizzata"
        }
    }

    // Read-only discovery; the security scope brackets the whole scan.
    // The scan itself runs off the main actor so the progress view stays
    // responsive; only the @State updates and the scope close hop back.
    private func analyze(_ root: URL) {
        fileAccessStore.refresh(.sourceDirectory)
        guard fileAccessStore.openAccessForOperation(slots: [.sourceDirectory]) else {
            logStore.log("Ricerca duplicati annullata: cartella sorgente non autorizzata.")
            return
        }
        scanning = true
        keepers = [:]
        Task {
            let result = await DuplicateScanner(log: { logStore.log($0) })
                .scan(root: root)
            await MainActor.run {
                fileAccessStore.closeAccess(to: .sourceDirectory)
                self.scan = result
                self.scanning = false
            }
        }
    }

    @ViewBuilder
    private func scanSummary(_ scan: DuplicateScanResult) -> some View {
        let worth = scan.groupsWorthReviewing
        if worth.isEmpty {
            Label("Nessun duplicato trovato tra \(scan.files.count) file.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            Text("\(worth.count) gruppi, \(worth.flatMap(\.files).count - worth.count) copie extra da rivedere.")
                .foregroundStyle(.secondary)
        }
    }

    /// Per group: the identical copies, each row selectable as the keeper
    /// (default: first file in path order, the `photo_cleanup.py` default).
    /// Everything else in the group is what the preview will move.
    @ViewBuilder
    private func groupsSection(_ scan: DuplicateScanResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Gruppi di duplicati").font(.headline)
            ForEach(scan.groupsWorthReviewing) { group in
                VStack(alignment: .leading, spacing: 4) {
                    Text("Hash \(group.files[0].hashShort) · \(group.files.count) copie")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    ForEach(group.files) { file in
                        let isKeeper = keeperPath(for: group) == file.url.path
                        Button {
                            keepers[group.id] = file.url.path
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isKeeper ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isKeeper ? Color.green : Color.secondary)
                                Text(file.name).textSelection(.enabled)
                                Text(file.directory.path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1).truncationMode(.middle).help(file.directory.path)
                                Spacer()
                                if isKeeper {
                                    Text("Mantiene")
                                        .font(.caption)
                                        .foregroundStyle(.green)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    /// Resolves the group's keeper path: the user's choice, or the default
    /// (first file in path order).
    private func keeperPath(for group: DuplicateGroup) -> String {
        keepers[group.id] ?? group.files[0].url.path
    }

    /// Shared preview → confirmation → results → log flow. The preview is
    /// rebuilt from the current keeper choices; the runner refuses to
    /// mutate until a matching, unconsumed confirmation is accepted.
    @ViewBuilder
    private func flowSection(_ scan: DuplicateScanResult) -> some View {
        let root = fileAccessStore.url(for: .sourceDirectory)
        if let root, !scan.groupsWorthReviewing.isEmpty {
            let preview = OperationPreview(items: DuplicatePlan.movePlan(
                scan: scan, root: root, keepers: keepers
            ).map(OperationPreviewItem.init(from:)))
            OperationFlowView(
                title: "Conferma spostamenti",
                preview: preview,
                mutate: { items in
                    try DuplicateMoveExecutor(log: { logStore.log($0) })
                        .execute(items: items, plan: DuplicatePlan.movePlan(scan: scan, root: root, keepers: keepers))
                }
            )
        }
    }
}

extension OperationPreviewItem {
    init(from move: DuplicateMoveItem) {
        self.init(path: move.previewPath, action: "\(move.stepDescription) · \(move.note)")
    }
}

// MARK: - EXIF date correction workflow

/// EXIF date correction (`photodigger.py` `fixexifdate`): source selection
/// with authorization status, a signed seconds offset, and a read-only scan
/// that computes each file's corrected date and final `{date}_{CRC32}{ext}`
/// name. Then the shared preview → confirmation → per-file results → log
/// flow. The confirmed mutation runs per file in the script's order: backup
/// copy into `backup/`, ExifTool `DateTimeOriginal` write, rename. Planning
/// and preview never mutate.
struct FixExifDateView: View {
    @Environment(LogStore.self) private var logStore
    @Environment(FileAccessStore.self) private var fileAccessStore
    @Environment(ExifToolEngine.self) private var engine

    @State private var scan: FixExifDateScanResult?
    @State private var scanning = false
    @State private var offsetText = "0"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(Feature.fixExifDate.title).font(.title2)

            sourceSection

            if scanning {
                ProgressView("Analisi in corso…")
            }

            if let scan, !scanning {
                scanSummary(scan)
                flowSection(scan)
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(Feature.fixExifDate.title)
    }

    // Source + offset + authorization status via the shared security-scoped slot.
    @ViewBuilder
    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                if let url = fileAccessStore.url(for: .sourceDirectory),
                   fileAccessStore.status(for: .sourceDirectory) == .authorized {
                    VStack(alignment: .leading) {
                        Text("Cartella sorgente")
                        Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .truncationMode(.middle).help(url.path)
                    }
                } else {
                    Text("Cartella sorgente: \(authorizationText)")
                }
                Spacer()
                Button("Cambia") { fileAccessStore.select(.sourceDirectory) }
            }
            if ready {
                HStack {
                    TextField("Offset in secondi (es. -86400)", text: $offsetText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                    Button("Analizza") { analyze(fileAccessStore.url(for: .sourceDirectory)!) }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private var ready: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.url(for: .sourceDirectory) != nil
    }

    private var authorizationText: String {
        switch fileAccessStore.status(for: .sourceDirectory) {
        case .missing: "nessuna cartella selezionata"
        case .stale: "cartella non più raggiungibile: risedila"
        case .unavailable: "autorizzazione non disponibile: risedi la cartella"
        case .authorized: "autorizzata"
        }
    }

    private var offsetSeconds: Int {
        Int(offsetText.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    /// Read-only discovery; the security scope brackets the whole scan.
    /// The scan runs off the main actor; only the @State updates and the
    /// scope close hop back.
    private func analyze(_ root: URL) {
        fileAccessStore.refresh(.sourceDirectory)
        guard fileAccessStore.openAccessForOperation(slots: [.sourceDirectory]) else {
            logStore.log("Correzione data annullata: cartella sorgente non autorizzata.")
            return
        }
        scanning = true
        let offset = offsetSeconds
        Task { [engine, logStore] in
            let result = await FixExifDateScanner(dateReader: engine, log: { logStore.log($0) })
                .scan(root: root, offsetSeconds: offset)
            await MainActor.run {
                fileAccessStore.closeAccess(to: .sourceDirectory)
                self.scan = result
                self.scanning = false
            }
        }
    }

    @ViewBuilder
    private func scanSummary(_ scan: FixExifDateScanResult) -> some View {
        if scan.files.isEmpty {
            Label("Nessun file con DateTimeOriginal da correggere.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        } else {
            Text("\(scan.files.count) file da correggere (offset \(offsetSeconds) s).")
                .foregroundStyle(.secondary)
        }
        if !scan.skipped.isEmpty {
            Text("\(scan.skipped.count) file ignorati: nessuna data EXIF o non leggibili (vedi Registro).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// Shared preview → confirmation → results → log flow. The preview is
    /// rebuilt from the current scan; the runner refuses to mutate until a
    /// matching, unconsumed confirmation is accepted. Files rejected by the
    /// plan (backup o nome finale già presente) are reported, never silently
    /// skipped.
    @ViewBuilder
    private func flowSection(_ scan: FixExifDateScanResult) -> some View {
        let (steps, rejections) = FixExifDatePlan.steps(scan: scan)
        if rejections.isEmpty && steps.isEmpty {
            EmptyView()
        } else {
            Group {
                if !rejections.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(rejections.count) file esclusi dalla conferma:")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                        ForEach(rejections, id: \.self) { rejection in
                            Text(rejection).font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
                let preview = OperationPreview(items: steps.map(\.previewItem))
                OperationFlowView(
                    title: "Conferma correzione data EXIF",
                    preview: preview,
                    mutate: { items in
                        await FixExifDateExecutor(engine: engine, log: { logStore.log($0) })
                            .execute(items: items, steps: steps)
                    }
                )
            }
        }
    }
}

// MARK: - Selected XMP workflow

/// "Copia selezionati via XMP" (`get_selected.py`): recursive read-only scan
/// of the authorized source for JPEGs whose `XMP:Label` is exactly
/// "Select", each paired with the RAW the script expects two levels up with
/// the same stem. Preview: one collision-safe copy row per file — RAW into
/// `<destinazione>/selected/`, JPEG into `<destinazione>/photos/`.
/// Planning and preview never mutate.
struct SelectedXMPView: View {
    @Environment(FileAccessStore.self) private var fileAccessStore
    @Environment(LogStore.self) private var logStore
    @Environment(ExifToolEngine.self) private var engine

    @State private var scan: SelectedXMPScanResult?
    @State private var destination: URL?
    @State private var isScanning = false
    @State private var scanError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(Feature.selectedXMP.title).font(.title2)
            MediaScopeSelection(authorized: { runScan() })
            if isScanning {
                ProgressView("Analisi in corso…")
            }
            if let error = scanError {
                Text(error).foregroundStyle(.red)
            }
            if let scan, let destination, !scan.pairs.isEmpty {
                scanSummary(scan)
                flowSection(scan: scan, destination: destination)
            } else if !isScanning, scanError == nil, scopesReady {
                Text("Seleziona le cartelle sorgente e destinazione, poi avvia l'analisi.")
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(Feature.selectedXMP.title)
        .task { fileAccessStore.restoreAll() }
    }

    private var scopesReady: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.status(for: .destinationDirectory) == .authorized
    }

    /// Read-only discovery through the shared ExifTool client; the security
    /// scope brackets the whole scan. Only the @State updates hop back to
    /// the main actor.
    private func runScan() {
        guard let source = fileAccessStore.url(for: .sourceDirectory),
              let dest = fileAccessStore.url(for: .destinationDirectory) else {
            logStore.log("Analisi annullata: cartelle non autorizzate.")
            return
        }
        guard fileAccessStore.openAccessForOperation(slots: [.sourceDirectory, .destinationDirectory]) else {
            logStore.log("Analisi annullata: autorizzazioni non disponibili.")
            return
        }
        isScanning = true
        scanError = nil
        Task { [engine, logStore] in
            let scanner = SelectedXMPScanner(labelReader: engine, log: { logStore.log($0) })
            let found = await scanner.scan(root: source)
            self.isScanning = false
            guard !found.pairs.isEmpty else {
                self.scanError = "Nessun JPEG con XMP:Label = Select trovato nella cartella sorgente."
                return
            }
            self.scan = found
            self.destination = dest
        }
    }

    @ViewBuilder
    private func scanSummary(_ scan: SelectedXMPScanResult) -> some View {
        Text("\(scan.pairs.count) coppie selezionate (RAW + JPEG).").foregroundStyle(.secondary)
        if !scan.missingPartners.isEmpty {
            Text("RAW mancanti (esclusi): \(scan.missingPartners.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    /// Shared preview → confirmation → results → log flow. The plan is a
    /// pure derivation of the scan and the visible destination, so preview
    /// and mutation always agree; rows rejected for collision are reported,
    /// never silently skipped.
    @ViewBuilder
    private func flowSection(scan: SelectedXMPScanResult, destination: URL) -> some View {
        let (steps, rejections) = SelectedXMPPlan.steps(scan: scan, destinations: [destination])
        Group {
            if !rejections.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(rejections.count) copie escluse dalla conferma:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    ForEach(rejections, id: \.self) { rejection in
                        Text(rejection).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            let preview = OperationPreview(items: steps.map(\.previewItem))
            OperationFlowView(
                title: "Conferma copie dei selezionati",
                preview: preview,
                mutate: { items in
                    SelectedXMPExecutor(log: { logStore.log($0) })
                        .execute(items: items, steps: steps)
                }
            )
        }
    }
}

// MARK: - Remove .copied workflow

/// "Rimuovi .copied" (`remove_copied.sh`): direct read-only scan of the
/// authorized folder for regular files whose name ends in `.copied`, then
/// the shared preview → confirmation → per-file results → log flow. The
/// confirmed mutation removes exactly that final suffix per file; a target
/// name that already exists is rejected, never overwritten.
struct RemoveCopiedView: View {
    @Environment(LogStore.self) private var logStore
    @Environment(FileAccessStore.self) private var fileAccessStore

    @State private var scan: RemoveCopiedScanResult?
    @State private var scanning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(Feature.removeCopied.title).font(.title2)

            sourceSection

            if scanning {
                ProgressView("Analisi in corso…")
            }

            if let scan, !scanning, !scan.files.isEmpty {
                scanSummary(scan)
                flowSection(scan)
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(Feature.removeCopied.title)
    }

    // Cartella di lavoro + stato di autorizzazione, via the shared slot.
    @ViewBuilder
    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                if let url = fileAccessStore.url(for: .sourceDirectory),
                   fileAccessStore.status(for: .sourceDirectory) == .authorized {
                    VStack(alignment: .leading) {
                        Text("Cartella di lavoro")
                        Text(url.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            .truncationMode(.middle).help(url.path)
                    }
                } else {
                    Text("Cartella di lavoro: \(authorizationText)")
                }
                Spacer()
                Button("Cambia") { fileAccessStore.select(.sourceDirectory) }
            }
            if ready {
                Button("Analizza") { analyze() }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var ready: Bool {
        fileAccessStore.status(for: .sourceDirectory) == .authorized
            && fileAccessStore.url(for: .sourceDirectory) != nil
    }

    private var authorizationText: String {
        switch fileAccessStore.status(for: .sourceDirectory) {
        case .missing: "nessuna cartella selezionata"
        case .stale: "cartella non più raggiungibile: risedila"
        case .unavailable: "autorizzazione non disponibile: risedi la cartella"
        case .authorized: "autorizzata"
        }
    }

    /// Read-only discovery; the security scope brackets the scan.
    private func analyze() {
        fileAccessStore.refresh(.sourceDirectory)
        guard let root = fileAccessStore.url(for: .sourceDirectory),
              fileAccessStore.openAccessForOperation(slots: [.sourceDirectory]) else {
            logStore.log("Rimozione .copied annullata: cartella non autorizzata.")
            return
        }
        scanning = true
        Task { [logStore] in
            let result = RemoveCopiedScanner(log: { logStore.log($0) }).scan(folder: root)
            await MainActor.run {
                fileAccessStore.closeAccess(to: .sourceDirectory)
                self.scan = result
                self.scanning = false
            }
        }
    }

    @ViewBuilder
    private func scanSummary(_ scan: RemoveCopiedScanResult) -> some View {
        Text("\(scan.files.count) file da rinominare.").foregroundStyle(.secondary)
        if !scan.collisions.isEmpty {
            Text("Nomi già presenti (esclusi): \(scan.collisions.joined(separator: ", "))")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    /// Shared preview → confirmation → results → log flow. The plan is a
    /// pure derivation of the scan; the runner refuses to mutate until a
    /// matching, unconsumed confirmation is accepted.
    @ViewBuilder
    private func flowSection(_ scan: RemoveCopiedScanResult) -> some View {
        let (steps, rejections) = RemoveCopiedPlan.steps(scan: scan)
        Group {
            if !rejections.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(rejections.count) rinomine escluse dalla conferma:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    ForEach(rejections, id: \.self) { rejection in
                        Text(rejection).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            let preview = OperationPreview(items: steps.map(\.previewItem))
            OperationFlowView(
                title: "Conferma rinomine",
                preview: preview,
                mutate: { items in
                    RemoveCopiedExecutor(log: { logStore.log($0) })
                        .execute(items: items, steps: steps)
                }
            )
        }
    }
}

/// Visible log destination: everything written to the LogStore shows here.
struct LogView: View {
    @Environment(LogStore.self) private var logStore

    var body: some View {
        Group {
            if logStore.messages.isEmpty {
                ContentUnavailableView("Nessun messaggio", systemImage: "list.bullet")
            } else {
                List(logStore.messages) { message in
                    HStack(alignment: .top) {
                        Text(message.timestamp, style: .time)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text(message.message)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("Log")
    }
}

/// App settings. "Motore metadata" drives the ExifTool engine: bundled
/// (default) or a user-selected external executable, with live -ver status.
struct SettingsView: View {
    @Environment(FileAccessStore.self) private var fileAccessStore
    @Environment(ExifToolEngine.self) private var engine

    var body: some View {
        Form {
            Section {
                LabeledContent("Versione") {
                    Text("PhotoDigger 0.1.0")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Motore metadata") { motore }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, minHeight: 340)
        .task {
            fileAccessStore.restoreAll()
            await engine.refreshStatus()
        }
    }

    @ViewBuilder
    private var motore: some View {
        Picker("Motore", selection: modeBinding) {
            Text("Incluso nell'app").tag(ExifToolMode.bundled)
            Text("Esecutibile esterno").tag(ExifToolMode.external)
        }
        .pickerStyle(.radioGroup)
        statusRow
        if engine.mode == .external { externalControls }
    }

    private var modeBinding: Binding<ExifToolMode> {
        Binding {
            engine.mode
        } set: { newValue in
            engine.mode = newValue
            Task { await engine.refreshStatus() }
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        if let status = engine.status {
            switch status {
            case .active(let path, let version):
                LabeledContent("Stato") {
                    Label("In uso · \(version)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                LabeledContent("Esecutibile") {
                    Text(path.path)
                        .font(.caption)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(path.path)
                }
            case .unavailable(let reason):
                LabeledContent("Stato") {
                    Label(reason.message, systemImage: "xmark.circle")
                        .foregroundStyle(.red)
                }
            }
        } else {
            LabeledContent("Stato") {
                Text("In verifica…")
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var externalControls: some View {
        Button("Seleziona esecutibile…") {
            let selected = fileAccessStore.select(.exiftoolExecutable)
            guard selected else { return }
            engine.refresh()
            Task { await engine.refreshStatus() }
        }
        if case let .external(url) = engine.resolution {
            LabeledContent("Selezione attuale") {
                Text(url.lastPathComponent)
                    .font(.caption)
                    .textSelection(.enabled)
                    .help(url.path)
            }
        }
        Button("Ripristina motore incluso") {
            fileAccessStore.clear(.exiftoolExecutable)
            engine.mode = .bundled
            Task { await engine.refreshStatus() }
        }
    }
}
