import Foundation
import CoreAudio

/// Hardware/system boundary for session routing. Session policy and actual
/// transition methods run unchanged when tests supply a simulated microphone,
/// capture inputs and process catalog.
@MainActor
struct CallRoutingDependencies {
    var listSources: () -> [Source] = { Source.list() }
    var presence: (Source) -> Source.Presence = { $0.presence() }
    var loopback: (Source, AudioDeviceID?) -> SharedLoopbackSafety.State = { SharedLoopbackSafety.observe(source: $0, expected: $1) }
    var devices: () -> [Device] = { HAL.devices() }
    var defaultMic: () -> AudioDeviceID = { HAL.defaultID(true) }
    var defaultOutput: () -> AudioDeviceID = { HAL.defaultID(false) }
    var callDevices: (Source) -> CallAudioDevices = { CallAudioDevices.observe($0) }
    var makeRecorder: ([String: Any]) throws -> SessionRecording = { try SessionRecording(metadata: $0) }
    var makeRecordingInputs: () -> any RecordingInputs = { OriginalRecordingInputs() }
    // Substitute hardware graph construction only, after consent, source and
    // loopback checks have succeeded. Ordinary app sessions always use Flow.
    var startOutgoingGraph: ((Device, Device, OutgoingMode) -> Void)? = nil
    var persistMic: ((String, Bool) -> Void)? = nil
}
