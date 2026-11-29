#if os(macOS)
    import Foundation
    import Testing
    import StetAI
    import StetCore

    @testable import Stet

    @MainActor
    struct RewriteModelCatalogStoreTests {
        @Test func snapshotUsesModelFromSharedCatalog() throws {
            let defaults = TestSupport.makeUserDefaults()
            let catalog = RewriteModelCatalog.bundled
            let defaultModel = try #require(catalog.provider(.openAI)?.defaultModelID)
            let settings = DictationSettingsStore(
                defaults: defaults, secretStore: TestSecretStore(),
                rewriteModelCatalog: RewriteModelCatalogSource(catalog))
            try settings.rewriteSettings.saveAPIKey("secret", for: .openAI)

            let snapshot = settings.loadSnapshot()

            #expect(snapshot.resolvedModelID == defaultModel)
            #expect(snapshot.rewriteProviderConfiguration?.model == defaultModel)
            #expect(snapshot.isRewriteEnabled)
        }
    }
#endif
