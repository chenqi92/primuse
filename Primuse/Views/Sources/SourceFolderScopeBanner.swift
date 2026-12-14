import SwiftUI
import PrimuseKit

/// 这一层在不在扫描范围里,在的话可以只扫这一层。
struct SourceFolderScopeBanner: View {
    let scope: SourceFolderScope
    let songCount: Int?
    let isRoot: Bool
    var usesExternalFilePicker = false
    let canScanHere: Bool
    let onScanHere: (SourceSyncMode) -> Void
    let onManage: () -> Void

    private var scanTitle: LocalizedStringKey {
        isRoot ? "scan" : "source_file_scan_folder"
    }

    private var manageTitle: LocalizedStringKey {
        if usesExternalFilePicker { return "gdrive_choose_files" }
        return scope == .noSelections ? "source_files_choose_directories" : "manage_dirs"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                if scope.isScanned, let songCount {
                    Text(String(format: String(localized: "source_files_folder_count_format"), songCount))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if scope.isScanned {
                if usesExternalFilePicker, isRoot {
                    Button(manageTitle, action: onManage)
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                }
                if canScanHere {
                    Menu {
                        FolderScanMenuItems(scan: onScanHere)
                    } label: {
                        Text(scanTitle)
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
                } else if isRoot {
                    Button("source_incremental_scan") { onScanHere(.automatic) }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.borderless)
                }
            } else {
                Button(manageTitle, action: onManage)
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.borderless)
            }
        }
    }

    private var title: String {
        if usesExternalFilePicker {
            return String(localized: scope.isScanned ? "gdrive_scope_selected_files" : "gdrive_status_no_files")
        }
        switch scope {
        case .wholeSource, .included:
            return String(localized: "source_files_scope_included")
        case .containsSelections:
            return String(localized: "source_files_scope_partial")
        case .outside:
            return String(localized: "source_files_scope_outside")
        case .noSelections:
            return String(localized: "source_files_scope_none")
        }
    }

    private var iconName: String {
        switch scope {
        case .wholeSource, .included: "checkmark.circle.fill"
        case .containsSelections: "circle.lefthalf.filled"
        case .outside, .noSelections: "circle.dashed"
        }
    }

    private var tint: Color {
        scope.isScanned ? .green : .secondary
    }
}
