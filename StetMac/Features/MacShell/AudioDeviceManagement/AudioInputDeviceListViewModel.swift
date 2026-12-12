#if os(macOS)
    import Combine
    import Foundation
    import Observation

    /// Presentation facade over the shared audio input device selection.
    @MainActor
    @Observable
    final class AudioInputDeviceListViewModel {
        private let deviceManager: AudioDeviceSelectionManager
        private(set) var selectedDevice: AudioHardwareDevice?
        private var availableDevices: [AudioHardwareDevice]
        @ObservationIgnored private var selectedDeviceSubscription: AnyCancellable?
        @ObservationIgnored private var availableDevicesSubscription: AnyCancellable?

        init(deviceManager: AudioDeviceSelectionManager = .shared) {
            self.deviceManager = deviceManager
            selectedDevice = deviceManager.selectedDevice
            availableDevices = deviceManager.availableDevices
            selectedDeviceSubscription = deviceManager.$selectedDevice.sink { [weak self] in
                self?.selectedDevice = $0
            }
            availableDevicesSubscription = deviceManager.$availableDevices.sink { [weak self] in
                self?.availableDevices = $0
            }
        }

        var externalDevices: [AudioHardwareDevice] { availableDevices.filter { !$0.isBuiltIn } }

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
