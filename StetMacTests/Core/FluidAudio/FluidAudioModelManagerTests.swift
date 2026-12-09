import FluidAudio
import Testing

@testable import Stet

struct FluidAudioModelManagerTests {
    @Test func registryFailureRetriesTheOfficialHost() async throws {
        let attempts = RegistryAttempts()
        let result = try await FluidAudioModelManager.withRegistryFallback(prefersChina: true) {
            let attempt = await attempts.record(ModelRegistry.baseURL)
            if attempt == 1 { throw TestError.expected }
            return "loaded"
        }
        #expect(result == "loaded")
        #expect(await attempts.hosts == ["https://hf-mirror.com", "https://huggingface.co"])
    }

    @Test func cancellationSkipsTheFallbackHost() async throws {
        let attempts = RegistryAttempts()
        await #expect(throws: CancellationError.self) {
            try await FluidAudioModelManager.withRegistryFallback(prefersChina: true) {
                _ = await attempts.record(ModelRegistry.baseURL)
                throw CancellationError()
            } as Void
        }
        #expect(await attempts.hosts == ["https://hf-mirror.com"])
    }
}

private actor RegistryAttempts {
    private(set) var hosts: [String] = []

    func record(_ host: String) -> Int {
        hosts.append(host)
        return hosts.count
    }
}
