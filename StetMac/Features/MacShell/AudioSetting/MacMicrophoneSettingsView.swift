#if os(macOS)
    import SwiftUI

    struct MacMicrophoneSettingsView: View {
        @State private var deviceList = AudioInputDeviceListViewModel()
        @StateObject private var microphoneTest = MicrophoneTestViewModel()

        var body: some View {
            LinearPageContainer(title: "Microphone") {
                AudioInputDeviceSettingsSection(
                    deviceList: deviceList,
                    microphoneTestViewModel: microphoneTest
                )
            }

        }
    }
#endif
