import Foundation
import StetCore

public struct ProviderBalanceSnapshot: Equatable, Sendable {
    public let provider: DictationProvider
    public let currency: String
    public let totalBalance: Double
    public let toppedUpBalance: Double?
    public let grantedBalance: Double?
    public let keyLimit: Double?
    public let keyUsed: Double?
    public let isAvailable: Bool
    public let fetchedAt: Date

    public init(
        provider: DictationProvider,
        currency: String,
        totalBalance: Double,
        toppedUpBalance: Double? = nil,
        grantedBalance: Double? = nil,
        keyLimit: Double? = nil,
        keyUsed: Double? = nil,
        isAvailable: Bool,
        fetchedAt: Date = Date()
    ) {
        self.provider = provider
        self.currency = currency
        self.totalBalance = totalBalance
        self.toppedUpBalance = toppedUpBalance
        self.grantedBalance = grantedBalance
        self.keyLimit = keyLimit
        self.keyUsed = keyUsed
        self.isAvailable = isAvailable
        self.fetchedAt = fetchedAt
    }

    public var isLowBalance: Bool {
        guard isAvailable else { return false }
        let threshold: Double = currency.uppercased() == "CNY" ? 5.0 : 1.0
        return totalBalance <= threshold
    }
}

public enum ProviderBalanceCapability: Equatable, Sendable {
    case supported(endpointLabel: String, billingURL: URL)
    case unsupported(reason: String, billingURL: URL?)
}

public enum ProviderBalanceError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedProvider
    case missingAPIKey
    case invalidResponse
    case api(statusCode: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedProvider:
            return "This provider does not expose account balance through API keys."
        case .missingAPIKey:
            return "API key is missing."
        case .invalidResponse:
            return "Could not decode balance response from provider."
        case .api(let statusCode, let message):
            return "Balance request failed (\(statusCode)): \(message)"
        }
    }
}

public protocol ProviderBalanceFetching: Sendable {
    func capability(for provider: DictationProvider, customBaseURL: String?) -> ProviderBalanceCapability
    func fetchBalance(
        for provider: DictationProvider,
        apiKey: String,
        customBaseURL: String?
    ) async throws -> ProviderBalanceSnapshot
}

public struct ProviderBalanceService: ProviderBalanceFetching, Sendable {
    private let session: URLSession
    private let timeoutInterval: TimeInterval

    public init(
        session: URLSession = .shared,
        timeoutInterval: TimeInterval = 12
    ) {
        self.session = session
        self.timeoutInterval = timeoutInterval
    }

    public func capability(for provider: DictationProvider, customBaseURL: String? = nil) -> ProviderBalanceCapability {
        switch provider {
        case .deepSeek:
            return .supported(
                endpointLabel: "GET /user/balance",
                billingURL: URL(string: "https://platform.deepseek.com/top_up")!
            )
        case .openAI:
            return .unsupported(
                reason: "OpenAI API keys don't expose remaining prepaid balance.",
                billingURL: URL(string: "https://platform.openai.com/settings/organization/billing/overview")!
            )
        case .google:
            return .unsupported(
                reason: "Gemini API keys don't expose remaining quota or credit balance.",
                billingURL: URL(string: "https://aistudio.google.com/rate-limit")!
            )
        case .custom:
            if Self.isOpenRouterURL(customBaseURL) {
                return .supported(
                    endpointLabel: "GET /api/v1/key",
                    billingURL: URL(string: "https://openrouter.ai/credits")!
                )
            }
            return .unsupported(
                reason: "Custom endpoints don't expose a standard balance API.",
                billingURL: nil
            )
        case .appleIntelligence:
            return .unsupported(
                reason: "Apple Intelligence runs locally on your Mac at no API cost.",
                billingURL: nil
            )
        case .qwen, .glm, .anthropic, .groq, .doubao:
            return .unsupported(
                reason: "\(provider.displayName) doesn't expose account balance via standard API keys.",
                billingURL: nil
            )
        }
    }

    public func fetchBalance(
        for provider: DictationProvider,
        apiKey: String,
        customBaseURL: String? = nil
    ) async throws -> ProviderBalanceSnapshot {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            throw ProviderBalanceError.missingAPIKey
        }

        switch provider {
        case .deepSeek:
            return try await fetchDeepSeekBalance(apiKey: trimmedKey)
        case .custom where Self.isOpenRouterURL(customBaseURL):
            return try await fetchOpenRouterBalance(apiKey: trimmedKey)
        default:
            throw ProviderBalanceError.unsupportedProvider
        }
    }

    private func fetchDeepSeekBalance(apiKey: String) async throws -> ProviderBalanceSnapshot {
        struct Response: Decodable {
            struct BalanceInfo: Decodable {
                let currency: String
                let totalBalance: String
                let grantedBalance: String?
                let toppedUpBalance: String?

                enum CodingKeys: String, CodingKey {
                    case currency
                    case totalBalance = "total_balance"
                    case grantedBalance = "granted_balance"
                    case toppedUpBalance = "topped_up_balance"
                }
            }

            let isAvailable: Bool
            let balanceInfos: [BalanceInfo]

            enum CodingKeys: String, CodingKey {
                case isAvailable = "is_available"
                case balanceInfos = "balance_infos"
            }
        }

        var request = URLRequest(url: URL(string: "https://api.deepseek.com/user/balance")!)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutInterval
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await perform(request)
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw ProviderBalanceError.invalidResponse
        }

        // Prefer a currency entry with positive balance, otherwise CNY, otherwise first entry.
        let selected =
            decoded.balanceInfos.first(where: { (Double($0.totalBalance) ?? 0) > 0 })
            ?? decoded.balanceInfos.first(where: { $0.currency.uppercased() == "CNY" })
            ?? decoded.balanceInfos.first

        guard let selected, let total = Double(selected.totalBalance) else {
            return ProviderBalanceSnapshot(
                provider: .deepSeek,
                currency: "CNY",
                totalBalance: 0,
                toppedUpBalance: 0,
                grantedBalance: 0,
                isAvailable: decoded.isAvailable
            )
        }

        return ProviderBalanceSnapshot(
            provider: .deepSeek,
            currency: selected.currency.uppercased(),
            totalBalance: total,
            toppedUpBalance: selected.toppedUpBalance.flatMap(Double.init),
            grantedBalance: selected.grantedBalance.flatMap(Double.init),
            isAvailable: decoded.isAvailable
        )
    }

    private func fetchOpenRouterBalance(apiKey: String) async throws -> ProviderBalanceSnapshot {
        struct Response: Decodable {
            struct KeyData: Decodable {
                let limit: Double?
                let limitRemaining: Double?
                let usage: Double?

                enum CodingKeys: String, CodingKey {
                    case limit
                    case limitRemaining = "limit_remaining"
                    case usage
                }
            }
            let data: KeyData
        }

        var request = URLRequest(url: URL(string: "https://openrouter.ai/api/v1/key")!)
        request.httpMethod = "GET"
        request.timeoutInterval = timeoutInterval
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data = try await perform(request)
        guard let decoded = try? JSONDecoder().decode(Response.self, from: data) else {
            throw ProviderBalanceError.invalidResponse
        }

        let remaining: Double
        if let explicitRemaining = decoded.data.limitRemaining {
            remaining = max(0, explicitRemaining)
        } else if let limit = decoded.data.limit, let used = decoded.data.usage {
            remaining = max(0, limit - used)
        } else {
            throw ProviderBalanceError.invalidResponse
        }

        return ProviderBalanceSnapshot(
            provider: .custom,
            currency: "USD",
            totalBalance: remaining,
            keyLimit: decoded.data.limit,
            keyUsed: decoded.data.usage,
            isAvailable: remaining > 0
        )
    }

    private func perform(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderBalanceError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            let message = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
            throw ProviderBalanceError.api(statusCode: http.statusCode, message: message)
        }
        return data
    }

    public static func isOpenRouterURL(_ rawURL: String?) -> Bool {
        guard let rawURL = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
            return false
        }
        let host =
            URL(string: rawURL)?.host()?.lowercased()
            ?? URL(string: "https://\(rawURL)")?.host()?.lowercased()
            ?? ""
        return host == "openrouter.ai" || host.hasSuffix(".openrouter.ai")
    }
}
