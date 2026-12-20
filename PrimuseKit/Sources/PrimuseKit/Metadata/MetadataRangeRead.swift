import Foundation

/// Describes whether a metadata read must stay transport-bounded or may perform
/// one explicit complete-file fallback for a single user-selected song.
public enum MetadataRangeReadIntent: Sendable, Equatable {
    case bulkBounded
    case explicitSingleFileCompleteFallback
}

public enum MetadataRangeReadError: Error, LocalizedError, Sendable, Equatable {
    case suffixRangeUnsupported
    /// The server answered a bounded metadata read, but its status, headers or
    /// body length do not describe the requested byte range. A malformed file
    /// response is not evidence that the whole source is unavailable and
    /// must not park its other songs behind endpoint probes.
    case invalidRangeResponse

    public var errorDescription: String? {
        switch self {
        case .suffixRangeUnsupported:
            return String(localized: "metadata.rangeRead.error.suffixUnsupported", bundle: Bundle.primuseKit)
        case .invalidRangeResponse:
            return String(localized: "metadata.rangeRead.error.invalidRangeResponse", bundle: Bundle.primuseKit)
        }
    }
}

/// A connector owns one cache instance per source. Recording both the original
/// and final endpoint prevents redirects from repeating known-unsupported
/// suffix probes while keeping unrelated endpoints independent.
public struct MetadataSuffixRangeCapabilityCache: Sendable {
    private var unsupportedEndpointKeys: Set<String> = []

    public init() {}

    public func isUnsupported(endpointKey: String?) -> Bool {
        guard let endpointKey else { return false }
        return unsupportedEndpointKeys.contains(endpointKey)
    }

    public mutating func recordUnsupported(
        requestedEndpointKey: String?,
        finalEndpointKey: String?
    ) {
        if let requestedEndpointKey {
            unsupportedEndpointKeys.insert(requestedEndpointKey)
        }
        if let finalEndpointKey {
            unsupportedEndpointKeys.insert(finalEndpointKey)
        }
    }
}

/// Inspects bounded in-memory FLAC prefixes before passing them to AVFoundation.
///
/// `AudioToolboxCore`'s `FLACAudioStream::ParseHeader` allocates a `CFMutableData`
/// sized to the full declared length of a `METADATA_BLOCK_PICTURE` block into a
/// temporary slot and only transfers ownership to the destructor-released artwork
/// slot after every picture byte finishes copying. When a bounded prefix ends
/// mid-picture, tearing down the failed `AVURLAsset` leaks that entire buffer.
public enum FLACMetadataPrefixPolicy {
    /// Returns `true` when `data` begins with a FLAC stream (optionally preceded
    /// by an ID3v2 tag) whose metadata block chain is truncated before the final
    /// metadata block finishes.
    public static func hasIncompleteMetadataChain(in data: Data) -> Bool {
        guard let signatureOffset = flacSignatureOffset(in: data) else {
            return false
        }
        let base = data.startIndex
        var cursor = signatureOffset + 4
        while cursor + 4 <= data.count {
            let header = data[base + cursor]
            let isLastBlock = (header & 0x80) != 0
            let length = (Int(data[base + cursor + 1]) << 16)
                | (Int(data[base + cursor + 2]) << 8)
                | Int(data[base + cursor + 3])
            let bodyStart = cursor + 4
            let (bodyEnd, overflow) = bodyStart.addingReportingOverflow(length)
            guard !overflow, bodyEnd >= bodyStart, bodyEnd <= data.count else {
                return true
            }
            cursor = bodyEnd
            if isLastBlock {
                return false
            }
        }
        return true
    }

    private static func flacSignatureOffset(in data: Data) -> Int? {
        if hasFLACMagic(in: data, at: 0) {
            return 0
        }
        if let id3End = id3v2ByteCount(in: data), hasFLACMagic(in: data, at: id3End) {
            return id3End
        }
        return nil
    }

    private static func hasFLACMagic(in data: Data, at offset: Int) -> Bool {
        guard offset >= 0, data.count - offset >= 4 else { return false }
        let start = data.startIndex + offset
        return data[start] == 0x66
            && data[start + 1] == 0x4C
            && data[start + 2] == 0x61
            && data[start + 3] == 0x43
    }

    private static func id3v2ByteCount(in data: Data) -> Int? {
        guard data.count >= 10 else { return nil }
        let start = data.startIndex
        guard data[start] == 0x49, data[start + 1] == 0x44, data[start + 2] == 0x33,
              data[start + 3] < 0xFF, data[start + 4] < 0xFF else {
            return nil
        }
        let b0 = data[start + 6]
        let b1 = data[start + 7]
        let b2 = data[start + 8]
        let b3 = data[start + 9]
        guard ((b0 | b1 | b2 | b3) & 0x80) == 0 else { return nil }
        let size = (Int(b0) << 21) | (Int(b1) << 14) | (Int(b2) << 7) | Int(b3)
        let hasFooter = (data[start + 5] & 0x10) != 0
        return 10 + size + (hasFooter ? 10 : 0)
    }
}
