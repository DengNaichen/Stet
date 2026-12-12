/// A prewarmed context belongs to its manager. Only release a context created for this call.
nonisolated func withLocalASRContext<Context: Sendable, Output: Sendable>(
    prewarmed: Context?,
    makeTransient: () async throws -> Context,
    release: (Context) async -> Void,
    infer: (Context) async throws -> Output
) async throws -> Output {
    if let prewarmed { return try await infer(prewarmed) }
    let context = try await makeTransient()
    do {
        let output = try await infer(context)
        await release(context)
        return output
    } catch {
        await release(context)
        throw error
    }
}
