#if os(macOS)
    @preconcurrency import AVFoundation
    import DequeModule
    import Foundation

    struct MacAudioFileRecordingOutcome: Sendable {
        let writtenFrameCount: AVAudioFramePosition
        let didWriteAudio: Bool
        let captureDiagnosticsSummary: String?

        nonisolated static let empty = Self(
            writtenFrameCount: 0,
            didWriteAudio: false,
            captureDiagnosticsSummary: nil
        )
    }

    enum MacNormalizedAudioSamples {
        nonisolated static func read(from url: URL, allowConversion: Bool = false) throws -> [Float] {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = file.processingFormat
            let normalized = format.channelCount == 1 && abs(format.sampleRate - 16_000) < 1
            guard normalized || allowConversion, file.length > 0, let count = AVAudioFrameCount(exactly: file.length),
                let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count)
            else { throw LinearPCMConversion.ConversionError.outputBufferCreationFailed }
            try file.read(into: input)
            if normalized { return samples(from: input) }
            guard let output = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                let converter = AVAudioConverter(from: format, to: output)
            else { throw LinearPCMConversion.ConversionError.conversionFailed }
            return try samples(from: LinearPCMConversion.convert(input, using: converter, outputFormat: output))
        }

        nonisolated static func samples(from buffer: AVAudioPCMBuffer) -> [Float] {
            let count = Int(buffer.frameLength)
            guard count > 0 else { return [] }

            switch buffer.format.commonFormat {
            case .pcmFormatFloat32:
                guard let values = buffer.floatChannelData?[0] else { return [] }
                return Array(UnsafeBufferPointer(start: values, count: count))
            case .pcmFormatInt16:
                guard let values = buffer.int16ChannelData?[0] else { return [] }
                return UnsafeBufferPointer(start: values, count: count).map {
                    Float($0) / Float(Int16.max)
                }
            case .pcmFormatInt32:
                guard let values = buffer.int32ChannelData?[0] else { return [] }
                return UnsafeBufferPointer(start: values, count: count).map {
                    Float($0) / Float(Int32.max)
                }
            default:
                return []
            }
        }
    }

    nonisolated final class MacNormalizedAudioCaptureSession: @unchecked Sendable {
        struct ConversionResult {
            let buffer: AVAudioPCMBuffer
            let didCreateConverter: Bool
        }

        // Conversion runs on the callback queue; close runs on the control executor.
        private let lock = NSLock()
        nonisolated let outputFormat: AVAudioFormat
        private var converter: AVAudioConverter?
        private var inputFormatSignature: String?

        nonisolated init(outputFormat: AVAudioFormat) {
            self.outputFormat = outputFormat
        }

        nonisolated func convert(_ input: AVAudioPCMBuffer) throws -> ConversionResult {
            let snapshot = try lock.withLock { () throws -> (AVAudioConverter, Bool) in
                let signature = Self.formatSignature(input.format)
                let didCreate = signature != inputFormatSignature || converter == nil
                if didCreate {
                    guard
                        let converter = LinearPCMConversion.makeConverter(
                            from: input.format,
                            to: outputFormat
                        )
                    else {
                        throw LinearPCMConversion.ConversionError.conversionFailed
                    }
                    self.converter = converter
                    inputFormatSignature = signature
                }
                guard let converter else {
                    throw LinearPCMConversion.ConversionError.conversionFailed
                }
                return (converter, didCreate)
            }

            return try ConversionResult(
                buffer: LinearPCMConversion.convert(
                    input,
                    using: snapshot.0,
                    outputFormat: outputFormat
                ),
                didCreateConverter: snapshot.1
            )
        }

        nonisolated func close() {
            lock.withLock {
                converter = nil
                inputFormatSignature = nil
            }
        }

        private nonisolated static func formatSignature(_ format: AVAudioFormat) -> String {
            "\(String(describing: format.commonFormat)):\(Int(format.sampleRate)):\(format.channelCount):\(format.isInterleaved)"
        }
    }

    nonisolated final class MacAudioFileRecordingSession: @unchecked Sendable {
        struct BufferIngestionResult: Sendable {
            let didWriteAudioFrames: Bool
        }

        private enum Configuration {
            nonisolated static let pendingAudioLimitSeconds: Double = 1.5
        }

        private let lock = NSLock()
        nonisolated let outputFormat: AVAudioFormat
        nonisolated private let voiceProcessingEnabled: Bool
        nonisolated private let voiceProcessingFallbackReason: String?
        private var recordingFile: AVAudioFile?
        private var writtenFrameCount: AVAudioFramePosition = 0
        private var didWriteAudio = false
        private var droppedBufferLogCount = 0
        private var hasActivatedCaptureWindow = false
        private var pendingBuffers: Deque<AVAudioPCMBuffer> = []
        private var pendingFrameCount: AVAudioFramePosition = 0

        nonisolated init(
            recordingFile: AVAudioFile,
            outputFormat: AVAudioFormat,
            voiceProcessingEnabled: Bool,
            voiceProcessingFallbackReason: String?
        ) {
            self.recordingFile = recordingFile
            self.outputFormat = outputFormat
            self.voiceProcessingEnabled = voiceProcessingEnabled
            self.voiceProcessingFallbackReason = voiceProcessingFallbackReason
        }

        nonisolated func ingestConvertedBuffer(_ buffer: AVAudioPCMBuffer) throws -> BufferIngestionResult? {
            lock.lock()
            defer { lock.unlock() }

            guard let recordingFile else {
                return nil
            }

            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0 else {
                return BufferIngestionResult(didWriteAudioFrames: false)
            }

            guard hasActivatedCaptureWindow else {
                appendPendingBuffer(buffer)
                return BufferIngestionResult(didWriteAudioFrames: false)
            }

            try writeLocked(buffer, to: recordingFile)
            return BufferIngestionResult(didWriteAudioFrames: true)
        }

        nonisolated func shouldLogDroppedBuffer() -> Bool {
            lock.lock()
            defer { lock.unlock() }

            guard droppedBufferLogCount < 3 else {
                return false
            }

            droppedBufferLogCount += 1
            return true
        }

        nonisolated func activateRecordingWindow() throws {
            lock.lock()
            defer { lock.unlock() }

            guard !hasActivatedCaptureWindow else {
                return
            }

            hasActivatedCaptureWindow = true
            guard let recordingFile else {
                pendingBuffers.removeAll(keepingCapacity: false)
                pendingFrameCount = 0
                return
            }

            for buffer in pendingBuffers {
                try writeLocked(buffer, to: recordingFile)
            }
            pendingBuffers.removeAll(keepingCapacity: false)
            pendingFrameCount = 0
        }

        nonisolated func close() {
            lock.lock()
            recordingFile = nil
            lock.unlock()
        }

        nonisolated func recordingOutcome() -> MacAudioFileRecordingOutcome {
            lock.lock()
            defer { lock.unlock() }

            let diagnostics =
                """
                didWriteAudio=\(didWriteAudio) activated=\(hasActivatedCaptureWindow) \
                writtenFrames=\(writtenFrameCount) pendingFrames=\(pendingFrameCount) \
                voiceProcessingEnabled=\(voiceProcessingEnabled) \
                fallbackReason=\(voiceProcessingFallbackReason ?? "none")
                """

            return MacAudioFileRecordingOutcome(
                writtenFrameCount: writtenFrameCount,
                didWriteAudio: didWriteAudio,
                captureDiagnosticsSummary: diagnostics
            )
        }

        private nonisolated func appendPendingBuffer(_ buffer: AVAudioPCMBuffer) {
            pendingBuffers.append(buffer)
            pendingFrameCount += AVAudioFramePosition(buffer.frameLength)

            let maximumBufferedFrames = AVAudioFramePosition(
                max(outputFormat.sampleRate * Configuration.pendingAudioLimitSeconds, 0)
            )

            guard maximumBufferedFrames > 0 else {
                pendingBuffers.removeAll(keepingCapacity: false)
                pendingFrameCount = 0
                return
            }

            while pendingFrameCount > maximumBufferedFrames, let oldestBuffer = pendingBuffers.first {
                let overflow = pendingFrameCount - maximumBufferedFrames
                if AVAudioFramePosition(oldestBuffer.frameLength) <= overflow {
                    pendingBuffers.removeFirst()
                    pendingFrameCount -= AVAudioFramePosition(oldestBuffer.frameLength)
                    continue
                }

                guard let suffix = Self.suffix(of: oldestBuffer, dropping: AVAudioFrameCount(overflow)) else {
                    pendingBuffers.removeFirst()
                    pendingFrameCount -= AVAudioFramePosition(oldestBuffer.frameLength)
                    continue
                }
                pendingBuffers[0] = suffix
                pendingFrameCount -= overflow
            }
        }

        private nonisolated static func suffix(
            of buffer: AVAudioPCMBuffer,
            dropping droppedFrames: AVAudioFrameCount
        ) -> AVAudioPCMBuffer? {
            guard droppedFrames < buffer.frameLength else { return nil }
            let retainedFrames = buffer.frameLength - droppedFrames
            guard
                let suffix = AVAudioPCMBuffer(
                    pcmFormat: buffer.format,
                    frameCapacity: retainedFrames
                )
            else {
                return nil
            }
            suffix.frameLength = retainedFrames

            let sourceBuffers = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
            let destinationBuffers = UnsafeMutableAudioBufferListPointer(suffix.mutableAudioBufferList)
            guard sourceBuffers.count == destinationBuffers.count else { return nil }

            for index in 0..<sourceBuffers.count {
                guard let source = sourceBuffers[index].mData,
                    let destination = destinationBuffers[index].mData,
                    buffer.frameLength > 0
                else {
                    return nil
                }
                let bytesPerFrame = Int(sourceBuffers[index].mDataByteSize) / Int(buffer.frameLength)
                let offset = Int(droppedFrames) * bytesPerFrame
                let byteCount = Int(retainedFrames) * bytesPerFrame
                memcpy(destination, source.advanced(by: offset), byteCount)
                destinationBuffers[index].mDataByteSize = UInt32(byteCount)
            }
            return suffix
        }

        private nonisolated func writeLocked(_ buffer: AVAudioPCMBuffer, to recordingFile: AVAudioFile) throws {
            try recordingFile.write(from: buffer)
            writtenFrameCount += AVAudioFramePosition(buffer.frameLength)
            didWriteAudio = true
        }
    }
#endif
