import Foundation
import StetCore

/// Extracts normalized token and cache-hit metrics from raw cloud AI HTTP response bodies.
public enum APIUsageParser {
    public static func parse(from data: Data?, provider: DictationProvider) -> APIUsageMetrics? {
        guard let data,
            let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        switch provider {
        case .google:
            return parseGoogle(payload)
        case .anthropic:
            return parseAnthropic(payload)
        case .openAI, .deepSeek, .groq, .qwen, .glm, .doubao, .custom:
            return parseOpenAICompatible(payload)
        case .appleIntelligence:
            return nil
        }
    }

    /// Classifies an HTTP failure into a quota/rate-limit health signal, or nil for unrelated errors.
    public static func classifyHealthStatus(
        statusCode: Int?,
        message: String?
    ) -> APIProviderHealthState.Status? {
        let lower = (message ?? "").lowercased()
        if statusCode == 402 {
            return .quotaExhausted
        }
        let quotaKeywords = [
            "insufficient_quota",
            "insufficient balance",
            "insufficient_balance",
            "exceeded your current quota",
            "credit balance",
            "billing",
            "out of credits",
            "payment required",
        ]
        if quotaKeywords.contains(where: { lower.contains($0) }) {
            return .quotaExhausted
        }
        if statusCode == 429 {
            return .rateLimited
        }
        return nil
    }

    static func recordSuccess(
        to recorder: any APIUsageRecording,
        responseData: Data?,
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature
    ) {
        let metrics = parse(from: responseData, provider: provider) ?? APIUsageMetrics()
        recorder.recordSuccess(
            provider: provider,
            modelID: modelID,
            feature: feature,
            metrics: metrics
        )
    }

    static func recordFailure(
        to recorder: any APIUsageRecording,
        error: any Error,
        provider: DictationProvider,
        modelID: String,
        feature: APIUsageFeature
    ) {
        if error is CancellationError { return }
        var statusCode: Int?
        var message: String?

        if let openAIError = error as? OpenAIError,
            case .api(_, let code, let detail) = openAIError
        {
            statusCode = code
            message = detail
        } else if let googleError = error as? GoogleError,
            case .apiError(let code, let detail) = googleError
        {
            statusCode = code
            message = detail
        } else if let anthropicError = error as? AnthropicError,
            case .apiError(let code, let detail) = anthropicError
        {
            statusCode = code
            message = detail
        } else if let judgeError = error as? HotwordLearningJudgeError,
            case .api(let code, let detail) = judgeError
        {
            statusCode = code
            message = detail
        }

        let health = classifyHealthStatus(statusCode: statusCode, message: message)
        recorder.recordFailure(
            provider: provider,
            modelID: modelID,
            feature: feature,
            healthStatus: health,
            statusCode: statusCode,
            message: message
        )
    }

    private static func parseOpenAICompatible(_ payload: [String: Any]) -> APIUsageMetrics? {
        guard let usage = payload["usage"] as? [String: Any] else { return nil }

        // OpenAI Responses API uses `input_tokens` / `output_tokens`; Chat Completions uses `prompt_tokens` / `completion_tokens`.
        let totalPrompt = intValue(usage["input_tokens"]) ?? intValue(usage["prompt_tokens"]) ?? 0
        let totalCompletion = intValue(usage["output_tokens"]) ?? intValue(usage["completion_tokens"]) ?? 0

        let inputDetails =
            (usage["input_tokens_details"] as? [String: Any])
            ?? (usage["prompt_tokens_details"] as? [String: Any])
        let outputDetails =
            (usage["output_tokens_details"] as? [String: Any])
            ?? (usage["completion_tokens_details"] as? [String: Any])

        // DeepSeek exposes explicit `prompt_cache_hit_tokens` and `prompt_cache_miss_tokens`.
        let cachedInput: Int
        let uncachedInput: Int
        if let hit = intValue(usage["prompt_cache_hit_tokens"]) {
            cachedInput = max(0, hit)
            if let miss = intValue(usage["prompt_cache_miss_tokens"]) {
                uncachedInput = max(0, miss)
            } else {
                uncachedInput = max(0, totalPrompt - cachedInput)
            }
        } else {
            let cached = max(0, intValue(inputDetails?["cached_tokens"]) ?? 0)
            cachedInput = min(cached, totalPrompt)
            uncachedInput = max(0, totalPrompt - cachedInput)
        }

        let rawReasoning = max(0, intValue(outputDetails?["reasoning_tokens"]) ?? 0)
        let thinkingTokens = min(rawReasoning, totalCompletion)
        let visibleOutputTokens = max(0, totalCompletion - thinkingTokens)

        // OpenRouter returns exact USD cost directly inside `usage.cost`.
        let reportedCost = doubleValue(usage["cost"])
        let reportedCurrency: String? = reportedCost != nil ? "USD" : nil

        let metrics = APIUsageMetrics(
            inputTokens: uncachedInput,
            cachedInputTokens: cachedInput,
            outputTokens: visibleOutputTokens,
            thinkingTokens: thinkingTokens,
            reportedCost: reportedCost,
            reportedCostCurrency: reportedCurrency
        )
        return metrics.hasAnyTokens ? metrics : nil
    }

    private static func parseGoogle(_ payload: [String: Any]) -> APIUsageMetrics? {
        guard let usage = payload["usageMetadata"] as? [String: Any] else { return nil }
        let totalPrompt = max(0, intValue(usage["promptTokenCount"]) ?? 0)
        let cached = min(max(0, intValue(usage["cachedContentTokenCount"]) ?? 0), totalPrompt)
        let uncached = max(0, totalPrompt - cached)
        let output = max(0, intValue(usage["candidatesTokenCount"]) ?? 0)
        let thinking = max(0, intValue(usage["thoughtsTokenCount"]) ?? 0)

        let metrics = APIUsageMetrics(
            inputTokens: uncached,
            cachedInputTokens: cached,
            outputTokens: output,
            thinkingTokens: thinking
        )
        return metrics.hasAnyTokens ? metrics : nil
    }

    private static func parseAnthropic(_ payload: [String: Any]) -> APIUsageMetrics? {
        guard let usage = payload["usage"] as? [String: Any] else { return nil }
        let uncached = max(0, intValue(usage["input_tokens"]) ?? 0)
        let cached = max(0, intValue(usage["cache_read_input_tokens"]) ?? 0)
        let output = max(0, intValue(usage["output_tokens"]) ?? 0)

        let metrics = APIUsageMetrics(
            inputTokens: uncached,
            cachedInputTokens: cached,
            outputTokens: output,
            thinkingTokens: 0
        )
        return metrics.hasAnyTokens ? metrics : nil
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let intVal = value as? Int { return intVal }
        if let number = value as? NSNumber { return number.intValue }
        if let str = value as? String { return Int(str) }
        return nil
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        if let doubleVal = value as? Double { return doubleVal }
        if let number = value as? NSNumber { return number.doubleValue }
        if let str = value as? String { return Double(str) }
        return nil
    }
}
