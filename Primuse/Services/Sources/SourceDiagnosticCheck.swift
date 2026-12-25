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
    /// 没通过时底层的错误；配置不对这类没有。
    let error: (any Error)?
    /// 这一项是试列选中的文件夹（前面已经连上、登录过了）。
    let isFolderListing: Bool

    init(
        id: UUID = UUID(), status: SourceDiagnosticStatus, title: String, message: String, suggestion: String = "",
        error: (any Error)? = nil, isFolderListing: Bool = false
    ) {
        self.id = id
        self.status = status
        self.title = title
        self.message = message
        self.suggestion = suggestion
        self.error = error
        self.isFolderListing = isFolderListing
    }

    /// 连上了，只是试列文件夹时没等到、或者半路断了一下。这一步只等二十秒、只试一次，扫描自己列文件夹等得久，
    /// 没列出来隔一会儿还会再列，所以扫描照常开始，不在这里停下。没网、找不到主机的不算。
    var leavesListingToTheScan: Bool {
        guard status == .failed, isFolderListing, let error else { return false }
        if case SourceError.timeout = error { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return code == .timedOut || code == .networkConnectionLost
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
