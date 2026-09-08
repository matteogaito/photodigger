import Foundation
import SwiftUI

// LogMessage lives in Core/OperationModels.swift: the shared safety path and
// the app log share one timestamped, non-sensitive message type.

@MainActor
@Observable
final class LogStore {
    private(set) var messages: [LogMessage] = []

    func log(_ message: String) {
        messages.append(LogMessage(message: message))
    }
}

@main
struct PhotoDiggerApp: App {
    @State private var logStore: LogStore
    @State private var fileAccessStore: FileAccessStore
    @State private var exifToolEngine: ExifToolEngine

    init() {
        let log = LogStore()
        _logStore = State(initialValue: log)
        // Authorization failures reach the shared log instead of vanishing.
        let fileAccessStore = FileAccessStore(log: { log.log($0) })
        _fileAccessStore = State(initialValue: fileAccessStore)
        _exifToolEngine = State(initialValue: ExifToolEngine(
            accessStore: fileAccessStore,
            log: { log.log($0) }
        ))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(logStore)
                .environment(fileAccessStore)
                .environment(exifToolEngine)
        }
        Settings {
            SettingsView()
                .environment(logStore)
                .environment(fileAccessStore)
                .environment(exifToolEngine)
        }
    }
}
