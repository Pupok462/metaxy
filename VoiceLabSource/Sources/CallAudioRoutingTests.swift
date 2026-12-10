import Foundation
import CoreAudio

@MainActor enum CallAudioRoutingTests {
    static func run() {
        func check(_ value: Bool, _ message: String) { SelfTests.assert(value, "device following: " + message) }
        let builtIn = Device(id: 901, uid: "builtin", name: "Mac", input: 1, output: 2, transport: kAudioDeviceTransportTypeBuiltIn)
        let headset = Device(id: 902, uid: "headset", name: "Headset", input: 1, output: 2, transport: kAudioDeviceTransportTypeUSB)
        let bus = Device(id: 903, uid: VirtualMicrophone.legacyUID, name: "Metaxy", input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        let all = [builtIn, headset, bus]
        let call = Source(id: 910, name: "Call", bundle: "test.call", launchDate: Date(timeIntervalSince1970: 1))
        var policy = CallDeviceFollowing()
        func resolve(_ observed: CallAudioDevices = .init(), source: Source? = call,
                     devices: [Device] = all, system: Device = builtIn) -> (mic: AudioDeviceID, output: AudioDeviceID) {
            policy.resolve(source: source, observation: observed, devices: devices, defaultMic: system.id, defaultOutput: system.id)
        }
        var route = resolve()
        check(route.mic == builtIn.id && route.output == builtIn.id, "system defaults apply before the call exposes a route")
        route = resolve(.init(inputs: [headset.id], outputs: [headset.id]))
        check(route.mic == headset.id && route.output == headset.id, "call headset wins over different macOS defaults")
        route = resolve(.init(inputs: [bus.id]))
        check(route.mic == headset.id && route.output == headset.id, "virtual call input and silence preserve known physical routes")
        route = resolve(devices: [builtIn, bus])
        check(route.mic == builtIn.id && route.output == builtIn.id, "unplugged devices fall back to available system hardware")
        route = resolve(.init(inputs: [builtIn.id, headset.id], outputs: [builtIn.id, headset.id]))
        check(route.mic == builtIn.id && route.output == builtIn.id, "ambiguous call streams do not choose an arbitrary device")
        _ = resolve(.init(inputs: [headset.id], outputs: [headset.id]))
        let relaunched = Source(id: call.id, name: call.name, bundle: call.bundle, launchDate: Date(timeIntervalSince1970: 2))
        route = resolve(source: relaunched)
        check(route.mic == builtIn.id && route.output == builtIn.id, "PID reuse never inherits the previous call's devices")
        _ = resolve(.init(inputs: [builtIn.id], outputs: [builtIn.id]))
        route = resolve(system: headset)
        check(route.mic == headset.id && route.output == headset.id, "changed system defaults replace cached silent-call routes")
        route = resolve(.init(inputs: [bus.id], outputs: [bus.id]), source: nil)
        check(route.mic == builtIn.id && route.output == builtIn.id, "no selected call cannot supply an observed route")
        route = resolve(.init(inputs: [bus.id], outputs: [bus.id]))
        check(route.mic == builtIn.id && route.output == builtIn.id, "virtual input and output never replace physical hardware")

        let suite = "VoiceLab.DeviceFollowingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var observation = CallAudioDevices(inputs: [headset.id], outputs: [headset.id])
        var dependencies = CallRoutingDependencies()
        dependencies.defaultMic = { builtIn.id }; dependencies.defaultOutput = { builtIn.id }
        dependencies.callDevices = { source in
            check(source == call, "session observes only its selected source")
            return observation
        }
        let vm = Interpreter(routing: dependencies, defaults: defaults)
        vm.sources = [call]; vm.sourceID = call.id; vm.devices = all
        vm.followCallDevices()
        check(vm.micUID == headset.uid && vm.speakerUID == headset.uid, "session resolves both automatic routes together")
        check(vm.selectMicrophone(builtIn.uid), "manual microphone can be selected")
        vm.selectSpeaker(builtIn.uid)
        vm.followCallDevices()
        check(vm.micUID == builtIn.uid && vm.speakerUID == builtIn.uid && !vm.autoMic && !vm.autoSpeaker,
              "explicit microphone and output survive automatic route refresh")
        check(vm.selectMicrophone(nil), "return to automatic microphone succeeds")
        vm.selectSpeaker(nil)
        check(vm.micUID == headset.uid && vm.speakerUID == headset.uid && vm.autoMic && vm.autoSpeaker,
              "advanced controls restore call following in both directions")
        observation = .init(inputs: [bus.id], outputs: [builtIn.id])
        vm.followCallDevices()
        check(vm.micUID == headset.uid && vm.speakerUID == builtIn.uid,
              "call output can change independently while physical microphone stays known")
        check(!vm.selectMicrophone(bus.uid), "virtual microphone cannot be manually selected as voice source")
        vm.autoMic = false; vm.autoSpeaker = false; vm.micUID = "missing-mic"; vm.speakerUID = "missing-output"
        vm.followCallDevices()
        check(vm.micUID == "missing-mic" && vm.speakerUID == "missing-output", "missing manual routes never silently fall back")

        vm.restoreCallTransmissionPreference()
        check(vm.duplex && vm.outgoingMode == .original, "new profiles always have the bundled call route")
        defaults.set(false, forKey: "duplex")
        vm.restoreCallTransmissionPreference()
        check(vm.duplex && vm.outgoingMode == .muted && defaults.bool(forKey: "duplex"),
              "legacy disabled transmission migrates to a visible, reversible mute")
        vm.restoreCallTransmissionPreference()
        check(vm.outgoingMode == .muted, "restoring the new profile preserves its mute")
        vm.selectOutgoingMode(.original)
        vm.restoreCallTransmissionPreference()
        check(vm.duplex && vm.outgoingMode == .original, "unmuting does not resurrect the obsolete disabled route")

        vm.virtualUID = "missing"
        vm.active = true
        check(!vm.restoreCallTransmission() && vm.virtualUID == "missing", "repair cannot change the route during a call")
        vm.active = false
        check(vm.canRestoreCallTransmission && vm.restoreCallTransmission() && vm.virtualUID == bus.uid,
              "an explicit repair selects the installed bundled route without a driver picker")
        check(!vm.canRestoreCallTransmission && !vm.restoreCallTransmission(), "a valid saved call route is preserved")
        vm.devices = [builtIn, headset]
        check(!vm.canRestoreCallTransmission && !vm.restoreCallTransmission(), "repair never selects arbitrary hardware or an uninstalled driver")

        let native = Device(id: 904, uid: VirtualMicrophone.nativeUID, name: bus.name,
                            input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        vm.devices = [native, bus]; vm.virtualUID = bus.uid; vm.consent = true
        check(vm.selectVirtualMicrophone(native.uid) && vm.virtualUID == native.uid && !vm.consent,
              "an explicit idle native choice distinguishes identical labels and resets consent")
        check(defaults.string(forKey: "virtualUID") == native.uid, "an explicit native choice persists its exact UID")
        vm.consent = true
        check(vm.selectVirtualMicrophone(native.uid) && vm.consent,
              "reselecting the current route does not invalidate existing idle consent")
        check(vm.selectVirtualMicrophone(bus.uid) && vm.virtualUID == bus.uid && !vm.consent,
              "the native opt-in remains reversible by an explicit idle legacy choice")
        vm.consent = true; vm.active = true
        check(!vm.selectVirtualMicrophone(native.uid) && vm.virtualUID == bus.uid && vm.consent &&
              defaults.string(forKey: "virtualUID") == bus.uid, "API attempts cannot switch or persist routes during a call")
        vm.active = false; vm.checking = true
        check(!vm.selectVirtualMicrophone(native.uid) && vm.virtualUID == bus.uid && vm.consent,
              "diagnostics lock provider selection without changing consent")
        vm.checking = false
        check(!vm.selectVirtualMicrophone("") && !vm.selectVirtualMicrophone("missing") && vm.virtualUID == bus.uid && vm.consent,
              "an empty or stale picker value never resolves to a default")
        let renamedNative = Device(id: native.id, uid: native.uid, name: "Renamed native route",
                                   input: 2, output: 2, transport: kAudioDeviceTransportTypeVirtual)
        vm.devices = [renamedNative, bus]
        check(vm.selectVirtualMicrophone(native.uid) && vm.virtualUID == native.uid,
              "display name changes do not affect an explicit native UID")
        vm.devices = [bus]; vm.consent = true
        check(!vm.selectVirtualMicrophone(native.uid) && vm.virtualUID == native.uid && vm.consent,
              "hot removal preserves the missing saved native route without a legacy fallback")
        vm.devices = []
        check(!vm.selectVirtualMicrophone(bus.uid) && vm.virtualUID == native.uid,
              "no installed provider cannot change the missing saved route")
    }
}
