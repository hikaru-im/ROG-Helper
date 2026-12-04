import Foundation

enum ShortcutFeedbackTone: Equatable, Sendable {
    case success
    case info
    case failure
}

/// A short-lived action result for the floating on-screen feedback window.
/// The ID lets the UI distinguish a new action from ordinary model refreshes.
struct ShortcutFeedback: Equatable, Sendable {
    let id: UUID
    let title: String
    let detail: String?
    let symbolName: String
    let tone: ShortcutFeedbackTone
    let progress: Double?

    init(
        title: String,
        detail: String? = nil,
        symbolName: String,
        tone: ShortcutFeedbackTone = .success,
        progress: Double? = nil
    ) {
        self.id = UUID()
        self.title = title
        self.detail = detail
        self.symbolName = symbolName
        self.tone = tone
        self.progress = progress.map { min(max($0, 0), 1) }
    }
}
