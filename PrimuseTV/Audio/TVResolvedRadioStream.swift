#if os(tvOS)
import Foundation

struct TVResolvedRadioStream: Equatable, Sendable {
    let url: URL
    let headers: [String: String]
}
#endif
