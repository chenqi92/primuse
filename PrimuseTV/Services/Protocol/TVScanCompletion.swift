#if os(tvOS)
import Foundation

enum TVScanCompletion: Sendable, Equatable {
    case completed
    case completedWithMetadataFailures(Int)
    case enumerationFailed(String)
    case skeletonDeliveryFailed(String)
    case metadataDeliveryFailed(String)
    case cancelled
}
#endif
