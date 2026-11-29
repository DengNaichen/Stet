import Testing
@testable import StetCore

struct TranscriptFinalizerTests {
    @Test(
        arguments: [
            ("你好,世界.", "zh", "你好，世界"),
            ("Hello，world。", "en", "Hello,world"),
            ("こんにちは,世界.", "ja", "こんにちは、世界"),
            ("Stet 很好用,真的.", "zh-Hans", "Stet 很好用，真的"),
            ("  done  ", nil, "done"),
        ] as [(String, String?, String)])
    func normalizeModeFixesWidthAndStripsOnePeriod(input: String, language: String?, expected: String) {
        #expect(
            TranscriptFinalizer.finalize(input, languageCode: language, punctuationWidth: .normalize) == expected
        )
    }

    @Test
    func preserveModeKeepsWidthButStillStripsPeriod() {
        #expect(
            TranscriptFinalizer.finalize("Ship it, 好的.", languageCode: "zh", punctuationWidth: .preserve)
                == "Ship it, 好的"
        )
    }

    @Test
    func stripsOnlyOneTrailingPeriodAndKeepsOtherTerminators() {
        #expect(TranscriptFinalizer.finalize("Wait...", languageCode: "en", punctuationWidth: .preserve) == "Wait..")
        #expect(TranscriptFinalizer.finalize("真的吗？", languageCode: "zh", punctuationWidth: .preserve) == "真的吗？")
        #expect(TranscriptFinalizer.finalize("Great!", languageCode: "en", punctuationWidth: .normalize) == "Great!")
    }

    @Test
    func periodOnlyTranscriptBecomesEmpty() {
        #expect(TranscriptFinalizer.finalize(" 。 ", languageCode: "zh", punctuationWidth: .normalize).isEmpty)
    }

    @Test
    func cloudProvidersPreservePunctuationAndLocalPathsNormalize() {
        for provider in DictationProvider.allCases where provider != .appleIntelligence {
            #expect(TranscriptFinalizer.PunctuationWidth.forRewriteProvider(provider) == .preserve)
        }
        #expect(TranscriptFinalizer.PunctuationWidth.forRewriteProvider(.appleIntelligence) == .normalize)
        #expect(TranscriptFinalizer.PunctuationWidth.forRewriteProvider(nil) == .normalize)
    }
}
