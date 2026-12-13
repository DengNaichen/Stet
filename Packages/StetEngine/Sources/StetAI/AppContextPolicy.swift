import Foundation

public enum AppContextPolicy {
    private static let containers: Set<String> = [
        "herdr", "ghostty", "terminal", "iterm", "iterm2", "warp", "alacritty", "kitty",
        "wechat", "messages", "feishu", "lark", "dingtalk", "slack", "discord", "telegram",
        "safari", "google chrome", "chrome", "arc", "firefox", "ego-lite", "ego lite",
        "gemini", "chatgpt", "grok bot", "claude", "notes", "stet", "stet ios",
    ]

    public nonisolated static func shouldIncludeAppContext(_ appName: String?) -> Bool {
        guard let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return !name.isEmpty && !containers.contains(name)
    }
}
