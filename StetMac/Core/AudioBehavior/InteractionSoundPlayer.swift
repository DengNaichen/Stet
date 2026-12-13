#if os(macOS)
    import AppKit
    import AVFoundation

    enum InteractionSoundPreset: String, CaseIterable, Codable, Identifiable, Sendable {
        case soft
        case glass
        case tink
        case pop
        case purr
        case submarine

        static let defaultPreset: Self = .soft

        var id: String { rawValue }

        var title: String {
            switch self {
            case .soft:
                return "Soft (Morse)"
            case .glass:
                return "Glass (Hero)"
            case .tink:
                return "Tink"
            case .pop:
                return "Pop"
            case .purr:
                return "Purr"
            case .submarine:
                return "Submarine"
            }
        }

        fileprivate var startPromptResourceName: String {
            switch self {
            case .soft:
                return "DictationStartSoft"
            case .glass:
                return "DictationStartGlass"
            case .tink, .pop, .purr, .submarine:
                // 这些使用系统音效，不需要自定义资源文件
                return ""
            }
        }

        fileprivate var finishPromptResourceName: String {
            switch self {
            case .soft:
                return "DictationEndSoft"
            case .glass, .tink, .pop, .purr, .submarine:
                return ""
            }
        }

        fileprivate var systemSoundName: NSSound.Name {
            switch self {
            case .soft:
                return NSSound.Name("Morse")
            case .glass:
                return NSSound.Name("Hero")
            case .tink:
                return NSSound.Name("Tink")
            case .pop:
                return NSSound.Name("Pop")
            case .purr:
                return NSSound.Name("Purr")
            case .submarine:
                return NSSound.Name("Submarine")
            }
        }

    }

    @MainActor
    protocol InteractionSoundPlaying: AnyObject {
        func playStartPrompt(preset: InteractionSoundPreset) async
        func playFinish(preset: InteractionSoundPreset)
        func playPreview(preset: InteractionSoundPreset)
    }

    private final class PromptSoundPlaybackDelegate: NSObject, AVAudioPlayerDelegate {
        private let onFinish: @MainActor (Bool) -> Void

        init(onFinish: @escaping @MainActor (Bool) -> Void) {
            self.onFinish = onFinish
        }

        func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
            Task { @MainActor in
                onFinish(flag)
            }
        }

        func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
            Task { @MainActor in
                onFinish(false)
            }
        }
    }

    @MainActor
    final class InteractionSoundPlayer: InteractionSoundPlaying {
        typealias StopPlayback = @MainActor () -> Void
        typealias StartPlayback = @MainActor (String, @escaping @MainActor () -> Void) -> StopPlayback?

        private let startPlayback: StartPlayback
        private final class Playback {
            var stop: StopPlayback?
            var continuation: CheckedContinuation<Void, Never>?
        }

        private var activeSounds: [UUID: Playback] = [:]

        init(startPlayback: StartPlayback? = nil) {
            self.startPlayback = startPlayback ?? Self.playBundledSound
        }

        func playStartPrompt(preset: InteractionSoundPreset) async {
            guard !Task.isCancelled else { return }
            if preset.startPromptResourceName.isEmpty {
                playSystemSound(named: preset.systemSoundName)
                return
            }

            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    guard !Task.isCancelled else { return continuation.resume() }
                    startBundledSoundPlayback(
                        resourceName: preset.startPromptResourceName, id: id, continuation: continuation)
                }
            } onCancel: {
                Task { @MainActor in self.finishPlayback(id, cancelled: true) }
            }
        }

        private func finishPlayback(_ id: UUID, cancelled: Bool = false) {
            guard let playback = activeSounds.removeValue(forKey: id) else { return }
            if cancelled { playback.stop?() }
            playback.continuation?.resume()
        }

        func playFinish(preset: InteractionSoundPreset) {
            if !preset.finishPromptResourceName.isEmpty {
                startBundledSoundPlayback(resourceName: preset.finishPromptResourceName)
                return
            }

            playSystemSound(named: preset.systemSoundName)
        }

        func playPreview(preset: InteractionSoundPreset) {
            Task { @MainActor [weak self] in
                await self?.playStartPrompt(preset: preset)
            }
        }

        private func playSystemSound(named name: NSSound.Name) {
            if let sound = NSSound(named: name) {
                sound.play()
                return
            }

            NSSound.beep()
        }

        private func startBundledSoundPlayback(
            resourceName: String, id: UUID = UUID(), continuation: CheckedContinuation<Void, Never>? = nil
        ) {
            let playback = Playback()
            playback.continuation = continuation
            activeSounds[id] = playback
            playback.stop = startPlayback(resourceName) { [weak self] in
                self?.finishPlayback(id)
            }
            if playback.stop == nil { finishPlayback(id) }
        }

        private static func playBundledSound(
            resourceName: String, onFinish: @escaping @MainActor () -> Void
        ) -> StopPlayback? {
            guard let url = Bundle.main.url(forResource: resourceName, withExtension: "wav"),
                let player = try? AVAudioPlayer(contentsOf: url)
            else {
                NSSound.beep()
                return nil
            }
            let delegate = PromptSoundPlaybackDelegate { _ in onFinish() }
            player.delegate = delegate
            player.prepareToPlay()
            guard player.play() else { return nil }
            // AVAudioPlayer holds its delegate weakly. Keep both alive until completion or cancellation.
            return { [delegate] in
                withExtendedLifetime(delegate) { player.stop() }
            }
        }
    }
#endif
