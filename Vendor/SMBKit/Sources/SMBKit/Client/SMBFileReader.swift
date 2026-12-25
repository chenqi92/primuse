import Foundation

/// Persistent-handle random-access file reader with multi-credit parallel chunk pipelining & ring-buffer prefetch.
/// Designed for Viozi 4K Blu-ray/MKV streaming, Primuse lossless FLAC/DSD/AV3A streaming, and LineBy archive seeking.
public actor SMBFileReader {
    private let connection: SMBConnection
    private let treeID: UInt32
    public let path: String
    public let attributes: SMBFileAttributes
    private var fileID: SMBFileID?
    private let maxReadChunk: Int
    private let pipelineConcurrency: Int

    // Bounded prefetch cache (stores up to 2 recent prefetched blocks to accelerate sequential streaming)
    private var cachedBlock: (offset: Int64, data: Data)?

    init(
        connection: SMBConnection,
        treeID: UInt32,
        path: String,
        fileID: SMBFileID,
        attributes: SMBFileAttributes,
        maxReadChunk: Int,
        pipelineConcurrency: Int
    ) {
        self.connection = connection
        self.treeID = treeID
        self.path = path
        self.fileID = fileID
        self.attributes = attributes
        self.maxReadChunk = max(65_536, maxReadChunk)
        self.pipelineConcurrency = max(1, pipelineConcurrency)
    }

    public var fileSize: Int64 { attributes.size }

    /// Reads an arbitrary byte range `[offset ..< offset + length]` using parallel multi-credit pipelined `SMB2_READ`s.
    public func read(offset: Int64, length: Int, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> Data {
        guard let fid = fileID else { throw SMBError.transportClosed }
        guard offset >= 0, length > 0, offset < attributes.size else { return Data() }
        try Task.checkCancellation()

        let clampedLength = Int(min(Int64(length), attributes.size - offset))

        // Serve directly from prefetch block if fully covered
        if let cached = cachedBlock,
           offset >= cached.offset,
           offset + Int64(clampedLength) <= cached.offset + Int64(cached.data.count) {
            let rel = Int(offset - cached.offset)
            let slice = Data(cached.data[(cached.data.startIndex + rel)..<(cached.data.startIndex + rel + clampedLength)])
            progress?(Int64(slice.count))
            return slice
        }

        // Single-chunk fast path
        if clampedLength <= maxReadChunk {
            let readSize = max(clampedLength, min(262_144, Int(attributes.size - offset)))
            let chunk = try await Self.readSingleChunk(
                connection: connection,
                treeID: treeID,
                fileID: fid,
                offset: UInt64(offset),
                length: UInt32(readSize)
            )
            if chunk.count >= clampedLength {
                if chunk.count > clampedLength {
                    cachedBlock = (offset, chunk)
                    let slice = Data(chunk.prefix(clampedLength))
                    progress?(Int64(slice.count))
                    return slice
                }
                progress?(Int64(chunk.count))
                return chunk
            }
            if chunk.isEmpty {
                progress?(0)
                return Data()
            }
            // Server returned a legal short SMB2 read before EOF; loop to complete clampedLength.
            var assembled = Data(capacity: clampedLength)
            assembled.append(chunk)
            let remainder = try await Self.readExactSlice(
                connection: connection,
                treeID: treeID,
                fileID: fid,
                offset: UInt64(offset) + UInt64(assembled.count),
                length: UInt32(clampedLength - assembled.count)
            )
            assembled.append(remainder.data)
            progress?(Int64(assembled.count))
            return assembled
        }

        // Multi-credit pipelined parallel read across single multiplexed TCP connection
        var slices: [(index: Int, offset: UInt64, length: UInt32)] = []
        var pos = 0
        var idx = 0
        while pos < clampedLength {
            let step = min(maxReadChunk, clampedLength - pos)
            slices.append((idx, UInt64(offset) + UInt64(pos), UInt32(step)))
            pos += step
            idx += 1
        }

        let conn = connection
        let tid = treeID
        let maxInFlight = min(pipelineConcurrency, slices.count)

        let parts = try await withThrowingTaskGroup(of: (Int, Data, Bool).self) { group in
            var nextIndex = 0
            for _ in 0..<maxInFlight {
                let s = slices[nextIndex]
                nextIndex += 1
                group.addTask {
                    let result = try await Self.readExactSlice(
                        connection: conn,
                        treeID: tid,
                        fileID: fid,
                        offset: s.offset,
                        length: s.length
                    )
                    return (s.index, result.data, result.reachedEOF)
                }
            }

            var collected = [(data: Data, reachedEOF: Bool)](repeating: (Data(), false), count: slices.count)
            var bytesDone: Int64 = 0
            while let (doneIdx, data, reachedEOF) = try await group.next() {
                collected[doneIdx] = (data, reachedEOF)
                bytesDone += Int64(data.count)
                progress?(bytesDone)

                if nextIndex < slices.count {
                    let s = slices[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let result = try await Self.readExactSlice(
                            connection: conn,
                            treeID: tid,
                            fileID: fid,
                            offset: s.offset,
                            length: s.length
                        )
                        return (s.index, result.data, result.reachedEOF)
                    }
                }
            }
            return collected
        }

        var assembled = Data(capacity: clampedLength)
        for (i, part) in parts.enumerated() {
            assembled.append(part.data)
            if part.reachedEOF || part.data.count < Int(slices[i].length) {
                break
            }
        }
        return assembled
    }

    public func close() async {
        guard let fid = fileID else { return }
        fileID = nil
        cachedBlock = nil
        let body = SMBTreeOperations.buildCloseBody(fileID: fid)
        _ = try? await connection.sendSingle(
            SMBPendingRequestSpec(command: .close, treeID: treeID, body: body, expectedMaxResponsePayload: 128)
        )
    }

    /// Reads an exact byte slice `[offset ..< offset + length]`, looping across legal SMB2 short reads
    /// until either all requested bytes arrive or the server reports true EOF (`STATUS_END_OF_FILE` / 0 bytes).
    static func readExactSlice(
        connection: SMBConnection,
        treeID: UInt32,
        fileID: SMBFileID,
        offset: UInt64,
        length: UInt32
    ) async throws -> (data: Data, reachedEOF: Bool) {
        guard length > 0 else { return (Data(), false) }
        let first = try await readSingleChunk(
            connection: connection,
            treeID: treeID,
            fileID: fileID,
            offset: offset,
            length: length
        )
        if first.isEmpty {
            return (Data(), true)
        }
        if first.count >= Int(length) {
            return (first.count == Int(length) ? first : Data(first.prefix(Int(length))), false)
        }
        var buffer = Data(capacity: Int(length))
        buffer.append(first)
        while buffer.count < Int(length) {
            try Task.checkCancellation()
            let remaining = UInt32(Int(length) - buffer.count)
            let next = try await readSingleChunk(
                connection: connection,
                treeID: treeID,
                fileID: fileID,
                offset: offset + UInt64(buffer.count),
                length: remaining
            )
            if next.isEmpty {
                return (buffer, true)
            }
            let take = min(next.count, Int(remaining))
            buffer.append(next.prefix(take))
        }
        return (buffer, false)
    }

    static func readSingleChunk(
        connection: SMBConnection,
        treeID: UInt32,
        fileID: SMBFileID,
        offset: UInt64,
        length: UInt32
    ) async throws -> Data {
        let body = SMBTreeOperations.buildReadBody(fileID: fileID, offset: offset, length: length)
        let resp = try await connection.sendSingle(
            SMBPendingRequestSpec(
                command: .read,
                treeID: treeID,
                body: body,
                expectedMaxResponsePayload: Int(length) + 128
            )
        )
        if resp.header.status == .endOfFile {
            return Data()
        }
        guard resp.header.status.isSuccess else {
            throw SMBError.serverStatus(resp.header.status, command: .read)
        }
        return try SMBTreeOperations.parseReadResponse(resp.rawPDU)
    }
}
