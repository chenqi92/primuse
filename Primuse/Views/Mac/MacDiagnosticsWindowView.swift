#if os(macOS)
import AppKit
import PrimuseKit
import SwiftUI

@MainActor
final class MacDiagnosticsWindowController: NSObject, NSWindowDelegate {
    static let shared = MacDiagnosticsWindowController()
    private var window: NSWindow?
    private let activity = MacDiagnosticsActivity()

    func show() {
        activity.isVisible = true
        if let window {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.title = Lz("Diagnostic Logs")
        win.minSize = NSSize(width: 640, height: 480)
        win.center()
        win.isReleasedWhenClosed = false
        win.contentViewController = NSHostingController(
            rootView: MacDiagnosticsWindowView(activity: activity)
                .applyPrimuseEnvironments()
        )
        // 装好内容再恢复上次的窗口位置: 先恢复的话, 装内容时窗口又会被调回内容的大小。
        win.setFrameAutosaveName("PrimuseDiagnostics")
        win.delegate = self
        window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        Task { @MainActor in
            self.activity.isVisible = false
            self.window?.orderOut(nil)
        }
        return false
    }

    nonisolated func windowDidChangeOcclusionState(_ notification: Notification) {
        Task { @MainActor in
            self.activity.isVisible = self.window?.occlusionState.contains(.visible) == true
        }
    }
}

@Observable
@MainActor
final class MacDiagnosticsActivity {
    var isVisible = false
}

enum MacDiagnosticsMetrics {
    struct CPUSample {
        let uptime: TimeInterval
        let cpuSeconds: TimeInterval
    }

    static func memoryFootprintBytes() -> Int64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Int64(info.phys_footprint)
    }

    static func cpuSample() -> CPUSample? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        return CPUSample(
            uptime: ProcessInfo.processInfo.systemUptime,
            cpuSeconds: Double(usage.ru_utime.tv_sec) + Double(usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        )
    }

    /// 100% is one fully occupied core; include work by threads that exited between samples.
    static func cpuUsage(from previous: CPUSample, to current: CPUSample) -> Double? {
        let elapsed = current.uptime - previous.uptime
        let consumed = current.cpuSeconds - previous.cpuSeconds
        guard elapsed > 0, consumed >= 0, elapsed.isFinite, consumed.isFinite else { return nil }
        return consumed / elapsed * 100
    }
}

struct MacDiagnosticsWindowView: View {
    let activity: MacDiagnosticsActivity
    @State private var recentLogContent = ""
    @State private var parsedLogRows: [MacLogRow] = []
    @State private var selectedFilter: MacLogFilter = .all
    @State private var copiedRowID: String?
    @State private var memoryText = "—"
    @State private var cpuText = "—"
    @State private var cacheUsedText = "—"
    @State private var cacheLimitText = "—"
    @State private var uploader = DiagnosticReportUploader()
    @State private var uploadMessage = ""
    @State private var uploadIncludesReports = true
    /// 测试渠道默认带日志;正式版要用户自己勾(说明在勾选框的悬停提示里),
    /// 开着诊断模式时默认勾上。
    @State private var uploadIncludesLog = DiagnosticLogExportPolicy.exposesExportEntry(
        channel: Bundle.main.distributionChannel
    ) || FileLogger.isDiagnosticModeActive
    @State private var diagnosticReportURLs: [URL] = []
    @State private var diagnosticReportCount = 0
    @State private var metricReportCount = 0
    @State private var showReportManager = false
    @State private var uploadTask: Task<Void, Never>?
    @State private var uploadedCode: String?
    @State private var uploadCodeCopied = false
    @State private var uploadError: String?
    /// 诊断模式开到什么时候;nil 表示没开。
    @State private var diagnosticModeExpiry: Date? = FileLogger.shared.diagnosticLoggingExpiresAt
        .flatMap { $0 > Date() ? $0 : nil }

    static func exposesExportLogsButton(
        channel: AppDistributionChannel = Bundle.main.distributionChannel
    ) -> Bool {
        DiagnosticLogExportPolicy.exposesExportEntry(channel: channel)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(verbatim: Lz("Diagnostics"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(PMColor.text)
                Spacer()
                MacSTButton(title: String(localized: "diagnostics_title"), systemImage: "doc.text") {
                    showReportManager = true
                }
                .disabled(uploader.isRunning)
                if Self.exposesExportLogsButton() {
                    MacSTButton(title: Lz("Export Logs"), systemImage: "square.and.arrow.up") {
                        NSWorkspace.shared.activateFileViewerSelecting([FileLogger.shared.logFileURL])
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Rectangle().fill(PMColor.divider).frame(height: 0.5)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                healthMetric(Lz("Memory"), value: memoryText, color: PMColor.ok)
                healthMetric("CPU", value: cpuText, color: PMColor.ok)
                healthMetric(Lz("Cache"), value: cacheUsedText, color: PMColor.text, valueFontSize: 14, detail: cacheLimitText)
                healthMetric(Lz("Crashes (30 days)"), value: "\(AppServices.shared.crashDiagnostics.reports().count)", color: PMColor.ok)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)

            diagnosticModeSection
                .padding(.horizontal, 20)
                .padding(.bottom, 14)

            // 中转收诊断上传时才出现;传完后留着编号,直到点「完成」。
            if uploader.availability == true || uploadedCode != nil {
                uploadSection
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
            }

            HStack(spacing: 8) {
                Text(verbatim: Lz("Live Logs"))
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(0.6)
                    .textCase(.uppercase)
                    .foregroundStyle(PMColor.textFaint)
                logFilterButton(.all)
                logFilterButton(.warn)
                logFilterButton(.error)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    if logRows.isEmpty {
                        Text(verbatim: Lz("No logs yet"))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.vertical, 8)
                            .padding(.horizontal, 6)
                    }
                    ForEach(Array(logRows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .top, spacing: 10) {
                            Text(verbatim: row.time)
                                .foregroundStyle(Color.white.opacity(0.45))
                                .frame(width: 58, alignment: .leading)
                            Text(verbatim: row.level)
                                .fontWeight(.bold)
                                .foregroundStyle(row.color)
                                .frame(width: 44, alignment: .leading)
                            Text(verbatim: row.module)
                                .foregroundStyle(Color(red: 0.90, green: 0.63, blue: 0.42))
                                .frame(width: 96, alignment: .leading)
                            Text(verbatim: row.message)
                                .foregroundStyle(Color(red: 0.85, green: 0.83, blue: 0.78))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if copiedRowID == row.id {
                                Text(verbatim: Lz("Copied"))
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(PMColor.brand)
                            }
                        }
                        .font(.system(size: 11, design: .monospaced))
                        .lineSpacing(5)
                        .padding(.vertical, 4)
                        .padding(.horizontal, 6)
                        .background(copiedRowID == row.id ? PMColor.brand.opacity(0.12) : Color.clear,
                                    in: .rect(cornerRadius: 5))
                        .contentShape(Rectangle())
                        .onTapGesture { copy(row) }
                        .help(Lz("Click to copy this log line"))
                    }
                }
                .padding(12)
            }
            .background(Color(red: 0.12, green: 0.105, blue: 0.09), in: .rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .background(PMColor.bg)
        .sheet(isPresented: $showReportManager, onDismiss: refreshDiagnosticReportURLs) {
            DiagnosticReportsView(service: AppServices.shared.crashDiagnostics, showsDoneButton: true)
        }
        .alert(
            uploadedCode != nil ? String(localized: "diagnostics_cleanup_failed")
                : String(localized: "diagnostics_send_failed_title"),
            isPresented: Binding(
                get: { uploadError != nil },
                set: { if !$0 { uploadError = nil } }
            )
        ) {
            Button(String(localized: "ok"), role: .cancel) { uploadError = nil }
        } message: {
            Text(uploadError ?? "")
        }
        .task {
            refreshDiagnosticReportURLs()
            await uploader.refreshAvailability()
        }
        .task(id: activity.isVisible) {
            guard activity.isVisible else { return }
            var previousCPU = MacDiagnosticsMetrics.cpuSample()
            cpuText = "—"
            await refreshMetrics()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard !Task.isCancelled else { return }
                let currentCPU = MacDiagnosticsMetrics.cpuSample()
                if let previousCPU, let currentCPU,
                   let usage = MacDiagnosticsMetrics.cpuUsage(from: previousCPU, to: currentCPU) {
                    cpuText = String(format: "%.1f%%", usage)
                }
                previousCPU = currentCPU
                await refreshMetrics()
            }
        }
    }

    @MainActor
    private func refreshMetrics() async {
        if let bytes = MacDiagnosticsMetrics.memoryFootprintBytes() {
            memoryText = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory)
        } else {
            memoryText = "—"
        }
        let recent = await Task.detached(priority: .utility) {
            FileLogger.shared.recentContent(maxBytes: 12_000)
        }.value
        guard !Task.isCancelled else { return }
        if recent != recentLogContent {
            recentLogContent = recent
            parsedLogRows = recent.split(separator: "\n").suffix(80).compactMap { MacLogRow.parse(String($0)) }
        }
        let used = await AudioCacheManager.shared.totalCacheSize()
        let limit = await AudioCacheManager.shared.cacheLimitBytes()
        cacheUsedText = ByteCountFormatter.string(fromByteCount: used, countStyle: .file)
        cacheLimitText = limit == AudioCacheLimitPolicy.unlimitedBytes
            ? String(localized: "smart_limit_placeholder")
            : ByteCountFormatter.string(fromByteCount: limit, countStyle: .binary)
    }

    private func healthMetric(
        _ label: String,
        value: String,
        color: Color,
        valueFontSize: CGFloat = 18,
        detail: String? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                if let detail {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: "\(value) / \(detail)")
                            .fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: value)
                            Text(verbatim: "/ \(detail)")
                        }
                    }
                } else {
                    Text(verbatim: value)
                }
            }
            .font(.system(size: valueFontSize, weight: .bold, design: .monospaced))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: label)
                .font(.system(size: 10.5))
                .foregroundStyle(PMColor.textFaint)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .pmCard(cornerRadius: 10)
    }

    private func logFilterButton(_ filter: MacLogFilter) -> some View {
        Button {
            selectedFilter = filter
        } label: {
            Text(verbatim: filter.title)
                .font(.system(size: 10, weight: selectedFilter == filter ? .semibold : .medium))
                .foregroundStyle(selectedFilter == filter ? Color.white : PMColor.textMuted)
                .padding(.horizontal, 8)
                .frame(height: 18)
                .background(selectedFilter == filter ? PMColor.brand : PMColor.rowHover, in: .capsule)
        }
        .buttonStyle(.plain)
    }

    private var logRows: [MacLogRow] {
        parsedLogRows.filter { selectedFilter.matches($0) }
    }

    private func copy(_ row: MacLogRow) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(row.pasteboardText, forType: .string)
        copiedRowID = row.id
    }

    // MARK: 诊断模式

    private var diagnosticModeSection: some View {
        MacSTGroup {
            MacSTRow(
                String(localized: "diagnostics_mode_toggle"),
                hint: diagnosticModeExpiry.map {
                    String(
                        format: String(localized: "diagnostics_mode_until_format"),
                        $0.formatted(date: .abbreviated, time: .shortened)
                    )
                },
                help: String(localized: "diagnostics_mode_footer"),
                divider: false
            ) {
                MacSTToggle(isOn: Binding(
                    snapshot: diagnosticModeExpiry != nil,
                    set: { enabled in
                        FileLogger.shared.setDiagnosticMode(enabled: enabled)
                        refreshDiagnosticMode()
                    }
                ))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .primuseDiagnosticLoggingDidChange)) { _ in
            refreshDiagnosticMode()
        }
    }

    private func refreshDiagnosticMode() {
        diagnosticModeExpiry = FileLogger.shared.diagnosticLoggingExpiresAt.flatMap { $0 > Date() ? $0 : nil }
    }

    // MARK: 上传给作者

    private var uploadSection: some View {
        MacSTGroup {
            MacSTRow(
                String(localized: "diagnostics_upload_button"),
                hint: String(localized: "diagnostics_upload_consent"),
                divider: false,
                block: true
            ) {
                if let uploadedCode {
                    uploadedRow(code: uploadedCode)
                } else {
                    uploadForm
                }
            }
        }
    }

    private var uploadForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField(
                "",
                text: $uploadMessage,
                prompt: Text("diagnostics_upload_message_placeholder"),
                axis: .vertical
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(PMColor.text)
            .lineLimit(2...4)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(PMColor.bg, in: .rect(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(PMColor.dividerStrong, lineWidth: 0.5)
            }
            .disabled(uploader.isRunning)

            HStack(spacing: 14) {
                if !diagnosticReportURLs.isEmpty {
                    Toggle(isOn: $uploadIncludesReports) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(String(localized: "diagnostics_crash_reports")) · \(diagnosticReportCount.formatted())")
                            Text(verbatim: "\(String(localized: "diagnostics_metric_reports")) · \(metricReportCount.formatted())")
                        }
                    }
                    .disabled(uploader.isRunning)
                }
                Toggle(isOn: $uploadIncludesLog) {
                    Text("diagnostics_logs_title")
                }
                .help(String(localized: "diagnostics_log_contents_info"))
                .disabled(uploader.isRunning)
                Spacer(minLength: 8)
                if let phase = uploader.phase {
                    if case .uploading(let fraction) = phase {
                        ProgressView(value: fraction)
                            .progressViewStyle(.linear)
                            .frame(width: 120)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(verbatim: DiagnosticReportUploader.describe(phase))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(PMColor.textMuted)
                    MacSTButton(title: String(localized: "cancel")) {
                        uploadTask?.cancel()
                    }
                } else {
                    MacSTButton(
                        title: String(localized: "diagnostics_upload_button"),
                        systemImage: "arrow.up.circle",
                        prominent: true,
                        action: startUpload
                    )
                    .disabled(!hasUploadContent)
                    .opacity(hasUploadContent ? 1 : 0.5)
                }
            }
            .toggleStyle(.checkbox)
            .font(.system(size: 12))
        }
    }

    private func uploadedRow(code: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(PMColor.ok)
                    .accessibilityHidden(true)
                Text(verbatim: code)
                    .font(.system(size: 18, weight: .bold, design: .monospaced))
                    .foregroundStyle(PMColor.text)
                    .textSelection(.enabled)
                MacSTButton(
                    title: uploadCodeCopied
                        ? String(localized: "diagnostics_upload_code_copied")
                        : String(localized: "diagnostics_upload_copy_code"),
                    systemImage: uploadCodeCopied ? "checkmark" : "doc.on.doc"
                ) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    uploadCodeCopied = true
                }
                Spacer(minLength: 8)
                MacSTButton(title: String(localized: "done")) {
                    uploadedCode = nil
                    uploadMessage = ""
                }
            }
            Text("diagnostics_upload_done_hint")
                .font(.system(size: 11))
                .foregroundStyle(PMColor.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var hasUploadContent: Bool {
        uploadIncludesLog
            || (uploadIncludesReports && !diagnosticReportURLs.isEmpty)
            || !uploadMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func refreshDiagnosticReportURLs() {
        let service = AppServices.shared.crashDiagnostics
        let reports = service.reports()
        let metrics = service.metricReports()
        diagnosticReportCount = reports.count
        metricReportCount = metrics.count
        diagnosticReportURLs = reports.map(\.url) + metrics.map(\.url)
    }

    private func startUpload() {
        refreshDiagnosticReportURLs()
        let selection = DiagnosticReportUploader.Selection(
            reportURLs: uploadIncludesReports ? diagnosticReportURLs : [],
            includesLog: uploadIncludesLog,
            message: uploadMessage,
            screenshots: []
        )
        uploadTask = Task {
            defer { uploadTask = nil }
            do {
                let code = try await uploader.upload(selection)
                uploadCodeCopied = false
                uploadedCode = code
                uploadError = uploader.cleanupError
                refreshDiagnosticReportURLs()
            } catch is CancellationError {
                // 用户自己停的,不提示。
            } catch let failure as DiagnosticUpload.Failure {
                if failure == .unavailable {
                    uploader.markUnavailable()
                }
                uploadError = DiagnosticReportUploader.message(for: failure)
            } catch {
                uploadError = error.localizedDescription
            }
        }
    }
}

private enum MacLogFilter: CaseIterable, Equatable {
    case all, warn, error

    var title: String {
        switch self {
        case .all: return Lz("All")
        case .warn: return String(localized: "log_filter_warning")
        case .error: return String(localized: "log_filter_error")
        }
    }

    func matches(_ row: MacLogRow) -> Bool {
        switch self {
        case .all: return true
        case .warn: return row.level == "WARN"
        case .error: return row.level == "ERROR"
        }
    }
}

private struct MacLogRow {
    let time: String
    let level: String
    let module: String
    let message: String

    var id: String {
        "\(time)|\(level)|\(module)|\(message)"
    }

    var pasteboardText: String {
        "[\(time)] [\(level)] \(module) \(message)"
    }

    var color: Color {
        switch level {
        case "ERROR": return PMColor.bad
        case "WARN": return PMColor.warn
        default: return Color(red: 0.85, green: 0.83, blue: 0.78).opacity(0.78)
        }
    }

    static func parse(_ line: String) -> MacLogRow? {
        guard line.hasPrefix("[") else { return nil }
        let parts = line.split(separator: "]", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        let time = parts[0].replacingOccurrences(of: "[", with: "")
        let rest = parts.dropFirst().joined(separator: "]").trimmingCharacters(in: .whitespaces)
        let level: String
        if rest.localizedCaseInsensitiveContains("error") || rest.contains("❌") {
            level = "ERROR"
        } else if rest.localizedCaseInsensitiveContains("warn") || rest.contains("⚠️") {
            level = "WARN"
        } else {
            level = "INFO"
        }
        let module = rest.split(separator: " ").first.map(String.init) ?? "App"
        return MacLogRow(time: String(time.prefix(8)), level: level, module: String(module.prefix(12)), message: rest)
    }
}
#endif
