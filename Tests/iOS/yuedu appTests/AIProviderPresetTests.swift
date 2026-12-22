import Foundation
import Testing
@testable import yuedu_app

@Suite("AI provider presets and model list")
struct AIProviderPresetTests {

    // MARK: - Endpoint normalisation

    /// What people actually have on the clipboard is the full completions URL, because that
    /// is what the old field asked for and what most docs show in a curl example.
    @Test("a pasted /chat/completions URL becomes a base URL")
    func normalizesPastedCompletionsURL() {
        #expect(
            AIEndpoint.normalizedBase("https://api.deepseek.com/v1/chat/completions")
                == "https://api.deepseek.com/v1"
        )
        #expect(AIEndpoint.normalizedBase("https://api.deepseek.com/v1/") == "https://api.deepseek.com/v1")
        #expect(AIEndpoint.normalizedBase("  https://api.deepseek.com/v1  ") == "https://api.deepseek.com/v1")
        #expect(AIEndpoint.normalizedBase("") == "")
    }

    @Test("the chat and models URLs both hang off the base")
    func derivesBothURLs() {
        let base = "https://api.deepseek.com/v1"
        #expect(
            AIEndpoint.chatCompletionsURL(base: base)?.absoluteString
                == "https://api.deepseek.com/v1/chat/completions"
        )
        #expect(AIEndpoint.modelsURL(base: base)?.absoluteString == "https://api.deepseek.com/v1/models")
    }

    @Test("a base that is not a URL yields nothing rather than a broken request")
    func refusesNonURLs() {
        #expect(AIEndpoint.chatCompletionsURL(base: "api.deepseek.com") == nil)
        #expect(AIEndpoint.chatCompletionsURL(base: "   ") == nil)
        #expect(AIEndpoint.modelsURL(base: "nonsense") == nil)
    }

    /// Normalising twice must not eat another path segment.
    @Test("normalisation is idempotent")
    func normalizationIsIdempotent() {
        let once = AIEndpoint.normalizedBase("https://api.deepseek.com/v1/chat/completions")
        #expect(AIEndpoint.normalizedBase(once) == once)
    }

    // MARK: - Presets

    @Test("a configured base URL resolves back to its provider name")
    func matchesPresetByBaseURL() {
        #expect(AIProviderPreset.matching(baseURL: "https://api.deepseek.com/v1").id == "deepseek")
        // Including when the completions URL was pasted.
        #expect(
            AIProviderPreset.matching(baseURL: "https://api.deepseek.com/v1/chat/completions").id
                == "deepseek"
        )
        #expect(AIProviderPreset.matching(baseURL: "https://my-proxy.example/v1").id == "custom")
        #expect(AIProviderPreset.matching(baseURL: "").id == "custom")
        #expect(AIProviderPreset.matching(baseURL: "https://opencode.ai/inference/openai/v1").id == "opencode")
        #expect(
            AIProviderPreset.matching(baseURL: "https://opencode.ai/inference/openai/v1/chat/completions").id
                == "opencode"
        )
        #expect(AIProviderPreset.matching(baseURL: "https://opencode.ai/inference/go/openai/v1").id == "opencode-go")
        #expect(
            AIProviderPreset.matching(baseURL: "https://opencode.ai/inference/go/openai/v1/chat/completions").id
                == "opencode-go"
        )
    }

    @Test("every preset has a usable base URL and a starting model")
    func presetsAreWellFormed() {
        for preset in AIProviderPreset.all where preset != .custom {
            #expect(!preset.displayName.isEmpty)
            #expect(AIEndpoint.chatCompletionsURL(base: preset.baseURL) != nil, "\(preset.id)")
            #expect(AIEndpoint.modelsURL(base: preset.baseURL) != nil, "\(preset.id)")
            #expect(!preset.suggestedModel.isEmpty, "\(preset.id)")
            // Already a base: normalising must not change it.
            #expect(AIEndpoint.normalizedBase(preset.baseURL) == preset.baseURL, "\(preset.id)")
        }
        #expect(AIProviderPreset.all.last == .custom)
        #expect(Set(AIProviderPreset.all.map(\.id)).count == AIProviderPreset.all.count)
    }

    @Test("the default configuration matches a preset")
    func defaultConfigurationIsAPreset() {
        #expect(AIProviderConfiguration.default.preset.id != "custom")
        #expect(AIProviderConfiguration.default.endpointURL != nil)
    }

    @Test("OpenCode endpoints send a stable session header; other providers do not")
    func openCodeSessionHeader() throws {
        let request = LLMGenerationRequest(messages: [LLMMessage(role: .user, content: "hi")], maxTokens: 8)
        let go = OpenAICompatibleProvider(
            endpoint: URL(string: "https://opencode.ai/inference/go/openai/v1/chat/completions")!,
            apiKey: "key", defaultModel: "deepseek-v4.1-flash"
        )
        let first = try go.makeURLRequest(for: request, model: "deepseek-v4.1-flash", stream: true)
        let second = try go.makeURLRequest(for: request, model: "deepseek-v4.1-flash", stream: true)
        let session = try #require(first.value(forHTTPHeaderField: "x-opencode-session"))
        #expect(session.hasPrefix("ses_"))
        #expect(second.value(forHTTPHeaderField: "x-opencode-session") == session)

        let zen = OpenAICompatibleProvider(
            endpoint: URL(string: "https://opencode.ai/inference/openai/v1/chat/completions")!,
            apiKey: "key", defaultModel: "gpt-5.4-mini"
        )
        #expect(try zen.makeURLRequest(for: request, model: "gpt-5.4-mini", stream: false)
            .value(forHTTPHeaderField: "x-opencode-session") == session)

        let other = OpenAICompatibleProvider(
            endpoint: URL(string: "https://api.deepseek.com/v1/chat/completions")!,
            apiKey: "key", defaultModel: "deepseek-chat"
        )
        #expect(try other.makeURLRequest(for: request, model: "deepseek-chat", stream: false)
            .value(forHTTPHeaderField: "x-opencode-session") == nil)
    }

    // MARK: - Model list ordering

    /// A raw `/models` list is mostly things this app cannot use. Burying the chat models
    /// under forty embedding models makes the menu worse than a text field.
    @Test("chat models come first, and nothing is dropped")
    func sortsChatModelsFirst() {
        let ids = [
            "text-embedding-3-small",
            "deepseek-chat",
            "whisper-1",
            "deepseek-reasoner",
            "bge-reranker-v2-m3",
        ]
        let sorted = AIModelCatalog.sorted(ids)
        #expect(sorted.prefix(2) == ["deepseek-chat", "deepseek-reasoner"])
        #expect(Set(sorted) == Set(ids))
        #expect(sorted.count == ids.count)
    }

    @Test("ordering is stable for an all-chat list")
    func sortsAlphabeticallyWithinGroups() {
        #expect(AIModelCatalog.sorted(["gpt-4o", "gpt-4o-mini"]) == ["gpt-4o", "gpt-4o-mini"])
        #expect(AIModelCatalog.sorted([]).isEmpty)
    }

    @Test("explicit OpenCode model types put chat models before image, video and speech")
    func sortsExplicitModelTypes() {
        let entries: [(id: String, type: String?)] = [
            ("seedream-5.5", "image"),
            ("gpt-5.4-mini", "chat"),
            ("veo-3.1", "video"),
            ("claude-sonnet-5", "chat"),
            ("kokoro-82m", "speech"),
            ("gpt-5.4-nano", nil),
        ]
        #expect(AIModelCatalog.sorted(entries: entries) == [
            "claude-sonnet-5", "gpt-5.4-mini", "gpt-5.4-nano",
            "kokoro-82m", "seedream-5.5", "veo-3.1",
        ])
    }
}
