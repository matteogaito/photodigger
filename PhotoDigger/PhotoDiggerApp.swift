import Foundation
import SwiftUI

struct LogMessage: Identifiable {
    let id = UUID()
    let timestamp = Date()
    let message: String
}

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

    init() {
        let log = LogStore()
        _logStore = State(initialValue: log)
        // Authorization failures reach the shared log instead of vanishing.
        _fileAccessStore = State(initialValue: FileAccessStore(log: { log.log($0) }))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(logStore)
                .environment(fileAccessStore)
        }
        Settings {
            SettingsView()
                .environment(logStore)
                .environment(fileAccessStore)
        }
    }
}
