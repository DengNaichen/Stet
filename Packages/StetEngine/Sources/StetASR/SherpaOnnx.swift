// Adapted from swift-api-examples/SherpaOnnx.swift
// Copyright (c) 2023 Xiaomi Corporation

#if canImport(sherpa_onnx)
    import sherpa_onnx
#endif

final class SherpaOnnxSpeakerEmbeddingExtractorWrapper {
    private let extractor: OpaquePointer
    let dimension: Int

    init?(model: String, numThreads: Int) {
        let handle = model.withCString { path in
            "cpu".withCString { provider in
                var config = SherpaOnnxSpeakerEmbeddingExtractorConfig(
                    model: path,
                    num_threads: Int32(numThreads),
                    debug: 0,
                    provider: provider
                )
                return SherpaOnnxCreateSpeakerEmbeddingExtractor(&config)
            }
        }
        guard let handle else { return nil }
        extractor = handle
        dimension = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(handle))
    }

    deinit {
        SherpaOnnxDestroySpeakerEmbeddingExtractor(extractor)
    }

    func compute(samples: [Float], sampleRate: Int) -> [Float] {
        guard let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(extractor) else { return [] }
        defer { SherpaOnnxDestroyOnlineStream(stream) }

        SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(sampleRate), samples, Int32(samples.count))
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(extractor, stream) == 1,
            let embedding = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(extractor, stream)
        else { return [] }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(embedding) }

        return Array(UnsafeBufferPointer(start: embedding, count: dimension))
    }
}
