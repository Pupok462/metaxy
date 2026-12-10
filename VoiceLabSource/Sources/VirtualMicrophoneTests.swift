import CoreAudio

enum VirtualMicrophoneTests {
    static func run() {
        let between = Device(id: 901, uid: VirtualMicrophone.legacyUID, name: "Metaxy",
                             input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        let blackHole = Device(id: 902, uid: "BlackHole2ch_UID", name: "BlackHole 2ch",
                               input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        let physical = Device(id: 903, uid: "usb-mic", name: "Metaxy",
                              input: 2, output: 2, transport: kAudioDeviceTransportTypeUSB)
        let unknown = Device(id: 904, uid: "unknown", name: "Other virtual audio",
                             input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        SelfTests.assert(between.loopback && !between.microphone && !between.speaker,
                         "virtual mic: Metaxy cannot enter physical input/output lists")
        SelfTests.assert(physical.microphone && !physical.loopback && !unknown.loopback,
                         "virtual mic: a display name or virtual transport alone cannot admit a route")
        SelfTests.assert(VirtualMicrophone.preferred(in: [blackHole, between]) == between,
                         "virtual mic: fresh selection prefers Metaxy over BlackHole")
        SelfTests.assert(VirtualMicrophone.preferred(in: [between, blackHole], selected: blackHole.uid) == blackHole,
                         "virtual mic: installing Metaxy preserves saved BlackHole selection")
        SelfTests.assert(VirtualMicrophone.preferred(in: [between], selected: blackHole.uid) == nil,
                         "virtual mic: a missing saved route never silently migrates")
        SelfTests.assert(VirtualMicrophone.preferred(in: [blackHole]) == blackHole,
                         "virtual mic: existing BlackHole-only installations remain supported")
        let native = Device(id: 906, uid: VirtualMicrophone.nativeUID, name: "Metaxy",
                            input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        SelfTests.assert(native.loopback && !native.microphone && !native.speaker,
                         "virtual mic: native exact UID is a call route only")
        SelfTests.assert(VirtualMicrophone.provider(for: native) == .native &&
                         VirtualMicrophone.provider(for: between) == .legacy,
                         "virtual mic: distinct providers share no private implementation")
        SelfTests.assert(VirtualMicrophone.preferred(in: [native, between, blackHole]) == between &&
                         VirtualMicrophone.preferred(in: [native, blackHole]) == blackHole &&
                         VirtualMicrophone.preferred(in: [native]) == nil,
                         "virtual mic: native installation never becomes an automatic default")
        SelfTests.assert(VirtualMicrophone.preferred(in: [native, between], selected: native.uid) == native &&
                         VirtualMicrophone.preferred(in: [between], selected: native.uid) == nil &&
                         VirtualMicrophone.preferred(in: [], selected: native.uid) == nil,
                         "virtual mic: explicit native selection persists with no missing-UID fallback")
        for input in [0, 1, 3] {
            let invalid = Device(id: 907, uid: native.uid, name: "BlackHole loopback", input: input,
                                 output: 2, transport: kAudioDeviceTransportTypeVirtual)
            SelfTests.assert(!invalid.loopback, "virtual mic: native UID cannot bypass channel validation through its name")
        }
        let impostor = Device(id: 908, uid: native.uid, name: "Metaxy", input: 2, output: 2,
                              transport: kAudioDeviceTransportTypeUSB)
        SelfTests.assert(!impostor.loopback, "virtual mic: native requires virtual transport")
        for active in [false, true] { for diagnostic in [false, true] {
            SelfTests.assert((VirtualMicrophone.selection(native.uid, in: [native, between], active: active,
                             diagnosticBusy: diagnostic) != nil) == (!active && !diagnostic),
                             "virtual mic: selection is denied throughout calls and diagnostics")
        }}
        SelfTests.assert(VirtualMicrophone.selection("missing", in: [native], active: false, diagnosticBusy: false) == nil,
                         "virtual mic: stale picker row never selects a fallback")
        for channels in [(0, 2), (2, 0)] {
            let incomplete = Device(id: 905, uid: between.uid, name: "Metaxy", input: channels.0,
                                    output: channels.1, transport: kAudioDeviceTransportTypeVirtual)
            SelfTests.assert(!incomplete.loopback && VirtualMicrophone.preferred(in: [incomplete]) == nil,
                             "virtual mic: route requires both playback and capture channels")
        }
    }
}
