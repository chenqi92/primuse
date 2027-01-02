import Foundation

extension SMBClient {
    // MARK: - Directories, Writing, Streaming Upload/Download, Move, Delete, Server-Side Copy, Change Notify

    public func createDirectory(share: String, path: String, withIntermediateDirectories: Bool = true) async throws {
        let clean = SMBTreeOperations.normalizePath(path)
        guard !clean.isEmpty else { return }

        if withIntermediateDirectories {
            let parts = clean.split(separator: "\\")
            var running = ""
            for (idx, part) in parts.enumerated() {
                running += (running.isEmpty ? "" : "\\") + part
                let isLeaf = (idx == parts.count - 1)
                do {
                    try await createSingleDirectory(share: share, normalizedPath: running, openIfExisting: !isLeaf)
                } catch let err as SMBError {
                    if case .serverStatus(.objectNameCollision, _) = err { continue }
                    throw err
                }
            }
        } else {
            try await createSingleDirectory(share: share, normalizedPath: clean, openIfExisting: false)
        }
    }

    private func createSingleDirectory(share: String, normalizedPath: String, openIfExisting: Bool) async throws {
        try await withShareRetry(share: share) { conn, treeID, _ in
            let createBody = SMBTreeOperations.buildCreateBody(
                path: normalizedPath,
                desiredAccess: SMBTreeOperations.fileListDirectory | SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
                fileAttributes: SMBTreeOperations.attrDirectory,
                disposition: openIfExisting ? SMBTreeOperations.openIf : SMBTreeOperations.create,
                createOptions: SMBTreeOperations.directoryFile
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let fid = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).fileID
            let closeBody = SMBTreeOperations.buildCloseBody(fileID: fid)
            _ = try? await conn.sendSingle(
                SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
            )
        }
    }

    public func writeFile(
        share: String,
        path: String,
        data: Data,
        createIntermediateDirectories: Bool = true,
        atomic: Bool = false,
        progress: (@Sendable (Int64) -> Void)? = nil
    ) async throws {
        let normalized = SMBTreeOperations.normalizePath(path)
        if createIntermediateDirectories {
            let parentParts = normalized.split(separator: "\\").dropLast()
            if !parentParts.isEmpty {
                try await createDirectory(share: share, path: parentParts.joined(separator: "\\"), withIntermediateDirectories: true)
            }
        }

        if atomic {
            let tempPath = "\(normalized).smbkit-\(UUID().uuidString.prefix(8)).tmp"
            do {
                try await writeDirect(share: share, path: tempPath, data: data, progress: progress)
                try await moveItem(share: share, from: tempPath, to: normalized, overwrite: true)
            } catch {
                try? await removeItem(share: share, path: tempPath, recursive: false)
                throw error
            }
        } else {
            try await writeDirect(share: share, path: normalized, data: data, progress: progress)
        }
    }

    private func writeDirect(
        share: String,
        path: String,
        data: Data,
        progress: (@Sendable (Int64) -> Void)?
    ) async throws {
        try await withShareRetry(share: share) { conn, treeID, info in
            let createBody = SMBTreeOperations.buildCreateBody(
                path: path,
                desiredAccess: SMBTreeOperations.genericWriteAccess | SMBTreeOperations.genericReadAccess,
                fileAttributes: SMBTreeOperations.attrNormal,
                disposition: SMBTreeOperations.overwriteIf,
                createOptions: SMBTreeOperations.nonDirectoryFile
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let fid = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).fileID
            defer {
                let closeBody = SMBTreeOperations.buildCloseBody(fileID: fid)
                Task {
                    _ = try? await conn.sendSingle(
                        SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
                    )
                }
            }

            guard !data.isEmpty else {
                progress?(0)
                return
            }

            let maxWrite = info.dialect == .v2_0_2
                ? min(65_536, Int(info.maxWriteSize))
                : min(self.configuration.preferredChunkSize, Int(info.maxWriteSize))

            var slices: [(offset: UInt64, chunk: Data)] = []
            var cursor = 0
            while cursor < data.count {
                let step = min(maxWrite, data.count - cursor)
                let slice = Data(data[(data.startIndex + cursor)..<(data.startIndex + cursor + step)])
                slices.append((UInt64(cursor), slice))
                cursor += step
            }

            let maxInFlight = min(self.configuration.maxPipelineConcurrency, slices.count)
            let writtenTotal = try await withThrowingTaskGroup(of: Int.self) { group in
                var nextIdx = 0
                for _ in 0..<maxInFlight {
                    let s = slices[nextIdx]
                    nextIdx += 1
                    group.addTask {
                        try await Self.writeFullSlice(
                            connection: conn,
                            treeID: treeID,
                            fileID: fid,
                            offset: s.offset,
                            data: s.chunk
                        )
                    }
                }
                var total: Int64 = 0
                while let count = try await group.next() {
                    total += Int64(count)
                    progress?(total)
                    if nextIdx < slices.count {
                        let s = slices[nextIdx]
                        nextIdx += 1
                        group.addTask {
                            try await Self.writeFullSlice(
                                connection: conn,
                                treeID: treeID,
                                fileID: fid,
                                offset: s.offset,
                                data: s.chunk
                            )
                        }
                    }
                }
                return total
            }
            guard writtenTotal == Int64(data.count) else {
                throw SMBError.protocolViolation("SMB2_WRITE completed \(writtenTotal) of \(data.count) bytes")
            }

            let flushBody = SMBTreeOperations.buildFlushBody(fileID: fid)
            _ = try? await conn.sendSingle(
                SMBPendingRequestSpec(command: .flush, treeID: treeID, body: flushBody, expectedMaxResponsePayload: 128)
            )
        }
    }

    private static func writeFullSlice(
        connection: SMBConnection,
        treeID: UInt32,
        fileID: SMBFileID,
        offset: UInt64,
        data: Data
    ) async throws -> Int {
        guard !data.isEmpty else { return 0 }
        var writtenTotal = 0
        while writtenTotal < data.count {
            try Task.checkCancellation()
            let remaining = data[(data.startIndex + writtenTotal)..<data.endIndex]
            let wBody = SMBTreeOperations.buildWriteBody(
                fileID: fileID,
                offset: offset + UInt64(writtenTotal),
                data: Data(remaining)
            )
            let wResp = try await connection.sendSingle(
                SMBPendingRequestSpec(command: .write, treeID: treeID, body: wBody, expectedMaxResponsePayload: 128)
            )
            guard wResp.header.status.isSuccess else {
                throw SMBError.serverStatus(wResp.header.status, command: .write)
            }
            let written = try SMBTreeOperations.parseWriteResponse(wResp.rawPDU)
            guard written > 0, written <= remaining.count else {
                throw SMBError.protocolViolation(
                    "SMB2_WRITE reported invalid byte count \(written) for \(remaining.count) remaining bytes"
                )
            }
            writtenTotal += written
        }
        return writtenTotal
    }

    /// Streams a local file of arbitrary size to an SMB share using bounded memory (`maxPipelineConcurrency * chunkSize`).
    public func uploadFile(
        from localURL: URL,
        share: String,
        path: String,
        overwrite: Bool = true,
        createIntermediateDirectories: Bool = false,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let normalized = SMBTreeOperations.normalizePath(path)
        if createIntermediateDirectories {
            let parentParts = normalized.split(separator: "\\").dropLast()
            if !parentParts.isEmpty {
                try await createDirectory(share: share, path: parentParts.joined(separator: "\\"), withIntermediateDirectories: true)
            }
        }

        let resourceValues = try localURL.resourceValues(forKeys: [.fileSizeKey])
        let totalSize = Int64(resourceValues.fileSize ?? 0)

        try await withShareRetry(share: share) { conn, treeID, info in
            let handle = try FileHandle(forReadingFrom: localURL)
            defer { try? handle.close() }

            let createBody = SMBTreeOperations.buildCreateBody(
                path: normalized,
                desiredAccess: SMBTreeOperations.genericWriteAccess | SMBTreeOperations.genericReadAccess,
                fileAttributes: SMBTreeOperations.attrNormal,
                disposition: overwrite ? SMBTreeOperations.overwriteIf : SMBTreeOperations.create,
                createOptions: SMBTreeOperations.nonDirectoryFile
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let fid = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).fileID
            defer {
                let closeBody = SMBTreeOperations.buildCloseBody(fileID: fid)
                Task {
                    _ = try? await conn.sendSingle(
                        SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
                    )
                }
            }

            let maxWrite = info.dialect == .v2_0_2
                ? min(65_536, Int(info.maxWriteSize))
                : min(self.configuration.preferredChunkSize, Int(info.maxWriteSize))
            let maxInFlight = self.configuration.maxPipelineConcurrency

            func readNextChunk(from fh: FileHandle, currentOffset: inout UInt64) throws -> (offset: UInt64, data: Data)? {
                guard let chunk = try fh.read(upToCount: maxWrite), !chunk.isEmpty else {
                    return nil
                }
                let off = currentOffset
                currentOffset += UInt64(chunk.count)
                return (off, chunk)
            }

            var readCursor: UInt64 = 0
            var reachedEOF = false
            var writtenTotal: Int64 = 0

            try await withThrowingTaskGroup(of: Int.self) { group in
                for _ in 0..<maxInFlight {
                    guard let next = try readNextChunk(from: handle, currentOffset: &readCursor) else {
                        reachedEOF = true
                        break
                    }
                    group.addTask {
                        try await Self.writeFullSlice(
                            connection: conn,
                            treeID: treeID,
                            fileID: fid,
                            offset: next.offset,
                            data: next.data
                        )
                    }
                }

                while let count = try await group.next() {
                    try Task.checkCancellation()
                    writtenTotal += Int64(count)
                    progress?(writtenTotal, max(totalSize, writtenTotal))

                    if !reachedEOF {
                        if let next = try readNextChunk(from: handle, currentOffset: &readCursor) {
                            group.addTask {
                                try await Self.writeFullSlice(
                                    connection: conn,
                                    treeID: treeID,
                                    fileID: fid,
                                    offset: next.offset,
                                    data: next.data
                                )
                            }
                        } else {
                            reachedEOF = true
                        }
                    }
                }
            }

            if writtenTotal == 0 {
                progress?(0, totalSize)
            }

            let flushBody = SMBTreeOperations.buildFlushBody(fileID: fid)
            _ = try? await conn.sendSingle(
                SMBPendingRequestSpec(command: .flush, treeID: treeID, body: flushBody, expectedMaxResponsePayload: 128)
            )
        }
    }

    public func downloadFile(
        share: String,
        path: String,
        to localURL: URL,
        progress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws {
        let reader = try await openReader(share: share, path: path)
        defer { Task { await reader.close() } }
        let total = await reader.fileSize

        let fm = FileManager.default
        try fm.createDirectory(at: localURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stagingURL = localURL.deletingLastPathComponent()
            .appendingPathComponent(".\(localURL.lastPathComponent).\(UUID().uuidString.prefix(8)).part")
        fm.createFile(atPath: stagingURL.path, contents: nil)
        let handle = try FileHandle(forWritingTo: stagingURL)

        do {
            let windowSize = 4 * 1_048_576 // 4 MiB streaming window
            var offset: Int64 = 0
            while offset < total {
                try Task.checkCancellation()
                let step = Int(min(Int64(windowSize), total - offset))
                let chunk = try await reader.read(offset: offset, length: step)
                guard !chunk.isEmpty else {
                    throw SMBError.protocolViolation(
                        "Truncated SMB download for '\(path)': received \(offset) of \(total) bytes"
                    )
                }
                try handle.write(contentsOf: chunk)
                offset += Int64(chunk.count)
                progress?(offset, total)
            }
            guard offset == total else {
                throw SMBError.protocolViolation(
                    "Truncated SMB download for '\(path)': received \(offset) of \(total) bytes"
                )
            }
            if total == 0 {
                progress?(0, 0)
            }
            try handle.synchronize()
            try handle.close()
            if fm.fileExists(atPath: localURL.path) {
                _ = try fm.replaceItemAt(localURL, withItemAt: stagingURL)
            } else {
                try fm.moveItem(at: stagingURL, to: localURL)
            }
        } catch {
            try? handle.close()
            try? fm.removeItem(at: stagingURL)
            throw error
        }
    }

    public func moveItem(share: String, from sourcePath: String, to destinationPath: String, overwrite: Bool = true) async throws {
        _ = try await moveIdentifiedItem(share: share, from: sourcePath, to: destinationPath, overwrite: overwrite)
    }

    /// Moves only the item with exactly this name; the other spelling of "é" can be a different one (see `removeItem`).
    /// Returns what the moved item looked like, read from the very handle that was renamed.
    ///
    /// The rename is sent once. When its answer is lost, both names are looked at, read-only: the old one gone and the same item
    /// under the new one means that it was done. Anything else throws `.fileClosed`: not known, and a second rename could move
    /// whatever has that name by then.
    public func moveIdentifiedItem(
        share: String, from sourcePath: String, to destinationPath: String, overwrite: Bool = true
    ) async throws -> SMBFileAttributes {
        let (item, status) = try await moveExactItem(share: share, from: sourcePath, to: destinationPath, overwrite: overwrite)
        if status.isSuccess { return item }
        if status == .fileClosed {
            do {
                _ = try await attributesOfExactPath(share: share, path: sourcePath, checkAAPL: false)
            } catch where Self.isMissingName(error) {
                if let found = try? await attributesOfExactPath(share: share, path: destinationPath, checkAAPL: false),
                   Self.isSameItem(found, item) { return item }
            } catch {}
        }
        throw SMBError.serverStatus(status, command: .setInfo)
    }

    /// Creation time is left out on purpose: Windows gives a file the creation time of the one that just had its name.
    private nonisolated static func isSameItem(_ lhs: SMBFileAttributes, _ rhs: SMBFileAttributes) -> Bool {
        lhs.isDirectory == rhs.isDirectory && lhs.size == rhs.size && lhs.modificationDate == rhs.modificationDate
    }

    private func moveExactItem(
        share: String, from sourcePath: String, to destinationPath: String, overwrite: Bool
    ) async throws -> (item: SMBFileAttributes, status: NTStatus) {
        try await withShareRetry(share: share) { conn, treeID, _ in
            let createBody = SMBTreeOperations.buildCreateBody(
                path: sourcePath,
                desiredAccess: SMBTreeOperations.deleteAccess | SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
                fileAttributes: 0,
                disposition: SMBTreeOperations.open
            )
            let cResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
            )
            guard cResp.header.status.isSuccess else {
                throw SMBError.serverStatus(cResp.header.status, command: .create)
            }
            let opened = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU)
            let fid = opened.fileID
            defer {
                let closeBody = SMBTreeOperations.buildCloseBody(fileID: fid)
                Task {
                    _ = try? await conn.sendSingle(
                        SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128)
                    )
                }
            }

            let renameBuf = SMBTreeOperations.buildRenameInfoBuffer(targetPath: destinationPath, replaceIfExists: overwrite)
            let setBody = SMBTreeOperations.buildSetInfoBody(
                fileID: fid,
                fileInfoClass: 0x0A, // FileRenameInformation
                buffer: renameBuf
            )
            let renamed = try await self.finalStatus(
                of: SMBPendingRequestSpec(command: .setInfo, treeID: treeID, body: setBody, expectedMaxResponsePayload: 128), on: conn
            )
            guard overwrite, [.objectNameCollision, .accessDenied, .invalidParameter].contains(renamed) else {
                return (opened.attributes, renamed)
            }
            try? await self.deleteSingleItem(connection: conn, treeID: treeID, path: destinationPath)
            let retryBuf = SMBTreeOperations.buildRenameInfoBuffer(targetPath: destinationPath, replaceIfExists: false)
            let retryBody = SMBTreeOperations.buildSetInfoBody(fileID: fid, fileInfoClass: 0x0A, buffer: retryBuf)
            let replaced = try await self.finalStatus(
                of: SMBPendingRequestSpec(command: .setInfo, treeID: treeID, body: retryBody, expectedMaxResponsePayload: 128), on: conn
            )
            return (opened.attributes, replaced)
        }
    }

    /// Deletes only the exact name. "é" as one character and as "e" plus an accent can name two different items, so the other
    /// spelling is never opened for deletion, and a folder's contents are only taken from that very folder.
    ///
    /// When the name is missing but the other spelling is there (or cannot be ruled out), the error is not "name not found":
    /// the item may well still exist, so nobody may take it for already deleted.
    public func removeItem(share: String, path: String, recursive: Bool = false) async throws {
        do {
            try await removeExactItem(share: share, path: path, recursive: recursive)
        } catch where Self.isMissingName(error) {
            guard let other = Self.alternateFileName(in: path) else { throw error }
            do {
                _ = try await attributesOfExactPath(share: share, path: other, checkAAPL: false)
            } catch let look where Self.isMissingName(look) {
                throw error
            }
            throw SMBError.serverStatus(.objectPathNotFound, command: .create)
        }
    }

    /// The open itself was told that this name is not in its folder. "Path not found" means the folder or share is not there.
    private nonisolated static func isMissingName(_ error: any Error) -> Bool {
        guard case SMBError.serverStatus(let status, command: .create) = error else { return false }
        return status == .objectNameNotFound || status == .noSuchFile
    }

    private func removeExactItem(share: String, path: String, recursive: Bool) async throws {
        if recursive, try await attributesOfExactPath(share: share, path: path, checkAAPL: false).isDirectory {
            for child in try await listDirectoryExactPath(share: share, path: path, pattern: "*") {
                try await removeExactItem(share: share, path: child.path, recursive: child.isDirectory)
            }
        }
        try await withShareRetry(share: share) { conn, treeID, _ in
            try await self.deleteSingleItem(connection: conn, treeID: treeID, path: path)
        }
    }

    private func deleteSingleItem(connection: SMBConnection, treeID: UInt32, path: String) async throws {
        let createBody = SMBTreeOperations.buildCreateBody(
            path: path,
            desiredAccess: SMBTreeOperations.deleteAccess | SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
            fileAttributes: 0,
            disposition: SMBTreeOperations.open
        )
        let cResp = try await connection.sendSingle(
            SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
        )
        guard cResp.header.status.isSuccess else {
            throw SMBError.serverStatus(cResp.header.status, command: .create)
        }
        let fid = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).fileID

        let setBody = SMBTreeOperations.buildSetInfoBody(
            fileID: fid,
            fileInfoClass: 0x0D, // FileDispositionInformation
            buffer: SMBTreeOperations.buildDispositionDeleteBuffer()
        )
        let marked = try await finalStatus(
            of: SMBPendingRequestSpec(command: .setInfo, treeID: treeID, body: setBody, expectedMaxResponsePayload: 128), on: connection
        )
        let closeBody = SMBTreeOperations.buildCloseBody(fileID: fid)
        let closed = marked == .fileClosed ? marked : try await finalStatus(
            of: SMBPendingRequestSpec(command: .close, treeID: treeID, body: closeBody, expectedMaxResponsePayload: 128), on: connection
        )
        guard marked.isSuccess else { throw SMBError.serverStatus(marked, command: .setInfo) }
        // The server removes the file when it is closed, and this is where it says that it could not.
        guard closed.isSuccess else { throw SMBError.serverStatus(closed, command: .close) }
    }

    /// The file is open by now. A lost answer does not say whether the change took effect, so it must not look like a dropped
    /// session, which would run the whole delete or move again: the same name may then be an empty mount, read as "already gone".
    private func finalStatus(of spec: SMBPendingRequestSpec, on connection: SMBConnection) async throws -> NTStatus {
        do {
            let status = try await connection.sendSingle(spec).header.status
            return status.isTransientSessionDrop ? .fileClosed : status
        } catch {
            try Task.checkCancellation()
            return .fileClosed
        }
    }

    /// Server-side zero-network copy via `FSCTL_SRV_REQUEST_RESUME_KEY` + `FSCTL_SRV_COPYCHUNK_WRITE`,
    /// falling back transparently to pipelined client copy when a minimal server does not implement `COPYCHUNK`.
    @discardableResult
    public func copyItem(share: String, from sourcePath: String, to destinationPath: String, overwrite: Bool = true) async throws -> Bool {
        do {
            try await withUnicodePathFallback(path: sourcePath) { candidateSource in
                try await self.serverSideCopyChunk(share: share, from: candidateSource, to: destinationPath, overwrite: overwrite)
            }
            return true
        } catch let err as SMBError {
            if case .serverStatus(let st, _) = err,
               st == .notSupported || st == .invalidDeviceRequest || st == .invalidParameter {
                let bytes = try await readFile(share: share, path: sourcePath)
                try await writeFile(share: share, path: destinationPath, data: bytes, atomic: false)
                return false
            }
            throw err
        }
    }

    private func serverSideCopyChunk(share: String, from sourcePath: String, to destinationPath: String, overwrite: Bool) async throws {
        try await withShareRetry(share: share) { conn, treeID, _ in
            let srcCreate = SMBTreeOperations.buildCreateBody(
                path: sourcePath,
                desiredAccess: SMBTreeOperations.genericReadAccess,
                disposition: SMBTreeOperations.open,
                createOptions: SMBTreeOperations.nonDirectoryFile
            )
            let srcResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: srcCreate, expectedMaxResponsePayload: 256)
            )
            guard srcResp.header.status.isSuccess else {
                throw SMBError.serverStatus(srcResp.header.status, command: .create)
            }
            let srcOpened = try SMBTreeOperations.parseCreateResponse(srcResp.rawPDU)
            defer {
                let cb = SMBTreeOperations.buildCloseBody(fileID: srcOpened.fileID)
                Task { _ = try? await conn.sendSingle(SMBPendingRequestSpec(command: .close, treeID: treeID, body: cb, expectedMaxResponsePayload: 128)) }
            }

            let rkReq = SMBTreeOperations.buildIOCTLBody(
                ctlCode: 0x0014_0078,
                fileID: srcOpened.fileID,
                input: Data(),
                maxOutputResponse: 64
            )
            let rkResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .ioctl, treeID: treeID, body: rkReq, expectedMaxResponsePayload: 128)
            )
            guard rkResp.header.status.isSuccess else {
                throw SMBError.serverStatus(rkResp.header.status, command: .ioctl)
            }
            let rkOut = try SMBTreeOperations.parseIOCTLResponse(rkResp.rawPDU)
            guard rkOut.count >= 24 else {
                throw SMBError.malformedPacket("SRV_REQUEST_RESUME_KEY returned \(rkOut.count) bytes (<24)")
            }
            let resumeKey = Data(rkOut.prefix(24))

            let dstCreate = SMBTreeOperations.buildCreateBody(
                path: destinationPath,
                desiredAccess: SMBTreeOperations.genericWriteAccess | SMBTreeOperations.genericReadAccess,
                disposition: overwrite ? SMBTreeOperations.overwriteIf : SMBTreeOperations.create,
                createOptions: SMBTreeOperations.nonDirectoryFile
            )
            let dstResp = try await conn.sendSingle(
                SMBPendingRequestSpec(command: .create, treeID: treeID, body: dstCreate, expectedMaxResponsePayload: 256)
            )
            guard dstResp.header.status.isSuccess else {
                throw SMBError.serverStatus(dstResp.header.status, command: .create)
            }
            let dstID = try SMBTreeOperations.parseCreateResponse(dstResp.rawPDU).fileID
            defer {
                let cb = SMBTreeOperations.buildCloseBody(fileID: dstID)
                Task { _ = try? await conn.sendSingle(SMBPendingRequestSpec(command: .close, treeID: treeID, body: cb, expectedMaxResponsePayload: 128)) }
            }

            let totalSize = srcOpened.attributes.size
            guard totalSize > 0 else { return }

            let maxPerChunk: Int64 = 1_048_576
            let maxChunksPerCall = 16
            var offset: Int64 = 0
            while offset < totalSize {
                var chunks: [(off: UInt64, len: UInt32)] = []
                while offset < totalSize && chunks.count < maxChunksPerCall {
                    let step = min(maxPerChunk, totalSize - offset)
                    chunks.append((UInt64(offset), UInt32(step)))
                    offset += step
                }
                var copyIn = BinaryWriter(capacity: 32 + chunks.count * 24)
                copyIn.writeBytes(resumeKey)
                copyIn.writeUInt32LE(UInt32(chunks.count))
                copyIn.writeUInt32LE(0)
                for c in chunks {
                    copyIn.writeUInt64LE(c.off)
                    copyIn.writeUInt64LE(c.off)
                    copyIn.writeUInt32LE(c.len)
                    copyIn.writeUInt32LE(0)
                }
                let ccReq = SMBTreeOperations.buildIOCTLBody(
                    ctlCode: 0x0014_80F2,
                    fileID: dstID,
                    input: copyIn.data,
                    maxOutputResponse: 64
                )
                let ccResp = try await conn.sendSingle(
                    SMBPendingRequestSpec(command: .ioctl, treeID: treeID, body: ccReq, expectedMaxResponsePayload: 128)
                )
                guard ccResp.header.status.isSuccess else {
                    throw SMBError.serverStatus(ccResp.header.status, command: .ioctl)
                }
            }
        }
    }

    // MARK: - Real-Time Directory Change Notification (`SMB2_CHANGE_NOTIFY` + Structured `SMB2_CANCEL`)

    public func waitForNextDirectoryChange(
        share: String,
        path: String = "",
        watchSubtree: Bool = true
    ) async throws -> [SMBChangeEvent] {
        let (conn, treeID, _) = try await resolveShareContext(share: share)
        let createBody = SMBTreeOperations.buildCreateBody(
            path: path,
            desiredAccess: SMBTreeOperations.fileListDirectory | SMBTreeOperations.fileReadAttributes | SMBTreeOperations.synchronize,
            fileAttributes: SMBTreeOperations.attrDirectory,
            disposition: SMBTreeOperations.open,
            createOptions: SMBTreeOperations.directoryFile
        )
        let cResp = try await conn.sendSingle(
            SMBPendingRequestSpec(command: .create, treeID: treeID, body: createBody, expectedMaxResponsePayload: 256)
        )
        guard cResp.header.status.isSuccess else {
            throw SMBError.serverStatus(cResp.header.status, command: .create)
        }
        let dirID = try SMBTreeOperations.parseCreateResponse(cResp.rawPDU).fileID
        defer {
            let cb = SMBTreeOperations.buildCloseBody(fileID: dirID)
            Task { _ = try? await conn.sendSingle(SMBPendingRequestSpec(command: .close, treeID: treeID, body: cb, expectedMaxResponsePayload: 128)) }
        }

        let notifyBody = SMBTreeOperations.buildChangeNotifyBody(fileID: dirID, watchTree: watchSubtree)
        let nResp = try await conn.sendSingle(
            SMBPendingRequestSpec(command: .changeNotify, treeID: treeID, body: notifyBody, expectedMaxResponsePayload: 65_536)
        )
        if nResp.header.status == .cancelled {
            throw SMBError.cancelled
        }
        if nResp.header.status == .notifyEnumDir {
            return [SMBChangeEvent(action: .modified, relativePath: "")]
        }
        guard nResp.header.status.isSuccess else {
            throw SMBError.serverStatus(nResp.header.status, command: .changeNotify)
        }
        return try SMBTreeOperations.parseChangeNotifyResponse(nResp.rawPDU)
    }
}
