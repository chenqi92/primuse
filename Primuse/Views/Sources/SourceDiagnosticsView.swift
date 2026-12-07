import SwiftUI
import PrimuseKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

struct SourceDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(SourceManager.self) private var sourceManager

    let source: MusicSource
    @State private var report: SourceDiagnosticReport?
    @State private var isRunning = false
    @State private var progress = SourceDiagnosticProgress()
    @State private var runID = UUID()

    @ViewBuilder
    var body: some View {
        #if os(macOS)
        // 和其他 Mac 弹框同一套: 标题行写源名, 「再检查一次」「完成」放底栏(原来是标题行里两颗系统小按钮)。
        VStack(spacing: 0) {
            MacSheetHeader(
                Text("source_diagnostics"),
                subtitle: Text(verbatim: source.name),
                systemImage: "stethoscope"
            )
            diagnosticsList
            MacSheetFooter {
                Button {
                    runID = UUID()
                } label: {
                    Label("source_diag_run_again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.macSheet)
                .disabled(isRunning)
                .accessibilityIdentifier("sourceDiagnosticsRunAgain")
            } trailing: {
                Button("done") { dismiss() }
                    .buttonStyle(.macSheetPrimary)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("sourceDiagnosticsDone")
            }
        }
        .tint(PMColor.brand)
        .frame(minWidth: 560, idealWidth: 620, minHeight: 460, idealHeight: 540)
        #else
        NavigationStack {
            diagnosticsList
            .navigationTitle("source_diagnostics")
            .toolbarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        runID = UUID()
                    } label: {
                        Label("source_diag_run_again", systemImage: "arrow.clockwise")
                    }
                    .disabled(isRunning)
                }
            }
        }
        #endif
    }

    private var diagnosticsList: some View {
        List {
            if isRunning {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(String(format: String(localized: "source_diag_progress_format"),
                                    progress.completedChecks, progress.totalChecks))
                        ProgressView(value: Double(progress.completedChecks), total: Double(max(1, progress.totalChecks)))
                    }
                    .padding(.vertical, 4)
                }
            }

            if !progress.checks.isEmpty {
                Section("source_diag_checks") {
                    ForEach(progress.checks) { check in
                        diagnosticRow(check)
                    }
                }
            }
            if let report, !isRunning {
                Section {
                    summaryRow(report)
                }
            }
        }
        .task(id: runID) {
            await runDiagnostics()
        }
        .refreshable {
            guard !isRunning else { return }
            runID = UUID()
        }
    }

    private func summaryRow(_ report: SourceDiagnosticReport) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: iconName(for: report.summaryStatus))
                .font(.title3)
                .foregroundStyle(tint(for: report.summaryStatus))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(report.wasCancelled ? String(localized: "source_diag_cancelled") : summaryTitle(for: report.summaryStatus))
                    .font(.headline)
                if !report.connections.isEmpty {
                    Text(String(format: String(localized: "source_diag_routes_format"),
                                report.connections.filter(\.isAvailable).count, report.connections.count))
                        .font(.subheadline)
                }
                Text(String(format: String(localized: "source_diag_check_counts_format"),
                            report.checks.filter { $0.status == .passed }.count,
                            report.checks.filter { $0.status == .warning }.count,
                            report.checks.filter { $0.status == .failed }.count,
                            report.checks.filter { $0.status == .skipped }.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(String(format: String(localized: "source_diag_summary_detail_format"), report.sourceName, elapsedText(report)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func diagnosticRow(_ check: SourceDiagnosticCheck) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if check.status == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: iconName(for: check.status))
                        .font(.body)
                        .foregroundStyle(tint(for: check.status))
                }
            }
            .frame(width: 24)
            .padding(.top, 1)

            VStack(alignment: .leading, spacing: 4) {
                Text(check.title)
                    .font(.body)
                    .fontWeight(.medium)
                Text(check.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !check.suggestion.isEmpty {
                    Text(check.suggestion)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private func runDiagnostics() async {
        guard !isRunning else { return }
        isRunning = true
        report = nil
        progress = SourceDiagnosticProgress()
        defer { isRunning = false }
        let result = await sourceManager.diagnoseAllConnections(source: source) { progress = $0 }
        guard !Task.isCancelled else { return }
        report = result
    }

    private func elapsedText(_ report: SourceDiagnosticReport) -> String {
        let elapsed = max(0.1, report.finishedAt.timeIntervalSince(report.startedAt))
        return String(format: "%.1fs", elapsed)
    }

    private func summaryTitle(for status: SourceDiagnosticStatus) -> String {
        switch status {
        case .running: String(localized: "source_diag_running")
        case .skipped: String(localized: "source_diag_skipped")
        case .passed: String(localized: "source_diag_summary_ok")
        case .warning: String(localized: "source_diag_summary_warning")
        case .failed: String(localized: "source_diag_summary_failed")
        }
    }

    private func iconName(for status: SourceDiagnosticStatus) -> String {
        switch status {
        case .running: "circle.dotted"
        case .skipped: "minus.circle"
        case .passed: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        }
    }

    private func tint(for status: SourceDiagnosticStatus) -> Color {
        switch status {
        case .running: .accentColor
        case .skipped: .secondary
        case .passed: .green
        case .warning: .orange
        case .failed: .red
        }
    }
}
