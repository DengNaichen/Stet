import StetAI
import Testing

struct DictionaryCandidateSelectorTests {
    private let terms = [
        "Herdr", "CLI", "Zed", "Shadowrocket", "Ghostty", "Ego-lite", "Antigravity", "mygo",
        "prototype", "Codex", "Harness", "ANE", "Tailscale", "Supabase", "MCP", "Dog Fooding",
    ]

    @Test(arguments: [
        ("做好了不要提交，然后在Z的里面帮我打开。", ["Zed"]),
        ("我现在用的是ShallowRocket。", ["Shadowrocket"]),
        ("你用那个Eaglelight...", ["Ego-lite"]),
        ("mihome的VPN...shadowrocket", ["Shadowrocket"]),
        ("安装命令行", []),
        ("改前端...prototype", ["prototype"]),
        ("和空的网关结合", []),
        ("用了iPhone的一些模型", []),
        ("telescale", ["Tailscale"]),
        ("super base ... code x", ["Codex", "Supabase"]),
        ("herder ... codecs", ["Herdr", "Codex"]),
        ("C L I ... M C P", ["CLI", "MCP"]),
        ("Dock Fooding", ["Dog Fooding"]),
    ])
    func selectsOnlyPlausibleTerms(text: String, expected: [String]) {
        #expect(DictionaryCandidateSelector.select(for: text, from: terms) == expected)
    }

    @Test func matchesMandarinWindows() {
        let entries = ["泽毓", "北京", "小林", "周成", "上海"]
        #expect(DictionaryCandidateSelector.select(for: "请泽宇确认", from: entries) == ["泽毓"])
        #expect(DictionaryCandidateSelector.select(for: "去北京", from: entries) == ["北京"])
        #expect(DictionaryCandidateSelector.select(for: "小宁", from: entries) == ["小林"])
        #expect(DictionaryCandidateSelector.select(for: "走岑", from: entries) == ["周成"])
        #expect(DictionaryCandidateSelector.select(for: "明天开会", from: entries).isEmpty)
        #expect(DictionaryCandidateSelector.select(for: "王小明", from: ["汪小民"]) == ["汪小民"])
        // A single non-normalized sound change is only allowed for longer names.
        #expect(DictionaryCandidateSelector.select(for: "王小明", from: ["王小平", "小平"]) == ["王小平"])
    }

    @Test func aliasesDeduplicationAndLimit() {
        let entries = ["C", " B ", "A", "A", "D", "E", "F", " "].map {
            DictionaryCandidateEntry(term: $0, aliases: ["", " Known Cue "])
        }
        #expect(DictionaryCandidateSelector.select(for: "a KNOWN cue!", from: entries) == ["A", "B", "C", "D", "E"])
        #expect(DictionaryCandidateSelector.select(for: "known cue", from: entries, maxCandidates: 1) == ["A"])
        #expect(DictionaryCandidateSelector.select(for: "known cue", from: entries, maxCandidates: 0).isEmpty)
        #expect(DictionaryCandidateSelector.select(for: "其他", from: entries).isEmpty)
    }

    @Test func filtersContainers() {
        for app in [nil, "", "  ", " HERDR\n", "Ghostty", "Slack", "Google Chrome", "Ego Lite", "ChatGPT", "Stet iOS"] {
            #expect(!AppContextPolicy.shouldIncludeAppContext(app))
        }
        for app in ["Xcode", "Cursor", "Zed", "Figma", "Linear", "Notion"] {
            #expect(AppContextPolicy.shouldIncludeAppContext(app))
        }
    }

    @Test func onlyUserMessageVariesWithDictionary() {
        let plain = PreparedCloudRewritePayload(request: .cleanup("  Z的  ", languageCode: "zh"))
        let hinted = PreparedCloudRewritePayload(
            request: .cleanup("  Z的  ", preferredSpellings: terms, languageCode: "zh", appName: "Herdr"))
        #expect(plain.systemPrompt == hinted.systemPrompt)
        #expect(hinted.selectedDictionaryCandidates == ["Zed"])
        #expect(!plain.userPrompt.contains("Optional spelling hints"))
        #expect(hinted.userPrompt.contains("never translate Chinese into English): Zed\n\nText:\nZ的"))
    }
}
