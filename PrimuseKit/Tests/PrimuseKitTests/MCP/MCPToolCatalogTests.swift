#if os(macOS)
import Foundation
import Testing
@testable import PrimuseKit

@Suite("MCP Tool Catalog & Schema Invariants")
struct MCPToolCatalogTests {

    @Test("Each permission unlocks only its own tools")
    func permissionTierFiltering() {
        let readOnly = MCPToolCatalog.tools(allowedTiers: [.read]).map(\.name)
        #expect(readOnly == ["search", "fetch", "get_status"])

        let withHistory = MCPToolCatalog.tools(allowedTiers: [.read, .history]).map(\.name)
        #expect(withHistory == ["search", "fetch", "get_status", "get_history"])

        // Lyrics and folders widen existing tools and add none.
        #expect(MCPToolCatalog.tools(allowedTiers: [.read, .lyrics, .folders]).map(\.name) == readOnly)

        let withPlayback = MCPToolCatalog.tools(allowedTiers: [.read, .playback]).map(\.name)
        #expect(withPlayback.count == 5)
        #expect(!withPlayback.contains("get_history"))
        #expect(withPlayback.contains("manage_queue"))
        #expect(withPlayback.contains("control_playback"))

        let withCurate = MCPToolCatalog.tools(allowedTiers: [.read, .playback, .curate]).map(\.name)
        #expect(withCurate.count == 7)
        #expect(withCurate.contains("edit_playlist"))
        #expect(withCurate.contains("set_favorite"))
        #expect(!withCurate.contains("manage_app"))

        let all = MCPToolCatalog.tools(allowedTiers: Set(MCPPermissionTier.allCases)).map(\.name)
        #expect(all.count == 9)
        #expect(all.contains("manage_app"))
    }

    @Test("All tool schemas follow token-efficient standard MCP JSON Schema rules")
    func standardMCPSchemaInvariants() {
        let tools = MCPToolCatalog.tools(allowedTiers: Set(MCPPermissionTier.allCases))
        for tool in tools {
            #expect(!tool.name.hasPrefix("primuse_"))
            #expect(!tool.description.isEmpty)
            #expect(tool.outputSchema != nil)

            guard let root = tool.inputSchema.objectValue else {
                Issue.record("Tool \(tool.name) inputSchema must be an object")
                continue
            }
            #expect(root["type"] == .string("object"))
            #expect(root["oneOf"] == nil)
            #expect(root["anyOf"] == nil)
            validateStandardSchemaObject(tool.inputSchema, path: tool.name)
            if let outputSchema = tool.outputSchema {
                validateStandardSchemaObject(outputSchema, path: "\(tool.name).outputSchema")
            }
        }

        // Token efficiency: optional parameters must NOT be forced into `required`.
        let searchRequired = MCPToolCatalog.definition(for: .search).inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(searchRequired == ["kind"])
        let statusRequired = MCPToolCatalog.definition(for: .status).inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(statusRequired.isEmpty)
        let playbackRequired = MCPToolCatalog.definition(for: .playback).inputSchema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(playbackRequired.isEmpty)
        let filtersRequired = MCPToolCatalog.definition(for: .search).inputSchema["properties"]?["filters"]?["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
        #expect(filtersRequired.isEmpty)
    }

    @Test("Encoded structuredContent outputs strictly conform to declared outputSchema")
    func structuredOutputsConformToOutputSchema() throws {
        // Test concise (omitted nil keys) AND detailed (with `extra`) items against search outputSchema.
        let searchResponse = MCPSearchResponse(
            totalMatched: 2,
            items: [
                MCPSearchItem(id: "s1", kind: .song, title: "Minimal"),
                MCPSearchItem(
                    id: "s2",
                    kind: .song,
                    title: "Detailed",
                    subtitle: "Artist · Album",
                    durationSeconds: 210,
                    audioBadge: "FLAC 24-bit/96kHz",
                    extra: ["format": "flac", "sample_rate_hz": 96000]
                ),
            ],
            offset: 0
        )
        let encodedSearch = try MCPJSONValue.fromEncodable(searchResponse)
        let searchOutputSchema = try #require(MCPToolCatalog.definition(for: .search).outputSchema)
        validateValueMatchesSchema(encodedSearch, schema: searchOutputSchema, path: "search.output")

        let fetchResponse = MCPFetchResponse(id: "s1", kind: .song, title: "Minimal")
        let fetchSchema = try #require(MCPToolCatalog.definition(for: .fetch).outputSchema)
        validateValueMatchesSchema(try MCPJSONValue.fromEncodable(fetchResponse), schema: fetchSchema, path: "fetch.output")

        let statusResponse = MCPStatusResponse(playback: MCPPlaybackStateSnapshot())
        let statusSchema = try #require(MCPToolCatalog.definition(for: .status).outputSchema)
        validateValueMatchesSchema(try MCPJSONValue.fromEncodable(statusResponse), schema: statusSchema, path: "get_status.output")
    }

    @Test("Read-only annotations strictly separate read tools from write tools")
    func readWriteAnnotationSeparation() {
        for name in MCPToolCatalog.ToolName.allCases {
            let def = MCPToolCatalog.definition(for: name)
            if name.mutates {
                #expect(def.annotations.readOnlyHint == false)
            } else {
                #expect(def.annotations.readOnlyHint == true)
                #expect(def.annotations.destructiveHint == false)
                #expect(def.annotations.openWorldHint == false)
            }
        }
    }

    @Test("Tools that can discard something the user made are marked destructive")
    func destructiveHints() {
        let destructive = MCPToolCatalog.ToolName.allCases.filter {
            MCPToolCatalog.definition(for: $0).annotations.destructiveHint == true
        }
        #expect(destructive == [.queue, .playlist, .favorite, .admin])
        // These can reach the network: streams, DLNA devices and sources.
        let openWorld = MCPToolCatalog.ToolName.allCases.filter {
            MCPToolCatalog.definition(for: $0).annotations.openWorldHint == true
        }
        #expect(openWorld == [.queue, .playback, .admin])
    }

    @Test("Prompt templates render and reject missing required arguments")
    func promptRendering() throws {
        let rendered = try MCPToolCatalog.renderPrompt(
            name: "curate_mood_playlist",
            arguments: ["mood": "rainy midnight jazz", "track_count": "15"]
        )
        #expect(rendered.messages.count == 1)
        #expect(rendered.messages[0].content.text?.contains("rainy midnight jazz") == true)
        #expect(rendered.messages[0].content.text?.contains("15") == true)

        #expect(throws: MCPToolError.self) {
            _ = try MCPToolCatalog.renderPrompt(name: "curate_mood_playlist", arguments: [:])
        }
        #expect(throws: MCPToolError.self) {
            _ = try MCPToolCatalog.renderPrompt(name: "nonexistent_prompt", arguments: [:])
        }
    }

    @Test("Client configuration JSON, curl command, and resource templates are complete")
    func clientConfigSnippet() throws {
        let config = MCPServerConfiguration(isEnabled: true, port: 19001, authToken: "tok_abc123")
        let jsonText = config.clientConfigJSON()
        let parsed = try JSONDecoder().decode(MCPJSONValue.self, from: Data(jsonText.utf8))
        #expect(parsed["mcpServers"]?["primuse"]?["url"] == .string("http://127.0.0.1:19001/mcp"))
        #expect(parsed["mcpServers"]?["primuse"]?["headers"]?["Authorization"] == .string("Bearer tok_abc123"))

        let curl = config.curlTestCommand()
        #expect(curl.contains("http://127.0.0.1:19001/mcp"))
        #expect(!curl.contains(config.authToken))
        #expect(curl.contains("Authorization: Bearer"))
        #expect(curl.contains("MCP-Protocol-Version: \(MCPProtocolVersion.latest)"))
        #expect(curl.contains("\"method\":\"ping\""))

        let templateURIs = Set(MCPToolCatalog.resourceTemplates.map(\.uriTemplate))
        for kind in MCPEntityKind.allCases {
            #expect(templateURIs.contains("primuse://\(kind.rawValue)/{id}"))
        }
    }

    private func validateStandardSchemaObject(_ schema: MCPJSONValue, path: String) {
        guard let obj = schema.objectValue else { return }
        #expect(obj["oneOf"] == nil, "Found forbidden oneOf at \(path)")
        // Standard token-saving schemas use single concrete types rather than ["type", "null"] arrays.
        if let typeValue = obj["type"] {
            #expect(typeValue.stringValue != nil, "Expected single string type at \(path), got \(typeValue)")
        }

        if obj["type"] == .string("object"), let props = obj["properties"]?.objectValue {
            #expect(obj["additionalProperties"] == .bool(false), "Missing additionalProperties:false at \(path)")
            let requiredKeys = obj["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let propKeys = Set(props.keys)
            for req in requiredKeys {
                #expect(propKeys.contains(req), "Required key '\(req)' missing from properties at \(path)")
            }
            for (key, child) in props {
                validateStandardSchemaObject(child, path: "\(path).\(key)")
            }
        }
        if let items = obj["items"] {
            validateStandardSchemaObject(items, path: "\(path)[]")
        }
    }

    private func validateValueMatchesSchema(_ value: MCPJSONValue, schema: MCPJSONValue, path: String) {
        guard let schemaObj = schema.objectValue else { return }
        guard let expectedType = schemaObj["type"]?.stringValue else { return }
        switch expectedType {
        case "object":
            guard let dict = value.objectValue else {
                Issue.record("Expected object at \(path)")
                return
            }
            if let required = schemaObj["required"]?.arrayValue?.compactMap(\.stringValue) {
                for key in required {
                    #expect(dict[key] != nil, "Missing required key '\(key)' at \(path)")
                }
            }
            if let props = schemaObj["properties"]?.objectValue {
                if schemaObj["additionalProperties"] == .bool(false) {
                    for key in dict.keys {
                        #expect(props[key] != nil, "Undeclared key '\(key)' rejected by additionalProperties:false at \(path)")
                    }
                }
                for (key, val) in dict {
                    if let childSchema = props[key] {
                        validateValueMatchesSchema(val, schema: childSchema, path: "\(path).\(key)")
                    }
                }
            }
        case "array":
            guard let arr = value.arrayValue else {
                Issue.record("Expected array at \(path)")
                return
            }
            if let itemSchema = schemaObj["items"] {
                for (idx, element) in arr.enumerated() {
                    validateValueMatchesSchema(element, schema: itemSchema, path: "\(path)[\(idx)]")
                }
            }
        case "string":
            #expect(value.stringValue != nil, "Expected string at \(path)")
        case "integer":
            #expect(value.intValue != nil, "Expected integer at \(path)")
        case "number":
            #expect(value.doubleValue != nil, "Expected number at \(path)")
        case "boolean":
            #expect(value.boolValue != nil, "Expected boolean at \(path)")
        default:
            break
        }
    }
}
#endif
