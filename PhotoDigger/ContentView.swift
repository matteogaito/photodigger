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

/// Concise non-operational placeholder for one workflow. The real
/// destination content lands in later tasks.
struct FeaturePlaceholder: View {
    @Environment(LogStore.self) private var logStore
    let feature: Feature

    var body: some View {
        VStack(spacing: 12) {
            Label(feature.title, systemImage: feature.systemImage)
                .font(.title2)
            Text("Funzionalità in costruzione.")
                .foregroundStyle(.secondary)
            Button("Prova") { logStore.log("«\(feature.title)» non è ancora operativo") }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .navigationTitle(feature.title)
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

struct SettingsView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Impostazioni").font(.title2)
            Text("PhotoDigger 0.1.0")
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
