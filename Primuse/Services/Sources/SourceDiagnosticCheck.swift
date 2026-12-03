import Foundation

enum SourceDiagnosticStatus: Sendable {
    case running
    case skipped
    case passed
    case warning
    case failed
}

struct SourceDiagnosticCheck: Identifiable, Sendable {
    let id: UUID
    let status: SourceDiagnosticStatus
    let title: String
    let message: String
    let suggestion: String

    init(id: UUID = UUID(), status: SourceDiagnosticStatus, title: String, message: String, suggestion: String = "") {
        self.id = id
        self.status = status
        self.title = title
        self.message = message
        self.suggestion = suggestion
    }
}

struct SourceDiagnosticProgress: Sendable {
    var checks: [SourceDiagnosticCheck] = []
    var totalChecks: Int = 0

    var completedChecks: Int { checks.filter { $0.status != .running }.count }
}

struct SourceDiagnosticConnectionResult: Sendable {
    let title: String
    let isAvailable: Bool
}
