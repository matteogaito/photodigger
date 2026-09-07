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
    @State private var logStore = LogStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(logStore)
        }
        Settings {
            SettingsView()
                .environment(logStore)
        }
    }
}
