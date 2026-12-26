import Darwin
import Foundation

extension LocalFileSource {
    nonisolated static func defaultExclusiveRenameSyscall(
        _ fromPath: UnsafePointer<CChar>,
        _ toPath: UnsafePointer<CChar>
    ) -> Int32 {
        renameatx_np(AT_FDCWD, fromPath, AT_FDCWD, toPath, UInt32(RENAME_EXCL))
    }

    nonisolated static func defaultLinkSyscall(
        _ fromPath: UnsafePointer<CChar>,
        _ toPath: UnsafePointer<CChar>
    ) -> Int32 {
        link(fromPath, toPath)
    }

    /// Renames `source` to `destination` without replacing an existing item.
    ///
    /// Uses `renameatx_np(..., RENAME_EXCL)` on filesystems that support it (APFS/HFS+).
    /// External exFAT/FAT32 volumes and SMB/NFS mounts return `ENOTSUP` (POSIX 45);
    /// cross-volume moves return `EXDEV`. In those cases we verify `destination` does not
    /// already exist and fall back cleanly to `link` + `unlink` (regular files where hard
    /// links work) or `FileManager.moveItem` (directories, non-hardlink volumes, or `EXDEV`).
    nonisolated static func exclusiveRename(
        from source: URL,
        to destination: URL,
        isDirectory: Bool = false,
        renameImpl: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32 = defaultExclusiveRenameSyscall,
        linkImpl: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32 = defaultLinkSyscall
    ) throws {
        let status = source.path.withCString { fromPath in
            destination.path.withCString { toPath in
                renameImpl(fromPath, toPath)
            }
        }
        if status == 0 { return }
        let code = errno
        if code == EEXIST {
            throw POSIXError(.EEXIST)
        }
        let fallbackErrors: Set<Int32> = [ENOTSUP, EOPNOTSUPP, ENOSYS, EINVAL, EXDEV]
        guard fallbackErrors.contains(code) else {
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try fallbackExclusiveMove(
            from: source,
            to: destination,
            isDirectory: isDirectory,
            crossDevice: code == EXDEV,
            linkImpl: linkImpl
        )
    }

    nonisolated static func exclusiveRenameMappingConflict(
        from source: URL,
        to destination: URL,
        isDirectory: Bool = false
    ) throws {
        do {
            try exclusiveRename(from: source, to: destination, isDirectory: isDirectory)
        } catch let error as POSIXError where error.code == .EEXIST {
            throw SourceFolderMutationError.destinationExists
        }
    }

    private nonisolated static func fallbackExclusiveMove(
        from source: URL,
        to destination: URL,
        isDirectory: Bool,
        crossDevice: Bool,
        linkImpl: (UnsafePointer<CChar>, UnsafePointer<CChar>) -> Int32
    ) throws {
        var sourceStat = stat()
        guard lstat(source.path, &sourceStat) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        var destStat = stat()
        if lstat(destination.path, &destStat) == 0 {
            if !crossDevice,
               sourceStat.st_dev == destStat.st_dev,
               sourceStat.st_ino == destStat.st_ino,
               sourceStat.st_ino != 0 {
                let status = source.path.withCString { fromPath in
                    destination.path.withCString { toPath in
                        Darwin.rename(fromPath, toPath)
                    }
                }
                if status == 0 { return }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            throw POSIXError(.EEXIST)
        } else if FileManager.default.fileExists(atPath: destination.path) {
            throw POSIXError(.EEXIST)
        }
        let sourceIsDirectory = isDirectory || ((sourceStat.st_mode & S_IFMT) == S_IFDIR)

        if !sourceIsDirectory && !crossDevice {
            let linkStatus = source.path.withCString { fromPath in
                destination.path.withCString { toPath in
                    linkImpl(fromPath, toPath)
                }
            }
            if linkStatus == 0 {
                let unlinkStatus = source.path.withCString { unlink($0) }
                if unlinkStatus == 0 { return }
                let unlinkErr = errno
                destination.path.withCString { _ = unlink($0) }
                throw POSIXError(POSIXErrorCode(rawValue: unlinkErr) ?? .EIO)
            }
            let linkErr = errno
            if linkErr == EEXIST {
                throw POSIXError(.EEXIST)
            }
            let unsupportedHardLinkErrors: Set<Int32> = [
                ENOTSUP, EOPNOTSUPP, ENOSYS, EPERM, EACCES, EXDEV, EMLINK, EINVAL,
            ]
            guard unsupportedHardLinkErrors.contains(linkErr) else {
                throw POSIXError(POSIXErrorCode(rawValue: linkErr) ?? .EIO)
            }
        }

        guard !pathExists(destination) else {
            throw POSIXError(.EEXIST)
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            throw POSIXError(.EEXIST)
        } catch let error as NSError
            where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
            throw POSIXError(.EEXIST)
        }
    }

    private nonisolated static func pathExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 || FileManager.default.fileExists(atPath: url.path)
    }
}
