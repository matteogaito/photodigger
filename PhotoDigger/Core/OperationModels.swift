import Foundation
import CryptoKit

/// One planned change inside an operation preview.
/// Pure data on purpose: building a preview must never touch the filesystem.
struct OperationPreviewItem: Identifiable, Equatable, Hashable, Sendable {
    /// Target of the planned change (e.g. a file path). Shown in the preview rows.
    let path: String
    /// Human-readable description of the change. Never file content, never secrets.
    let action: String

    var id: String { "\(action)|\(path)" }
}

/// Stable identity of a preview: one hash over every item, in order.
/// Any change to the items — added, removed, reordered, renamed — produces a
/// different token, which invalidates confirmations bound to the old preview.
struct OperationToken: Equatable, Hashable, Sendable {
    let value: String

    init(items: [OperationPreviewItem]) {
        var digest = SHA256()
        // Length-prefix each item so the encoding is injective: two different
        // item lists can never collide into the same token.
        for item in items {
            let entry = Data("\(item.action)\u{0}\(item.path)".utf8)
            withUnsafeBytes(of: entry.count.bigEndian) { digest.update(data: Data($0)) }
            digest.update(data: entry)
        }
        value = digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// The user's explicit decision about a specific preview.
/// `confirmed` is `false` until the user accepts; the UI produces a new
/// confirmation with `confirmed: true` bound to the same token.
struct OperationConfirmation: Equatable, Sendable {
    let token: OperationToken
    let confirmed: Bool

    init(token: OperationToken, confirmed: Bool) {
        self.token = token
        self.confirmed = confirmed
    }

    /// The same decision for the same preview, but accepted.
    func accepted() -> OperationConfirmation {
        OperationConfirmation(token: token, confirmed: true)
    }
}

/// What happened to one file after a confirmed run.
enum FileOutcome: Equatable, Hashable, Sendable {
    case succeeded
    case failed(reason: String)
    case skipped(reason: String)
}

/// Per-file result: which file, and its outcome. Kept for display and logging.
struct FileResult: Identifiable, Equatable, Hashable, Sendable {
    let item: OperationPreviewItem
    let outcome: FileOutcome

    var id: String { item.id }
}

enum OperationStatus: Equatable, Sendable {
    case completed
    case rejected(RejectionReason)

    enum RejectionReason: Equatable, Sendable {
        /// No confirmation was provided.
        case missingConfirmation
        /// The user saw the preview but did not accept it.
        case cancelled
        /// The confirmation is bound to a preview that is no longer the one running.
        case stalePreview
        /// The confirmation token does not match this preview at all.
        case mismatchedToken
        /// This confirmation was already used for a run.
        case reusedConfirmation
    }
}

/// The result of an operation run: per-file outcomes when it ran, the
/// rejection reason otherwise.
struct OperationOutcome: Equatable, Sendable {
    let status: OperationStatus
    let results: [FileResult]?

    init(status: OperationStatus, results: [FileResult]? = nil) {
        self.status = status
        self.results = results
    }
}

/// The single shared execution-safety path every workflow goes through.
///
/// `run(preview:confirmation:)` validates the confirmation and only then
/// calls the mutation closure — which is the only place anything on disk may
/// change. Missing, cancelled, stale, mismatched, and reused confirmations
/// are rejected *before* the closure is called, each with its own log line.
/// A valid confirmation is consumed at most once, per runner.
final class OperationRunner {
    private let log: (String) -> Void
    private let executeOperation: (
        _ confirmation: OperationConfirmation,
        _ preview: OperationPreview,
        _ mutate: (@escaping ([OperationPreviewItem]) async throws -> [FileResult]) async throws -> [FileResult]
    ) async throws -> [FileResult]

    private var consumedTokens: Set<String> = []
    private var issuedTokens: Set<String> = []

    init(
        log: @escaping (String) -> Void,
        execute: @escaping (
            _ confirmation: OperationConfirmation,
            _ preview: OperationPreview,
            _ mutate: (@escaping ([OperationPreviewItem]) async throws -> [FileResult]) async throws -> [FileResult]
        ) async throws -> [FileResult]
    ) {
        self.log = log
        self.executeOperation = execute
    }

    /// Bind a not-yet-confirmed confirmation to this exact preview. The
    /// returned confirmation must be accepted (`accepted()`) by the user
    /// before it can run; if the preview changes, the token becomes stale.
    @discardableResult
    func issueConfirmation(for preview: OperationPreview) -> OperationConfirmation {
        let confirmation = OperationConfirmation(token: preview.token, confirmed: false)
        issuedTokens.insert(confirmation.token.value)
        return confirmation
    }

    @discardableResult
    func run(preview: OperationPreview, confirmation: OperationConfirmation?) async throws -> OperationOutcome {
        guard let confirmation else {
            log("Operazione rifiutata: conferma mancante.")
            return OperationOutcome(status: .rejected(.missingConfirmation))
        }
        guard confirmation.confirmed else {
            log("Operazione rifiutata: annullata dall'utente.")
            return OperationOutcome(status: .rejected(.cancelled))
        }
        let token = preview.token
        guard confirmation.token == token else {
            // A token we issued but that no longer matches the preview means
            // the preview changed after confirmation (stale); any other
            // token is bound to a different preview (mismatch).
            let reason: OperationStatus.RejectionReason = issuedTokens.contains(confirmation.token.value)
                ? .stalePreview
                : .mismatchedToken
            log(reason == .stalePreview
                ? "Operazione rifiutata: anteprima modificata dopo la conferma."
                : "Operazione rifiutata: conferma non valida per questa anteprima.")
            return OperationOutcome(status: .rejected(reason))
        }
        guard !consumedTokens.contains(token.value) else {
            log("Operazione rifiutata: la conferma è già stata usata.")
            return OperationOutcome(status: .rejected(.reusedConfirmation))
        }
        consumedTokens.insert(token.value)

        do {
            // `mutate` is the gate into the mutation closure: the handler may
            // invoke it only after every guard above has passed, handing it
            // the closure that performs the actual mutation.
            let results = try await executeOperation(confirmation, preview) { closure in
                try await closure(preview.items)
            }
            log("Operazione completata: \(results.count) file elaborati.")
            return OperationOutcome(status: .completed, results: results)
        } catch {
            log("Operazione interrotta da un errore irreversibile: \(error.localizedDescription)")
            throw error
        }
    }
}

/// An explicit preview of the changes an operation will make.
/// Stable identity: `token`. Building one is read-only by contract;
/// editing `items` invalidates every confirmation bound to the old token.
struct OperationPreview: Equatable, Sendable {
    var items: [OperationPreviewItem]

    init(items: [OperationPreviewItem]) {
        self.items = items
    }

    var token: OperationToken {
        OperationToken(items: items)
    }
}

/// One timestamped log message. Text is non-sensitive on purpose: paths and
/// counts, never file content or credentials.
struct LogMessage: Identifiable, Equatable, Sendable {
    let id = UUID()
    let timestamp: Date
    let message: String

    init(message: String, timestamp: Date = Date()) {
        self.timestamp = timestamp
        self.message = message
    }
}
