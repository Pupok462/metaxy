import CoreAudio

/// Discovery uses public HAL properties only; neither provider is linked into the app.
enum VirtualMicrophone {
    static let legacyUID = "Between_UID"
    static let nativeUID = "audio.between.virtual-microphone.native.v1"

    enum Provider { case legacy, native }

    static func provider(for device: Device) -> Provider? {
        guard device.transport == kAudioDeviceTransportTypeVirtual else { return nil }
        if device.uid == nativeUID {
            return device.input == 2 && device.output == 2 ? .native : nil
        }
        if device.uid == legacyUID && device.input > 0 && device.output > 0 { return .legacy }
        return nil
    }

    static func isMetaxy(_ device: Device) -> Bool { provider(for: device) != nil }

    static func detail(for device: Device) -> String {
        switch provider(for: device) {
        case .native: return "Native · экспериментальный"
        case .legacy: return "Legacy"
        case nil: return ""
        }
    }

    /// Installing Native never migrates a saved route or makes it the fresh default.
    /// A missing saved UID must be resolved explicitly, including during hot removal.
    static func preferred(in devices: [Device], selected: String = "") -> Device? {
        let eligible = devices.filter(\.loopback)
        if !selected.isEmpty { return eligible.first { $0.uid == selected } }
        let defaults = eligible.filter { $0.uid != nativeUID }
        return defaults.first { provider(for: $0) == .legacy }
            ?? defaults.first { $0.name == "BlackHole 2ch" }
            ?? defaults.first
    }

    /// One policy for UI selection and offline acceptance. It grants no call consent.
    static func selection(_ uid: String, in devices: [Device], active: Bool, diagnosticBusy: Bool) -> Device? {
        guard !active && !diagnosticBusy else { return nil }
        return preferred(in: devices, selected: uid)
    }
}
