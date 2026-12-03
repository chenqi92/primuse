#if os(tvOS)
import Foundation

enum TVRoutedByteRangeReaderError: Error {
    case noConnection
    case contentLengthMismatch
}

#endif
