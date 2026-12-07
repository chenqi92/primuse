import Foundation
import PrimuseKit
import SwiftUI

extension MetadataBackfillStatusFilter {
    var title: LocalizedStringKey {
        switch self {
        case .all: "metadata_status_filter_all"
        case .pending: "metadata_status_pending"
        case .retry: "metadata_status_retry"
        case .sourceProblem: "metadata_status_source_problem"
        case .unreadable: "metadata_status_unreadable"
        case .incomplete: "metadata_status_incomplete"
        }
    }

    var icon: String {
        switch self {
        case .all: "line.3.horizontal.decrease.circle"
        case .pending: "clock"
        case .retry: "arrow.clockwise.circle"
        case .sourceProblem: "externaldrive.badge.exclamationmark"
        case .unreadable: "waveform.badge.exclamationmark"
        case .incomplete: "info.circle"
        }
    }

    var color: Color {
        switch self {
        case .all: .accentColor
        case .pending: .blue
        case .retry: .orange
        case .sourceProblem, .unreadable: .red
        case .incomplete: .secondary
        }
    }
}
