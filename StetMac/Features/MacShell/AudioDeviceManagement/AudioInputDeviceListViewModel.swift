#if os(macOS)
    import Combine
    import Foundation
    import Observation

    /// Presentation facade over the shared audio input device selection.
    @MainActor
    @Observable
    final class AudioInputDeviceListViewModel {
        private let deviceManager: AudioDeviceSelectionManager
        private let selected: PresentationValue<AudioHardwareDevice?>
        private let devices: PresentationValue<[AudioHardwareDevice]>

        init(deviceManager: AudioDeviceSelectionManager = .shared) {
            self.deviceManager = deviceManager
            selected = PresentationValue(deviceManager.selectedDevice, updates: deviceManager.$selectedDevice)
            devices = PresentationValue(deviceManager.availableDevices, updates: deviceManager.$availableDevices)
        }

        var selectedDevice: AudioHardwareDevice? { selected.value }
        var externalDevices: [AudioHardwareDevice] { devices.value.filter { !$0.isBuiltIn } }

        /// Refreshes the device list and keeps it current while a device UI is visible.
        func startMonitoring() {
            deviceManager.refreshDevices()
            AudioDeviceChangeMonitor.shared.startMonitoring()
        }

        func stopMonitoring() { AudioDeviceChangeMonitor.shared.stopMonitoring() }

        func refreshDevices() { deviceManager.refreshDevices() }

        func selectDevice(_ device: AudioHardwareDevice) { deviceManager.selectDevice(device) }

        func selectBuiltInDefault() { deviceManager.selectBuiltInDefault() }
    }
#endif
