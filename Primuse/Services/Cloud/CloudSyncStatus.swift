import CloudKit
import CryptoKit
import Foundation
import PrimuseKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

enum CloudSyncStatus: Equatable, Sendable {
    case disabled
    /// The running binary has no usable CloudKit entitlement (simulator,
    /// linker-signed preview, or ad-hoc QA build). This is a build capability,
    /// not an account or synchronization failure.
    case unavailableInBuild
    case idle
    case syncing
    case upToDate
    case error(String)
    case accountUnavailable(AccountUnavailableReason)
    case quotaExceeded
    case networkUnavailable
}

enum AccountUnavailableReason: Equatable, Sendable {
    case noAccount
    case restricted
    case temporarilyUnavailable
    case unknown

    var localizedKey: LocalizedStringKey {
        switch self {
        case .noAccount: return "status_no_icloud_account"
        case .restricted: return "status_icloud_restricted"
        case .temporarilyUnavailable: return "status_icloud_temporarily_unavailable"
        case .unknown: return "status_icloud_unknown"
        }
    }
}
