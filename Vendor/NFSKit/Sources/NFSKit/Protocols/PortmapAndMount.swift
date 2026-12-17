import Darwin
import Foundation

/// RFC 1833 Portmapper v2 (`rpcbind`, Program 100000, Version 2, Port 111) client.
public enum PortmapClient {
    public static let program: UInt32 = 100_000
    public static let version: UInt32 = 2
    public static let defaultPort: UInt16 = 111
    public static let procGetPort: UInt32 = 3
    public static let ipProtoTCP: UInt32 = 6

    public static func getTCPPort(
        host: String,
        portmapPort: UInt16 = defaultPort,
        targetProgram: UInt32,
        targetVersion: UInt32,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws -> UInt16 {
        let rpc = NFSRPCConnection(transport: transportFactory(host, portmapPort))
        do {
            var args = XDRWriter(capacity: 16)
            args.writeUInt32(targetProgram)
            args.writeUInt32(targetVersion)
            args.writeUInt32(ipProtoTCP)
            args.writeUInt32(0)

            let reply = try await rpc.call(
                program: program,
                version: version,
                procedure: procGetPort,
                auth: nil,
                arguments: args.data,
                timeout: timeout
            )
            await rpc.close()
            var reader = XDRReader(data: reply)
            let resolved = try reader.readUInt32()
            guard resolved > 0, resolved <= 65_535 else {
                throw NFSError.transportError(
                    "RPC program \(targetProgram) v\(targetVersion) is not registered on \(host)",
                    posixCode: ECONNREFUSED
                )
            }
            return UInt16(resolved)
        } catch {
            await rpc.close()
            throw error
        }
    }
}

/// RFC 1813 Appendix I MOUNT v3 (`Program 100005`, `Version 3`) client.
public enum MountV3Client {
    public static let program: UInt32 = 100_005
    public static let version: UInt32 = 3

    public static let procMnt: UInt32 = 1
    public static let procUmnt: UInt32 = 3
    public static let procExport: UInt32 = 5

    public static func listExports(
        host: String,
        mountPort: UInt16? = nil,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws -> [String] {
        let port: UInt16
        if let mountPort, mountPort > 0 {
            port = mountPort
        } else {
            port = try await PortmapClient.getTCPPort(
                host: host,
                targetProgram: program,
                targetVersion: version,
                timeout: timeout,
                transportFactory: transportFactory
            )
        }

        let rpc = NFSRPCConnection(transport: transportFactory(host, port))
        do {
            let reply = try await rpc.call(
                program: program,
                version: version,
                procedure: procExport,
                auth: RPCUnixAuth(),
                arguments: Data(),
                timeout: timeout
            )
            await rpc.close()

            var reader = XDRReader(data: reply)
            var exports: [String] = []
            while try reader.readBool() {
                let dirPath = try reader.readString(maxLength: 1024)
                exports.append(dirPath)
                // Skip groups linked list (`groupnode *ex_groups`)
                while try reader.readBool() {
                    _ = try reader.readString(maxLength: 256)
                }
            }
            return exports
        } catch {
            await rpc.close()
            throw error
        }
    }

    public static func mount(
        host: String,
        mountPort: UInt16,
        exportPath: String,
        auth: RPCUnixAuth,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async throws -> Data {
        let rpc = NFSRPCConnection(transport: transportFactory(host, mountPort))
        do {
            var args = XDRWriter(capacity: 128)
            args.writeString(exportPath)
            let reply = try await rpc.call(
                program: program,
                version: version,
                procedure: procMnt,
                auth: auth,
                arguments: args.data,
                timeout: timeout
            )
            await rpc.close()

            var reader = XDRReader(data: reply)
            let status = try reader.readUInt32()
            guard status == 0 else {
                throw NFSError.mountStatus(status, detail: "mount \(exportPath) on \(host)")
            }
            let rootFH = try reader.readOpaque(maxLength: 64)
            // Ignore auth_flavors<>; AUTH_UNIX is already used
            return rootFH
        } catch {
            await rpc.close()
            throw error
        }
    }

    public static func unmount(
        host: String,
        mountPort: UInt16,
        exportPath: String,
        auth: RPCUnixAuth,
        timeout: TimeInterval,
        transportFactory: NFSTransportFactory
    ) async {
        let rpc = NFSRPCConnection(transport: transportFactory(host, mountPort))
        var args = XDRWriter(capacity: 128)
        args.writeString(exportPath)
        _ = try? await rpc.call(
            program: program,
            version: version,
            procedure: procUmnt,
            auth: auth,
            arguments: args.data,
            timeout: min(timeout, 5)
        )
        await rpc.close()
    }
}
