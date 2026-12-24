import Testing
@testable import PrimuseKit

struct AISelfHostedEndpointPolicyTests {
    private func configuration(_ baseURL: String, _ style: AICompatibleAPIStyle) -> AIRemoteProviderConfiguration {
        AIRemoteProviderConfiguration(baseURL: baseURL, apiStyle: style, allowInsecureLocalHTTP: true)
    }

    private func takes(_ baseURL: String, _ style: AICompatibleAPIStyle) -> Bool {
        AISelfHostedEndpointPolicy.takesThinkingControl(configuration: configuration(baseURL, style))
    }

    @Test func ollamaTakesTheThinkingControlInEveryCompatibleStyle() {
        for baseURL in ["https://ollama.com/v1", "https://Ollama.com/v1", "http://127.0.0.1:11434/v1"] {
            for style in [AICompatibleAPIStyle.chatCompletions, .responses, .anthropicMessages] {
                #expect(takes(baseURL, style), "\(baseURL) \(style)")
            }
            #expect(!takes(baseURL, .geminiGenerateContent), "\(baseURL)")
        }
    }

    @Test func otherSelfHostedServersTakeItOnlyInChatCompletions() {
        #expect(takes("https://studio.local/v1", .chatCompletions))
        #expect(!takes("https://studio.local/v1", .responses))
        #expect(!takes("https://studio.local/v1", .anthropicMessages))
    }

    @Test func lookalikeHostsAreNotOllama() {
        for baseURL in ["https://notollama.com/v1", "https://ollama.com.example.com/v1", "https://api.example.com/v1"] {
            for style in AICompatibleAPIStyle.allCases { #expect(!takes(baseURL, style), "\(baseURL) \(style)") }
        }
    }

    /// 云端出字快,等待时间和候选编号仍按云端算。
    @Test func ollamaCloudIsNotTreatedAsASlowLocalServer() {
        let cloud = configuration("https://ollama.com/v1", .chatCompletions)
        #expect(!AISelfHostedEndpointPolicy.isSelfHosted(configuration: cloud))
        #expect(cloud.forGeneration().requestTimeout == AIRequestTimeoutPolicy.defaultValue)
    }
}
