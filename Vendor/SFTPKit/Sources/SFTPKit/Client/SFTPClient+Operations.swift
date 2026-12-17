import Foundation

extension SFTPClient {
    // MARK: - Path & Metadata Operations

    public func realPath(_ path: String) async throws -> String {
        let frame = try await sendRequest(type: Self.fxpRealpath) { w in
            w.writeString(path.isEmpty ? "." : path)
        }
        let entries = try Self.decodeNameResponse(frame)
        guard let first = entries.first else {
            throw SFTPError.protocolError("Empty SSH_FXP_NAME response for REALPATH")
        }
        return first.filename
    }

    public func stat(_ path: String, followSymlinks: Bool = true) async throws -> SFTPFileAttributes {
        let frame = try await sendRequest(type: followSymlinks ? Self.fxpStat : Self.fxpLstat) { w in
            w.writeString(path)
        }
        return try Self.decodeAttrsResponse(frame)
    }

    /// Lists all entries in `path` (excluding `.` and `..`), terminating ONLY on explicit `SSH_FX_EOF`
    /// and throwing any real transport or status error (eliminating Citadel's ambiguous empty-directory bug).
    public func listDirectory(_ path: String) async throws -> [SFTPDirectoryEntry] {
        let openFrame = try await sendRequest(type: Self.fxpOpendir) { w in
            w.writeString(path)
        }
        let handle = try Self.decodeHandleResponse(openFrame)
        do {
            var results: [SFTPDirectoryEntry] = []
            while true {
                try Task.checkCancellation()
                let frame = try await sendRequest(type: Self.fxpReaddir) { w in
                    w.writeDataString(handle)
                }
                let msgType = frame[frame.startIndex]
                if msgType == Self.fxpStatus {
                    let status = try Self.parseStatus(frame)
                    if status.code == .eof {
                        break
                    }
                    throw status
                }
                let batch = try Self.decodeNameResponse(frame)
                if batch.isEmpty {
                    break
                }
                for item in batch where item.filename != "." && item.filename != ".." {
                    results.append(item)
                }
            }
            await closeHandleSilently(handle)
            return results
        } catch {
            await closeHandleSilently(handle)
            throw error
        }
    }

    // MARK: - Handle Lifecycle & Sliding-Window Pipelined Read / Write

    public func openHandle(
        _ path: String,
        flags: SFTPOpenFlags,
        attributes: SFTPFileAttributes = .init()
    ) async throws -> Data {
        let frame = try await sendRequest(type: Self.fxpOpen) { w in
            w.writeString(path)
            w.writeUInt32(flags.rawValue)
            attributes.encode(into: &w)
        }
        return try Self.decodeHandleResponse(frame)
    }

    public func closeHandle(_ handle: Data) async throws {
        let frame = try await sendRequest(type: Self.fxpClose) { w in
            w.writeDataString(handle)
        }
        try Self.expectOKStatus(frame)
    }

    func closeHandleSilently(_ handle: Data) async {
        _ = try? await closeHandle(handle)
    }

    /// Reads a single chunk from an open handle, returning `Data()` on `SSH_FX_EOF`.
    public func readSingleChunk(handle: Data, offset: UInt64, length: UInt32) async throws -> Data {
        guard length > 0 else { return Data() }
        let frame = try await sendRequest(type: Self.fxpRead) { w in
            w.writeDataString(handle)
            w.writeUInt64(offset)
            w.writeUInt32(length)
        }
        let msgType = frame[frame.startIndex]
        if msgType == Self.fxpStatus {
            let status = try Self.parseStatus(frame)
            if status.code == .eof {
                return Data()
            }
            throw status
        }
        guard msgType == Self.fxpData else {
            throw SFTPError.protocolError("Expected SSH_FXP_DATA (103), got \(msgType)")
        }
        var r = SSHReader(data: frame)
        _ = try r.readByte()
        _ = try r.readUInt32()
        return try r.readDataString(maxLength: Int(length) + 4096)
    }

    /// Reads up to `length` bytes from `offset` on an already-open `handle` using sliding-window request pipelining.
    public func read(handle: Data, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let chunkLen = configuration.chunkSize

        if length <= chunkLen {
            return try await readExactRangeSequential(handle: handle, offset: offset, length: length)
        }

        // Split into chunkLen slices and pipeline up to maxConcurrentChunks over the single handle.
        struct ChunkSpec: Sendable {
            let index: Int
            let offset: UInt64
            let length: Int
        }
        var specs: [ChunkSpec] = []
        var pos = 0
        var idx = 0
        while pos < length {
            let step = min(chunkLen, length - pos)
            specs.append(ChunkSpec(index: idx, offset: offset + UInt64(pos), length: step))
            pos += step
            idx += 1
        }

        let maxWidth = min(configuration.maxConcurrentChunks, specs.count)
        let client = self
        var chunks = [Data?](repeating: nil, count: specs.count)

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextIdx = 0
            for _ in 0..<maxWidth {
                let s = specs[nextIdx]
                nextIdx += 1
                group.addTask {
                    let data = try await client.readExactRangeSequential(handle: handle, offset: s.offset, length: s.length)
                    return (s.index, data)
                }
            }
            while let (doneIdx, data) = try await group.next() {
                chunks[doneIdx] = data
                if nextIdx < specs.count {
                    let s = specs[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        let d = try await client.readExactRangeSequential(handle: handle, offset: s.offset, length: s.length)
                        return (s.index, d)
                    }
                }
            }
        }

        var assembled = Data()
        assembled.reserveCapacity(length)
        for i in 0..<specs.count {
            guard let part = chunks[i] else { break }
            assembled.append(part)
            if part.count < specs[i].length {
                // Reached EOF inside chunk i
                break
            }
        }
        return assembled
    }

    private func readExactRangeSequential(handle: Data, offset: UInt64, length: Int) async throws -> Data {
        var out = Data()
        out.reserveCapacity(length)
        while out.count < length {
            try Task.checkCancellation()
            let rem = UInt32(clamping: length - out.count)
            let piece = try await readSingleChunk(handle: handle, offset: offset + UInt64(out.count), length: rem)
            if piece.isEmpty { break }
            out.append(piece)
        }
        return out
    }

    /// Opens `path`, performs pipelined range read `[offset, offset + length)`, and closes the handle.
    public func read(_ path: String, offset: UInt64, length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let handle = try await openHandle(path, flags: .read)
        do {
            let data = try await read(handle: handle, offset: offset, length: length)
            await closeHandleSilently(handle)
            return data
        } catch {
            await closeHandleSilently(handle)
            throw error
        }
    }

    public func writeSingleChunk(handle: Data, offset: UInt64, data: Data.SubSequence) async throws {
        guard !data.isEmpty else { return }
        let frame = try await sendRequest(type: Self.fxpWrite) { w in
            w.writeDataString(handle)
            w.writeUInt64(offset)
            w.writeDataSliceString(data)
        }
        try Self.expectOKStatus(frame)
    }

    /// Writes `data` to `remotePath` (creating or truncating) using pipelined `SSH_FXP_WRITE` chunks.
    public func writeData(
        _ data: Data,
        to remotePath: String,
        permissions: UInt32? = nil
    ) async throws {
        let attrs = SFTPFileAttributes(permissions: permissions)
        let handle = try await openHandle(remotePath, flags: [.write, .create, .truncate], attributes: attrs)
        do {
            try await writePipelined(handle: handle, data: data, baseOffset: 0)
            try await closeHandle(handle)
        } catch {
            await closeHandleSilently(handle)
            throw error
        }
    }

    private func writePipelined(handle: Data, data: Data, baseOffset: UInt64) async throws {
        guard !data.isEmpty else { return }
        let step = min(configuration.chunkSize, 65_536)
        struct WriteSpec: Sendable {
            let offset: UInt64
            let slice: Data
        }
        var specs: [WriteSpec] = []
        var cursor = data.startIndex
        var rel: UInt64 = 0
        while cursor < data.endIndex {
            let end = min(cursor + step, data.endIndex)
            specs.append(WriteSpec(offset: baseOffset + rel, slice: Data(data[cursor..<end])))
            rel += UInt64(end - cursor)
            cursor = end
        }

        let maxWidth = min(configuration.maxConcurrentChunks, specs.count)
        let client = self
        try await withThrowingTaskGroup(of: Void.self) { group in
            var nextIdx = 0
            for _ in 0..<maxWidth {
                let s = specs[nextIdx]
                nextIdx += 1
                group.addTask {
                    try await client.writeSingleChunk(handle: handle, offset: s.offset, data: s.slice[...])
                }
            }
            while try await group.next() != nil {
                if nextIdx < specs.count {
                    let s = specs[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        try await client.writeSingleChunk(handle: handle, offset: s.offset, data: s.slice[...])
                    }
                }
            }
        }
    }

    /// Streams `remotePath` to `localURL` using sliding-window pipelined `512 KiB` windows.
    public func download(_ remotePath: String, to localURL: URL) async throws {
        let handle = try await openHandle(remotePath, flags: .read)
        let fm = FileManager.default
        let parent = localURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        if fm.fileExists(atPath: localURL.path) {
            try fm.removeItem(at: localURL)
        }
        _ = fm.createFile(atPath: localURL.path, contents: nil)
        let localFH = try FileHandle(forWritingTo: localURL)

        do {
            defer { try? localFH.close() }
            let windowSize = configuration.chunkSize * configuration.maxConcurrentChunks
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let block = try await read(handle: handle, offset: offset, length: windowSize)
                if block.isEmpty { break }
                try localFH.write(contentsOf: block)
                offset += UInt64(block.count)
                if block.count < windowSize { break }
            }
            try localFH.close()
            await closeHandleSilently(handle)
        } catch {
            await closeHandleSilently(handle)
            try? fm.removeItem(at: localURL)
            throw error
        }
    }

    /// Streams `localURL` to `remotePath` using pipelined `512 KiB` windows without loading the entire file into RAM.
    public func upload(from localURL: URL, to remotePath: String, permissions: UInt32? = nil) async throws {
        let localFH = try FileHandle(forReadingFrom: localURL)
        defer { try? localFH.close() }

        let handle = try await openHandle(
            remotePath,
            flags: [.write, .create, .truncate],
            attributes: SFTPFileAttributes(permissions: permissions)
        )
        do {
            let windowSize = configuration.chunkSize * configuration.maxConcurrentChunks
            var offset: UInt64 = 0
            while true {
                try Task.checkCancellation()
                let chunk = try localFH.read(upToCount: windowSize) ?? Data()
                if chunk.isEmpty { break }
                try await writePipelined(handle: handle, data: chunk, baseOffset: offset)
                offset += UInt64(chunk.count)
            }
            try await closeHandle(handle)
        } catch {
            await closeHandleSilently(handle)
            throw error
        }
    }

    // MARK: - Directory & File Mutations

    public func removeFile(_ path: String) async throws {
        let frame = try await sendRequest(type: Self.fxpRemove) { w in
            w.writeString(path)
        }
        try Self.expectOKStatus(frame)
    }

    public func createDirectory(_ path: String, permissions: UInt32? = nil) async throws {
        let attrs = SFTPFileAttributes(permissions: permissions)
        let frame = try await sendRequest(type: Self.fxpMkdir) { w in
            w.writeString(path)
            attrs.encode(into: &w)
        }
        try Self.expectOKStatus(frame)
    }

    public func removeDirectory(_ path: String) async throws {
        let frame = try await sendRequest(type: Self.fxpRmdir) { w in
            w.writeString(path)
        }
        try Self.expectOKStatus(frame)
    }

    /// Renames `oldPath` to `newPath`. When `overwrite == true`, uses OpenSSH's atomic `posix-rename@openssh.com`
    /// extension when advertised, or falls back to a safe backup-swap so existing targets are never corrupted.
    public func rename(from oldPath: String, to newPath: String, overwrite: Bool = false) async throws {
        if overwrite && supportsPOSIXRename {
            let frame = try await sendRequest(type: Self.fxpExtended) { w in
                w.writeString("posix-rename@openssh.com")
                w.writeString(oldPath)
                w.writeString(newPath)
            }
            try Self.expectOKStatus(frame)
            return
        }

        do {
            try await rawRenameV3(from: oldPath, to: newPath)
        } catch let err as SFTPStatusError where overwrite && (err.code == .failure || err.code == .fileAlreadyExists) {
            // Non-OpenSSH SFTP v3 server without posix-rename@openssh.com: backup destination, move new into place, delete backup.
            let backup = "\(newPath).sftpkit-bak-\(UUID().uuidString.prefix(8))"
            try await rawRenameV3(from: newPath, to: backup)
            do {
                try await rawRenameV3(from: oldPath, to: newPath)
                try? await removeFile(backup)
            } catch {
                try? await rawRenameV3(from: backup, to: newPath)
                throw error
            }
        }
    }

    private func rawRenameV3(from oldPath: String, to newPath: String) async throws {
        let frame = try await sendRequest(type: Self.fxpRename) { w in
            w.writeString(oldPath)
            w.writeString(newPath)
        }
        try Self.expectOKStatus(frame)
    }

    // MARK: - Response Decoders

    static func parseStatus(_ frame: Data) throws -> SFTPStatusError {
        var r = SSHReader(data: frame)
        let t = try r.readByte()
        guard t == fxpStatus else {
            throw SFTPError.protocolError("Expected SSH_FXP_STATUS (101), got \(t)")
        }
        _ = try r.readUInt32() // reqID
        let rawCode = try r.readUInt32()
        let msg = (try? r.readString(maxLength: 8192)) ?? ""
        let lang = (try? r.readString(maxLength: 256)) ?? "en"
        return SFTPStatusError(
            code: SFTPStatusCode(wireValue: rawCode),
            rawStatusCode: rawCode,
            message: msg,
            languageTag: lang
        )
    }

    static func expectOKStatus(_ frame: Data) throws {
        let status = try parseStatus(frame)
        if status.code != .ok {
            throw status
        }
    }

    static func decodeHandleResponse(_ frame: Data) throws -> Data {
        let t = frame[frame.startIndex]
        if t == fxpStatus {
            throw try parseStatus(frame)
        }
        guard t == fxpHandle else {
            throw SFTPError.protocolError("Expected SSH_FXP_HANDLE (102), got \(t)")
        }
        var r = SSHReader(data: frame)
        _ = try r.readByte()
        _ = try r.readUInt32()
        return try r.readDataString(maxLength: 4096)
    }

    static func decodeAttrsResponse(_ frame: Data) throws -> SFTPFileAttributes {
        let t = frame[frame.startIndex]
        if t == fxpStatus {
            throw try parseStatus(frame)
        }
        guard t == fxpAttrs else {
            throw SFTPError.protocolError("Expected SSH_FXP_ATTRS (105), got \(t)")
        }
        var r = SSHReader(data: frame)
        _ = try r.readByte()
        _ = try r.readUInt32()
        return try SFTPFileAttributes.decode(from: &r)
    }

    static func decodeNameResponse(_ frame: Data) throws -> [SFTPDirectoryEntry] {
        let t = frame[frame.startIndex]
        if t == fxpStatus {
            throw try parseStatus(frame)
        }
        guard t == fxpName else {
            throw SFTPError.protocolError("Expected SSH_FXP_NAME (104), got \(t)")
        }
        var r = SSHReader(data: frame)
        _ = try r.readByte()
        _ = try r.readUInt32()
        let count = Int(try r.readUInt32())
        guard count >= 0, count <= 100_000 else {
            throw SFTPError.protocolError("Unreasonable SSH_FXP_NAME count \(count)")
        }
        var entries: [SFTPDirectoryEntry] = []
        entries.reserveCapacity(min(count, 1024))
        for _ in 0..<count {
            let filename = try r.readString(maxLength: 4096)
            let longname = try r.readString(maxLength: 8192)
            let attrs = try SFTPFileAttributes.decode(from: &r)
            entries.append(SFTPDirectoryEntry(filename: filename, longname: longname, attributes: attrs))
        }
        return entries
    }
}
