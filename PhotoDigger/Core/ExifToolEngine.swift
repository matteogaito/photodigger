import Foundation
import Observation

/// The ExifTool engine: resolves which executable to run (user-selected
/// external file, bundled payload) and executes it through an injectable
/// process runner so tests never need a real ExifTool.

/// Persisted user choice. `.bundled` is the default.
enum ExifToolMode: String, Codable, Sendable {
    case bundled
    case external
}

/// Injectable process execution. The default implementation wraps Foundation's
/// `Process`; tests inject a stub to assert which binary and arguments run.
protocol ExifToolProcessRunning: Sendable {
    func run(_ executable: URL, arguments: [String], timeout: TimeInterval) async throws -> ExifToolProcessResult
}

struct ExifToolProcessResult: Equatable, Sendable {
    let stdout: String
    let stderr: String
    let exitStatus: Int32
}

/// A process could not be started or did not finish in time.
struct ExifToolLaunchFailure: Error, Equatable, Sendable {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// Why no usable engine exists. Messages are user-facing (Italian).
enum ExifToolUnavailableReason: Equatable, Sendable {
    case bundledPayloadMissing
    case noExternalSelection
    case validationFailed

    var message: String {
        switch self {
        case .bundledPayloadMissing: "Payload bundled non disponibile"
        case .noExternalSelection: "Nessun esecutivo esterno selezionato"
        case .validationFailed: "Validazione fallita"
        }
    }
}

/// Errors surfaced by the metadata query API.
enum ExifToolError: Error, Equatable, Sendable {
    /// No usable engine: no bundled payload and no valid external selection.
    case unavailable(ExifToolUnavailableReason)
    /// The selected/bundled binary failed to launch or timed out.
    case launchFailure(String)
}

/// Where (and why) ExifTool currently resolves.
enum ExifToolResolution: Equatable, Sendable {
    case bundled(URL)
    case external(URL)
    case unavailable(ExifToolUnavailableReason)

    var url: URL? {
        switch self {
        case .bundled(let u), .external(let u): u
        case .unavailable: nil
        }
    }

    var unavailableReason: ExifToolUnavailableReason? {
        if case .unavailable(let reason) = self { return reason }
        return nil
    }
}

/// Status shown in Settings: the active executable, its `-ver` version, or
/// why it is unavailable.
enum ExifToolStatus: Equatable, Sendable {
    case active(path: URL, version: String)
    case unavailable(ExifToolUnavailableReason)

    var version: String? {
        if case .active(_, let version) = self { return version }
        return nil
    }
}

/// Resolves the ExifTool executable according to the persisted mode.
///
/// Precedence:
/// 1. `.external` (when the user selected one and the selection still resolves
///    through the file-access layer) — the user's explicit choice wins.
/// 2. `.bundled` — the complete executable payload from app resources,
///    verified before use.
/// 3. `.unavailable` — with a reason suitable for display.
///
/// System/PATH lookup is deliberately absent: end users must never depend on
/// installing anything.
@MainActor
final class ExifToolLocator: @unchecked Sendable {
    nonisolated static let modeDefaultsKey = "exiftool.mode"

    private let userDefaults: UserDefaults
    private let accessStore: FileAccessStore
    private let processRunner: any ExifToolProcessRunning
    private let fileManager: FileManager
    private let timeout: TimeInterval
    private let bundledProvider: @Sendable () -> URL?

    init(
        userDefaults: UserDefaults,
        accessStore: FileAccessStore,
        processRunner: any ExifToolProcessRunning,
        bundledProvider: (@Sendable () -> URL?)? = nil,
        fileManager: FileManager = .default,
        timeout: TimeInterval = 10
    ) {
        self.userDefaults = userDefaults
        self.accessStore = accessStore
        self.processRunner = processRunner
        self.bundledProvider = bundledProvider ?? {
            Bundle.main.url(forResource: "exiftool", withExtension: nil, subdirectory: "bin")
        }
        self.fileManager = fileManager
        self.timeout = timeout
    }

    /// The persisted mode. Setting it stores the choice immediately.
    var mode: ExifToolMode {
        get {
            guard let raw = userDefaults.string(forKey: Self.modeDefaultsKey),
                  let mode = ExifToolMode(rawValue: raw) else { return .bundled }
            return mode
        }
        set { userDefaults.set(newValue.rawValue, forKey: Self.modeDefaultsKey) }
    }

    /// The bundled payload location, or nil when the app has none.
    var bundledURL: URL? {
        guard let url = bundledProvider(),
              fileManager.isExecutableFile(atPath: url.path) else { return nil }
        return url
    }

    /// The user-selected executable, when the access slot is authorized.
    var externalURL: URL? {
        guard accessStore.status(for: .exiftoolExecutable) == .authorized,
              let url = accessStore.url(for: .exiftoolExecutable) else { return nil }
        return url
    }

    func resolve() -> ExifToolResolution {
        switch mode {
        case .external:
            if let url = externalURL { return .external(url) }
            if let url = bundledURL { return .bundled(url) }
            return .unavailable(.noExternalSelection)
        case .bundled:
            if let url = bundledURL { return .bundled(url) }
            return .unavailable(.bundledPayloadMissing)
        }
    }

    /// Active status: resolved executable that answered `-ver` with a
    /// parseable version; unavailable otherwise.
    func status() async -> ExifToolStatus {
        let resolution = resolve()
        guard let url = resolution.url else {
            return .unavailable(resolution.unavailableReason ?? .validationFailed)
        }
        do {
            let version = try await checkVersion(at: url)
            return .active(path: url, version: version)
        } catch {
            return .unavailable(.validationFailed)
        }
    }

    /// Runs `-ver` against `url` and returns the parsed version.
    /// Throws `ExifToolLaunchFailure` when the process cannot run and
    /// `ExifToolError.unavailable(.validationFailed)` otherwise.
    func checkVersion(at url: URL) async throws -> String {
        let result = try await processRunner.run(url, arguments: ["-ver"], timeout: timeout)
        guard result.exitStatus == 0, let version = Self.parseVersion(from: result.stdout) else {
            throw ExifToolError.unavailable(.validationFailed)
        }
        return version
    }

    /// First non-empty line of `-ver` output is the version (exiftool prints
    /// "12.60" first, then a long credit block).
    static func parseVersion(from stdout: String) -> String? {
        stdout
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty })
    }
}

/// Observable engine used by the Settings UI: resolution, live status
/// (version from `-ver`) and the metadata query API.
@MainActor
@Observable
final class ExifToolEngine {
    private(set) var resolution: ExifToolResolution
    private(set) var status: ExifToolStatus?

    private let locator: ExifToolLocator
    private let log: (String) -> Void
    /// A resolved executable that already passed validation with this engine
    /// instance; re-validating on every query would fork a process for
    /// nothing.
    private var validatedURL: URL?

    init(
        userDefaults: UserDefaults = .standard,
        accessStore: FileAccessStore,
        processRunner: (any ExifToolProcessRunning)? = nil,
        mode: ExifToolMode? = nil,
        bundledProvider: (@Sendable () -> URL?)? = nil,
        log: @escaping @MainActor (String) -> Void = { print($0) }
    ) {
        self.log = log
        let locator = ExifToolLocator(
            userDefaults: userDefaults,
            accessStore: accessStore,
            processRunner: processRunner ?? ProcessExifToolRunner(),
            bundledProvider: bundledProvider
        )
        if let mode { locator.mode = mode }
        self.locator = locator
        self.resolution = locator.resolve()
    }

    /// Persisted mode; changing it re-resolves immediately.
    var mode: ExifToolMode {
        get { locator.mode }
        set {
            locator.mode = newValue
            resolution = locator.resolve()
            validatedURL = nil
            status = nil
        }
    }

    /// Re-resolves (e.g. after the user picked/cleared an external file).
    func refresh() {
        resolution = locator.resolve()
        validatedURL = nil
        status = nil
    }

    /// Runs `-ver` and caches the result for the Settings view.
    func refreshStatus() async {
        status = await locator.status()
    }

    /// Metadata query API: validates the engine once per resolved executable,
    /// then runs the given arguments verbatim against it.
    func run(arguments: [String]) async throws -> ExifToolProcessResult {
        let resolution = self.resolution
        guard let url = resolution.url else {
            let reason = resolution.unavailableReason ?? .validationFailed
            log("ExifTool non disponibile: \(reason.message)")
            throw ExifToolError.unavailable(reason)
        }
        if validatedURL != url {
            do {
                _ = try await locator.checkVersion(at: url)
                validatedURL = url
            } catch let error as ExifToolError {
                log("ExifTool non utilizzabile (\(url.path)): \(error)")
                throw error
            } catch let error as ExifToolLaunchFailure {
                log("Impossibile avviare ExifTool (\(url.path)): \(error.reason)")
                throw ExifToolError.launchFailure(error.reason)
            }
        }
        do {
            return try await locator.checkArguments(url: url, arguments: arguments)
        } catch let error as ExifToolLaunchFailure {
            throw ExifToolError.launchFailure(error.reason)
        }
    }
}

extension ExifToolLocator {
    /// Runs `arguments` verbatim against `url` (no validation here).
    func checkArguments(url: URL, arguments: [String]) async throws -> ExifToolProcessResult {
        try await processRunner.run(url, arguments: arguments, timeout: 60)
    }
}

/// Foundation `Process` runner: spawns the executable, captures stdout and
/// stderr concurrently (avoids pipe deadlocks), enforces the timeout and
/// surfaces launch failures with a reason.
final class ProcessExifToolRunner: ExifToolProcessRunning, @unchecked Sendable {
    func run(_ executable: URL, arguments: [String], timeout: TimeInterval) async throws -> ExifToolProcessResult {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        do {
            try process.run()
        } catch {
            throw ExifToolLaunchFailure("Impossibile avviare l'esecutibile: \(error.localizedDescription)")
        }

        // ponytail: per-query timeout, no retries; fine for per-file -json.
        // A dedicated thread enforces the deadline and reaps the process
        // outside the async context: SIGINT, then SIGTERM, then SIGKILL.
        // A wedged child can therefore never hang the call — at worst
        // SIGKILL lands and waitUntilExit() returns. The pipes EOF when the
        // child dies, so readPipes always returns after the kill.
        let signaled = DeadlineSignaler()
        let limiterDone = DispatchSemaphore(value: 0)
        let limiter = Thread {
            let deadline = Date().addingTimeInterval(max(timeout, 0.1))
            while process.isRunning && Date() < deadline { usleep(20_000) }
            if process.isRunning {
                signaled.mark()
                process.interrupt()
                // Escalate SIGINT -> SIGTERM -> SIGKILL, polling (not fixed
                // sleeps) so a child that dies on the first signal costs us
                // one poll period, not a fixed grace window.
                var next = Date().addingTimeInterval(0.3)
                while process.isRunning && Date() < next { usleep(20_000) }
                if process.isRunning { process.terminate() }
                next = Date().addingTimeInterval(0.3)
                while process.isRunning && Date() < next { usleep(20_000) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            }
            process.waitUntilExit()
            limiterDone.signal()
        }
        limiter.start()
        let (out, err) = await ProcessExifToolRunner.readPipes(
            stdout: stdoutPipe.fileHandleForReading,
            stderr: stderrPipe.fileHandleForReading
        )
        limiterDone.wait()
        if signaled.hit {
            throw ExifToolLaunchFailure("Timeout: l'esecuzione di ExifTool non è completata in \(Int(timeout))s")
        }
        return ExifToolProcessResult(
            stdout: String(decoding: out, as: UTF8.self),
            stderr: String(decoding: err, as: UTF8.self),
            exitStatus: process.terminationStatus
        )
    }

    /// Reads both pipes concurrently until EOF (readabilityHandler fires on
    /// every chunk; empty data signals EOF).
    private static func readPipes(stdout: FileHandle,
                                  stderr: FileHandle) async -> (Data, Data) {
        struct Labeled: Sendable { let which: Int; let data: Data }
        let collected: [Int: Data] = await withTaskGroup(of: Labeled.self) { group in
            group.addTask { Labeled(which: 0, data: await Self.readToEnd(stdout)) }
            group.addTask { Labeled(which: 1, data: await Self.readToEnd(stderr)) }
            var results: [Int: Data] = [:]
            for await item in group { results[item.which] = item.data }
            return results
        }
        return (collected[0] ?? Data(), collected[1] ?? Data())
    }

    /// Accumulates chunks until EOF (empty read).
    /// The SDK's readabilityHandler hands back the FileHandle; the standard
    /// pattern is to drain it with `availableData` (blocks until data or EOF,
    /// but only on the readability queue, so it is safe).
    private static func readToEnd(_ handle: FileHandle) async -> Data {
        let box = DataBox()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Data, Never>) in
            handle.readabilityHandler = { h in
                let data = h.availableData
                if data.isEmpty {
                    h.readabilityHandler = nil
                    continuation.resume(returning: box.value)
                } else {
                    box.append(data)
                }
            }
        }
    }
}

/// Thread-safe flag set by the timeout limiter when it had to signal a
/// child that outlived its deadline (distinguishes timeout from a plain
/// non-zero exit).
private final class DeadlineSignaler: @unchecked Sendable {
    private let lock = NSLock()
    private var _hit = false

    var hit: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _hit
    }

    func mark() {
        lock.lock()
        _hit = true
        lock.unlock()
    }
}

/// Thread-safe growing Data buffer for the pipe-reading handler.
private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ chunk: Data) {
        lock.lock()
        data.append(chunk)
        lock.unlock()
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}
