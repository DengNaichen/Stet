import Foundation
import os
import StetCore

typealias DictationSecretStore = StetCore.DictationSecretStore

enum MacTestEnvironment {
    nonisolated static var isRunningUnitTests: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
    }
}

struct InMemoryDictationSecretStore: DictationSecretStore {
    private nonisolated let values = OSAllocatedUnfairLock(initialState: [String: String]())

    nonisolated func loadString(forAccount account: String) throws -> String? {
        values.withLock { $0[account] }
    }

    nonisolated func saveString(_ value: String, forAccount account: String) throws {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        values.withLock { $0[account] = trimmed.isEmpty ? nil : trimmed }
    }

    nonisolated func deleteString(forAccount account: String) throws {
        values.withLock { $0[account] = nil }
    }
}
