#if os(macOS)
    import CoreAudio
    import Testing

    @testable import Stet

    @Suite("Audio Device Selection Resolver")
    struct AudioDeviceSelectionResolverTests {
        private let builtIn = TestSupport.builtInMic
        private let usb = TestSupport.usbMic

        @Test func builtInDefaultPrefersBuiltInWhenPresent() {

            let resolution = AudioDeviceSelectionResolver.resolve(
                availableDevices: [usb, builtIn],
                defaultInputDevice: usb,
                preferredAudioInputDeviceUID: nil
            )

            #expect(resolution.preference == .builtInDefault)
            #expect(resolution.activeDevice == builtIn)
            #expect(!resolution.isUsingFallbackBuiltIn)
        }

        @Test func builtInDefaultFallsBackToSystemDefaultWhenNoBuiltInExists() {
            let bluetooth = Stet.AudioHardwareDevice(
                id: 3, uid: "bt", name: "AirPods", transportType: kAudioDeviceTransportTypeBluetooth)

            let resolution = AudioDeviceSelectionResolver.resolve(
                availableDevices: [usb, bluetooth],
                defaultInputDevice: bluetooth,
                preferredAudioInputDeviceUID: nil
            )

            #expect(resolution.preference == .builtInDefault)
            #expect(resolution.activeDevice == bluetooth)
            #expect(!resolution.isUsingFallbackBuiltIn)
        }

        @Test func externalPreferenceUsesMatchingAvailableDevice() {

            let resolution = AudioDeviceSelectionResolver.resolve(
                availableDevices: [builtIn, usb],
                defaultInputDevice: builtIn,
                preferredAudioInputDeviceUID: usb.uid
            )

            #expect(resolution.preference == .external(uid: usb.uid))
            #expect(resolution.activeDevice == usb)
            #expect(!resolution.isUsingFallbackBuiltIn)
        }

        @Test func missingExternalPreferenceFallsBackToBuiltIn() {

            let resolution = AudioDeviceSelectionResolver.resolve(
                availableDevices: [builtIn],
                defaultInputDevice: builtIn,
                preferredAudioInputDeviceUID: usb.uid
            )

            #expect(resolution.preference == .external(uid: usb.uid))
            #expect(resolution.activeDevice == builtIn)
            #expect(resolution.isUsingFallbackBuiltIn)
        }
    }

#endif
