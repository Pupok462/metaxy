import CoreAudio

/// Only streams belonging to the selected application (including its verified
/// helpers). Never infer a call route from another application's audio.
struct CallAudioDevices {
    var inputs: Set<AudioDeviceID> = []
    var outputs: Set<AudioDeviceID> = []

    static func observe(_ source: Source) -> Self {
        var result = Self()
        for object in source.matchingProcesses().ids {
            if HAL.number(object, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1 {
                result.inputs.formUnion(HAL.ids(kAudioProcessPropertyDevices, on: object, scope: kAudioObjectPropertyScopeInput))
            }
            if HAL.number(object, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 {
                result.outputs.formUnion(HAL.ids(kAudioProcessPropertyDevices, on: object, scope: kAudioObjectPropertyScopeOutput))
            }
        }
        return result
    }
}

/// Remember a positively observed physical route through silence, mute and the
/// switch to Metaxy's input. Forget it on relaunch/source/default changes.
/// A virtual mic reveals no information about the physical mic feeding it.
struct CallDeviceFollowing {
    private var source: Source?
    private var microphoneUID: String?
    private var outputUID: String?
    private var defaultMic: AudioDeviceID = 0
    private var defaultOutput: AudioDeviceID = 0

    mutating func resolve(source nextSource: Source?, observation: CallAudioDevices,
                          devices: [Device], defaultMic nextMic: AudioDeviceID,
                          defaultOutput nextOutput: AudioDeviceID) -> (mic: AudioDeviceID, output: AudioDeviceID) {
        if source != nextSource {
            microphoneUID = nil; outputUID = nil
            source = nextSource
        }
        if defaultMic != nextMic { microphoneUID = nil }
        if defaultOutput != nextOutput { outputUID = nil }
        defaultMic = nextMic; defaultOutput = nextOutput

        if nextSource != nil {
            // Multiple streams/tabs may use different devices. Do not guess.
            if observation.inputs.count == 1,
               let mic = devices.first(where: { observation.inputs.contains($0.id) && $0.microphone }) {
                microphoneUID = mic.uid
            } else if observation.inputs.count > 1 { microphoneUID = nil }
            if observation.outputs.count == 1,
               let output = devices.first(where: { observation.outputs.contains($0.id) && $0.speaker && !($0.headphones && $0.outputJackConnected == false) }) {
                outputUID = output.uid
            } else if observation.outputs.count > 1 { outputUID = nil }
        }
        return (devices.first(where: { $0.uid == microphoneUID && $0.microphone })?.id ?? nextMic,
                devices.first(where: { $0.uid == outputUID && $0.speaker && !($0.headphones && $0.outputJackConnected == false) })?.id ?? nextOutput)
    }
}
