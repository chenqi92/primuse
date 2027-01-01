import Foundation

/// Supported Model Context Protocol revisions, ordered newest first.
public enum MCPProtocolVersion {
    public static let latest = "2025-06-18"
    public static let supported: [String] = ["2025-06-18", "2025-03-26", "2024-11-05"]

    public static func negotiate(requested: String?) -> String {
        guard let requested, !requested.isEmpty else { return latest }
        if supported.contains(requested) { return requested }
        return latest
    }
}

/// Strictly typed, Sendable JSON AST for MCP schemas, arguments, and structured outputs.
public enum MCPJSONValue: Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let value): return Int(exactly: value)
        case .double(let value) where value.isFinite && value.rounded() == value:
            return Int(exactly: value)
        default:
            return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        default: return nil
        }
    }

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var arrayValue: [MCPJSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    public var objectValue: [String: MCPJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    public subscript(key: String) -> MCPJSONValue? {
        objectValue?[key]
    }

    public static func fromEncodable<T: Encodable>(_ value: T) throws -> MCPJSONValue {
        let data = try JSONEncoder.mcpEncoder.encode(value)
        return try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }

    public func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder.mcpEncoder.encode(self)
        return try JSONDecoder().decode(type, from: data)
    }
}

extension MCPJSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MCPJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: MCPJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

extension MCPJSONValue: ExpressibleByNilLiteral {
    public init(nilLiteral: ()) { self = .null }
}

extension MCPJSONValue: ExpressibleByBooleanLiteral {
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

extension MCPJSONValue: ExpressibleByIntegerLiteral {
    public init(integerLiteral value: Int64) { self = .int(value) }
}

extension MCPJSONValue: ExpressibleByFloatLiteral {
    public init(floatLiteral value: Double) { self = .double(value) }
}

extension MCPJSONValue: ExpressibleByStringLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
}

extension MCPJSONValue: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: MCPJSONValue...) { self = .array(elements) }
}

extension MCPJSONValue: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, MCPJSONValue)...) {
        self = .object(Dictionary(uniqueKeysWithValues: elements))
    }
}

public extension JSONEncoder {
    static var mcpEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
}

// MARK: - JSON-RPC 2.0

public enum MCPJSONRPCID: Hashable, Sendable, Codable {
    case string(String)
    case int(Int64)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else {
            throw DecodingError.typeMismatch(
                MCPJSONRPCID.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Expected string or integer JSON-RPC id")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        }
    }
}

public struct MCPJSONRPCRequest: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: MCPJSONRPCID?
    public let method: String
    public let params: MCPJSONValue?

    public init(
        jsonrpc: String = "2.0",
        id: MCPJSONRPCID? = nil,
        method: String,
        params: MCPJSONValue? = nil
    ) {
        self.jsonrpc = jsonrpc
        self.id = id
        self.method = method
        self.params = params
    }

    public var isNotification: Bool { id == nil }
}

public struct MCPJSONRPCError: Codable, Equatable, Sendable {
    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    public let code: Int
    public let message: String
    public let data: MCPJSONValue?

    public init(code: Int, message: String, data: MCPJSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

public struct MCPJSONRPCResponse: Codable, Equatable, Sendable {
    public let jsonrpc: String
    public let id: MCPJSONRPCID?
    public let result: MCPJSONValue?
    public let error: MCPJSONRPCError?

    public init(id: MCPJSONRPCID?, result: MCPJSONValue) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = result
        self.error = nil
    }

    public init(id: MCPJSONRPCID?, error: MCPJSONRPCError) {
        self.jsonrpc = "2.0"
        self.id = id
        self.result = nil
        self.error = error
    }
}

// MARK: - MCP Entities

public struct MCPToolAnnotations: Codable, Equatable, Sendable {
    public let title: String?
    public let readOnlyHint: Bool
    public let destructiveHint: Bool
    public let idempotentHint: Bool
    public let openWorldHint: Bool

    public init(
        title: String? = nil,
        readOnlyHint: Bool,
        destructiveHint: Bool,
        idempotentHint: Bool,
        openWorldHint: Bool
    ) {
        self.title = title
        self.readOnlyHint = readOnlyHint
        self.destructiveHint = destructiveHint
        self.idempotentHint = idempotentHint
        self.openWorldHint = openWorldHint
    }
}

public struct MCPToolDefinition: Codable, Equatable, Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let inputSchema: MCPJSONValue
    public let outputSchema: MCPJSONValue?
    public let annotations: MCPToolAnnotations

    public init(
        name: String,
        title: String,
        description: String,
        inputSchema: MCPJSONValue,
        outputSchema: MCPJSONValue? = nil,
        annotations: MCPToolAnnotations
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }
}

public struct MCPContentBlock: Codable, Equatable, Sendable {
    public let type: String
    public let text: String?
    public let uri: String?
    public let name: String?
    public let description: String?
    public let mimeType: String?

    public static func text(_ value: String) -> MCPContentBlock {
        MCPContentBlock(type: "text", text: value, uri: nil, name: nil, description: nil, mimeType: nil)
    }

    public static func resourceLink(
        uri: String,
        name: String,
        description: String? = nil,
        mimeType: String? = "application/json"
    ) -> MCPContentBlock {
        MCPContentBlock(type: "resource_link", text: nil, uri: uri, name: name, description: description, mimeType: mimeType)
    }
}

public struct MCPCallToolResult: Codable, Equatable, Sendable {
    public let content: [MCPContentBlock]
    public let structuredContent: MCPJSONValue?
    public let isError: Bool

    public init(
        content: [MCPContentBlock],
        structuredContent: MCPJSONValue? = nil,
        isError: Bool = false
    ) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }
}

public struct MCPResourceDefinition: Codable, Equatable, Sendable {
    public let uri: String
    public let name: String
    public let title: String
    public let description: String
    public let mimeType: String

    public init(uri: String, name: String, title: String, description: String, mimeType: String = "application/json") {
        self.uri = uri
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }
}

public struct MCPResourceContent: Codable, Equatable, Sendable {
    public let uri: String
    public let mimeType: String
    public let text: String

    public init(uri: String, mimeType: String = "application/json", text: String) {
        self.uri = uri
        self.mimeType = mimeType
        self.text = text
    }
}

public struct MCPResourceTemplate: Codable, Equatable, Sendable {
    public let uriTemplate: String
    public let name: String
    public let title: String
    public let description: String
    public let mimeType: String

    public init(
        uriTemplate: String,
        name: String,
        title: String,
        description: String,
        mimeType: String = "application/json"
    ) {
        self.uriTemplate = uriTemplate
        self.name = name
        self.title = title
        self.description = description
        self.mimeType = mimeType
    }
}

public struct MCPInvocationRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let toolName: String
    public let durationMilliseconds: Int
    public let succeeded: Bool
    public let errorCode: String?
    public let summary: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        toolName: String,
        durationMilliseconds: Int,
        succeeded: Bool,
        errorCode: String? = nil,
        summary: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.toolName = toolName
        self.durationMilliseconds = durationMilliseconds
        self.succeeded = succeeded
        self.errorCode = errorCode
        self.summary = summary
    }
}

public struct MCPPromptArgument: Codable, Equatable, Sendable {
    public let name: String
    public let description: String
    public let required: Bool

    public init(name: String, description: String, required: Bool = false) {
        self.name = name
        self.description = description
        self.required = required
    }
}

public struct MCPPromptDefinition: Codable, Equatable, Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let arguments: [MCPPromptArgument]

    public init(name: String, title: String, description: String, arguments: [MCPPromptArgument] = []) {
        self.name = name
        self.title = title
        self.description = description
        self.arguments = arguments
    }
}

public struct MCPPromptMessage: Codable, Equatable, Sendable {
    public let role: String
    public let content: MCPContentBlock

    public init(role: String = "user", text: String) {
        self.role = role
        self.content = .text(text)
    }
}
