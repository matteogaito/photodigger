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
            case .feature(let feature):
                FeaturePlaceholder(feature: feature)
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
    let mutate: ([OperationPreviewItem]) throws -> [FileResult]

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
                    Button("Conferma") { run() }
                        .buttonStyle(.borderedProminent)
                    Button("Annulla") { cancel() }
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
            try apply { items in try self.mutate(items) }
        }
        runner = fresh
        runnerToken = token
        return fresh
    }

    private func run() {
        let r = activeRunner
        // The user's explicit acceptance of exactly this preview.
        let confirmation = r.issueConfirmation(for: preview).accepted()
        do {
            outcome = try r.run(preview: preview, confirmation: confirmation)
        } catch {
            logStore.log("Errore durante l'esecuzione: \(error.localizedDescription)")
        }
    }

    private func cancel() {
        do {
            // No confirmation provided: the runner refuses, with its own log line.
            outcome = try activeRunner.run(preview: preview, confirmation: nil)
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

/// Concise shared skeleton for one workflow: the same preview → confirmation
/// → per-file results → log flow every workflow will use. The demo preview
/// and mutation prove the flow without touching the filesystem; each real
/// workflow replaces them with its own preview and pre-authorized mutation.
struct FeaturePlaceholder: View {
    let feature: Feature

    var body: some View {
        let preview = OperationPreview(items: [
            OperationPreviewItem(path: "(demo) Folder A/immagine 001.jpg", action: feature.title),
            OperationPreviewItem(path: "(demo) Folder B/immagine 002.jpg", action: feature.title),
        ])
        return OperationFlowView(
            title: feature.title,
            preview: preview,
            mutate: { items in try DemoMutator.run(items: items) }
        )
        .navigationTitle(feature.title)
    }
}

/// Demo mutation for the shared skeleton: no filesystem access, mixed
/// per-file outcomes so the result rows show all three states.
enum DemoMutator {
    static func run(items: [OperationPreviewItem]) throws -> [FileResult] {
        items.enumerated().map { index, item in
            FileResult(item: item, outcome: index.isMultiple(of: 2) ? .succeeded : .skipped(reason: "già presente"))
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
