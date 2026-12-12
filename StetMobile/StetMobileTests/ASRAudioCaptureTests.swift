import AVFoundation
import Foundation
import Testing
@testable import StetMobile

struct ASRAudioCaptureTests {
    @Test func builtInStrategyNeverAdvertisesBluetoothInput() {
        let options = ASRAudioInputStrategy.builtInPreferred.categoryOptions

        #expect(options.contains(.mixWithOthers))
        #expect(options.contains(.allowBluetoothA2DP))
        #expect(!options.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            #expect(!options.contains(.bluetoothHighQualityRecording))
        }
    }

    @Test func airPodsStrategyRetainsHFPAndHighQualityRecording() {
        let options = ASRAudioInputStrategy.airPodsHighQuality.categoryOptions

        #expect(options.contains(.mixWithOthers))
        #expect(options.contains(.allowBluetoothHFP))
        if #available(iOS 26.0, *) {
            #expect(options.contains(.bluetoothHighQualityRecording))
        }
    }

    @Test func routeResolutionDistinguishesPreferredInputFromSystemFallback() {
        let builtInType = AVAudioSession.Port.builtInMic.rawValue

        #expect(
            ASRAudioInputStrategy.builtInPreferred.resolve(
                actualInputPortTypes: [builtInType]
            ) == .preferredInputActive
        )
        #expect(
            ASRAudioInputStrategy.builtInPreferred.resolve(
                actualInputPortTypes: [AVAudioSession.Port.bluetoothHFP.rawValue]
            )
                == .systemFallback(
                    actualInputPortTypes: [AVAudioSession.Port.bluetoothHFP.rawValue]
                )
        )
    }

    @Test func prepareKeepsHardwareWarmWhileStartAndStopOnlyGateFrames() async throws {
        let hardware = TestASRAudioCaptureHardware()
        let capture = PersistentASRAudioCapture(
            strategy: .builtInPreferred,
            hardware: hardware
        )
        let receivedFrames = LockedFrameCounter()

        try await capture.prepare()
        hardware.emit(.success(ASRAudioFrame(samples: [0.1], level: 0.2)))
        #expect(hardware.prepareCount == 1)
        #expect(hardware.isRunning)
        #expect(receivedFrames.isEmpty)

        let generation = UUID()
        try await capture.start(generation: generation) { result in
            if case .success = result {
                receivedFrames.increment()
            }
        }
        hardware.emit(.success(ASRAudioFrame(samples: [0.2], level: 0.3)))
        #expect(receivedFrames.count == 1)

        do {
            try await capture.start(generation: UUID()) { _ in }
            Issue.record("Expected a second active consumer to be rejected")
        } catch let error as ASRAudioCaptureError {
            #expect(error == .consumerAlreadyActive)
        }

        capture.stop(generation: generation)
        hardware.emit(.success(ASRAudioFrame(samples: [0.3], level: 0.4)))
        #expect(hardware.isRunning)
        #expect(receivedFrames.count == 1)

        capture.teardown()
        #expect(!hardware.isRunning)
        #expect(hardware.teardownCount == 1)
    }

    @Test func teardownFollowedByPrepareRestartsCaptureCleanly() async throws {
        let hardware = TestASRAudioCaptureHardware()
        let capture = PersistentASRAudioCapture(
            strategy: .builtInPreferred,
            hardware: hardware
        )
        let receivedFrames = LockedFrameCounter()

        try await capture.prepare()
        #expect(hardware.isRunning)

        capture.teardown()
        #expect(!hardware.isRunning)
        #expect(hardware.teardownCount == 1)

        try await capture.prepare()
        #expect(hardware.isRunning)
        #expect(hardware.prepareCount == 2)

        try await capture.start(generation: UUID()) { result in
            if case .success = result {
                receivedFrames.increment()
            }
        }
        hardware.emit(.success(ASRAudioFrame(samples: [0.2], level: 0.4)))
        #expect(receivedFrames.count == 1)

        capture.teardown()
    }

    @Test func systemFallbackStillDeliversFrames() async throws {
        let fallback = ASRAudioRouteResolution.systemFallback(
            actualInputPortTypes: [AVAudioSession.Port.bluetoothHFP.rawValue]
        )
        let hardware = TestASRAudioCaptureHardware(routeResolution: fallback)
        let capture = PersistentASRAudioCapture(
            strategy: .builtInPreferred,
            hardware: hardware
        )
        let receivedFrames = LockedFrameCounter()

        try await capture.prepare()
        try await capture.start(generation: UUID()) { result in
            if case .success = result {
                receivedFrames.increment()
            }
        }
        hardware.emit(.success(ASRAudioFrame(samples: [0.2], level: 0.3)))

        #expect(hardware.prepareResolution == fallback)
        #expect(receivedFrames.count == 1)
        capture.teardown()
    }

    @Test func resetRebuildsHardwareWithoutDroppingTheActiveConsumer() async throws {
        let hardware = TestASRAudioCaptureHardware()
        let capture = PersistentASRAudioCapture(
            strategy: .builtInPreferred,
            hardware: hardware
        )
        let receivedFrames = LockedFrameCounter()

        try await capture.prepare()
        try await capture.start(generation: UUID()) { result in
            if case .success = result {
                receivedFrames.increment()
            }
        }
        hardware.emit(.success(ASRAudioFrame(samples: [0.1], level: 0.2)))

        try await capture.reset()
        hardware.emit(.success(ASRAudioFrame(samples: [0.2], level: 0.3)))

        #expect(hardware.rebuildCount == 1)
        #expect(receivedFrames.count == 2)
        capture.teardown()
    }

    @Test func routeRecoveryCoalescesRepeatedNotificationsAndPreservesHandler() async throws {
        let hardware = TestASRAudioCaptureHardware(suspendsRebuilds: true)
        let capture = PersistentASRAudioCapture(
            strategy: .builtInPreferred,
            hardware: hardware
        )
        let receivedFrames = LockedFrameCounter()
        var rebuildStarts = hardware.rebuildStarts.makeAsyncIterator()
        var rebuildFinishes = hardware.rebuildFinishes.makeAsyncIterator()

        try await capture.prepare()
        try await capture.start(generation: UUID()) { result in
            if case .success = result {
                receivedFrames.increment()
            }
        }

        capture.receiveRouteChange(reason: .oldDeviceUnavailable)
        _ = try #require(await rebuildStarts.next())
        capture.receiveRouteChange(reason: .newDeviceAvailable)
        capture.receiveRouteChange(reason: .newDeviceAvailable)
        hardware.resumeNextRebuild()
        _ = try #require(await rebuildFinishes.next())

        _ = try #require(await rebuildStarts.next())
        #expect(hardware.rebuildCount == 2)
        hardware.resumeNextRebuild()
        _ = try #require(await rebuildFinishes.next())

        hardware.emit(.success(ASRAudioFrame(samples: [0.4], level: 0.5)))
        #expect(receivedFrames.count == 1)

        capture.receiveRouteChange(reason: .routeConfigurationChange)
        #expect(hardware.rebuildCount == 2)
        capture.teardown()
    }
}
