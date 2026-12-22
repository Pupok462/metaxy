import Synchronization
import Foundation
import AppKit
@preconcurrency import AVFoundation
import CoreAudio
import AudioToolbox
import Accelerate
import ScreenCaptureKit
import CoreMedia

struct Device: Identifiable, Equatable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let input: Int
    let output: Int
    let transport: UInt32
    var headphoneTerminal = false
    var outputJackConnected: Bool? = nil

    var headphones: Bool {
        let label = name.lowercased()
        return headphoneTerminal || ["headphone", "headset", "earbuds", "earpods", "airpods", "наушник", "гарнитур"].contains(where: label.contains)
    }

    var virtual: Bool {
        let n=name.lowercased()
        return transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate ||
            ["blackhole","loopback","soundflower","zoomaudiodevice","steam streaming","aggregate","virtual microphone","virtual audio"].contains(where:{n.contains($0)})
    }
    var loopback: Bool {
        if uid == VirtualMicrophone.nativeUID { return VirtualMicrophone.provider(for: self) == .native }
        return input > 0 && output > 0 && (VirtualMicrophone.isMetaxy(self) || name.hasPrefix("BlackHole ") || name.lowercased().contains("loopback")) && virtual
    }
    var microphone: Bool { input > 0 && !virtual && !loopback }
    var speaker: Bool { output > 0 && !virtual && !loopback }
}

enum HAL {
    static func address(_ selector:AudioObjectPropertySelector, _ scope:AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector:selector,mScope:scope,mElement:kAudioObjectPropertyElementMain)
    }
    static func number<T>(_ id:AudioObjectID,_ selector:AudioObjectPropertySelector,_ initial:T, scope:AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var addr = address(selector,scope), value = initial
        var size = UInt32(MemoryLayout<T>.size)
        let status = withUnsafeMutablePointer(to:&value) { AudioObjectGetPropertyData(id,&addr,0,nil,&size,$0) }
        return status == noErr ? value : nil
    }
    static func string(_ id:AudioObjectID,_ selector:AudioObjectPropertySelector) -> String? {
        var addr = address(selector), value:CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to:&value) { AudioObjectGetPropertyData(id,&addr,0,nil,&size,$0) }
        return status == noErr ? value as String? : nil
    }
    static func ids(_ selector: AudioObjectPropertySelector,
                    on object: AudioObjectID = AudioObjectID(kAudioObjectSystemObject),
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(selector, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }
    static func channels(_ id:AudioObjectID,_ scope:AudioObjectPropertyScope)->Int {
        var addr=address(kAudioDevicePropertyStreamConfiguration,scope),size:UInt32=0
        guard AudioObjectGetPropertyDataSize(id,&addr,0,nil,&size)==noErr,size>=UInt32(MemoryLayout<AudioBufferList>.size) else{return 0}
        let raw=UnsafeMutableRawPointer.allocate(byteCount:Int(size),alignment:MemoryLayout<AudioBufferList>.alignment)
        defer{raw.deallocate()}
        guard AudioObjectGetPropertyData(id,&addr,0,nil,&size,raw)==noErr else{return 0}
        return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to:AudioBufferList.self)).reduce(0){$0+Int($1.mNumberChannels)}
    }
    static func devices()->[Device] {
        ids(kAudioHardwarePropertyDevices).compactMap { id in
            if let alive=number(id,kAudioDevicePropertyDeviceIsAlive,UInt32(0)),alive==0{return nil}
            guard let uid=string(id,kAudioDevicePropertyDeviceUID),let name=string(id,kAudioObjectPropertyName) else{return nil}
            var device = Device(id:id,uid:uid,name:name,input:channels(id,kAudioDevicePropertyScopeInput),output:channels(id,kAudioDevicePropertyScopeOutput),transport:number(id,kAudioDevicePropertyTransportType,UInt32(0)) ?? 0)
            if device.speaker {
                let scope = kAudioDevicePropertyScopeOutput
                let streams = ids(kAudioDevicePropertyStreams, on: id, scope: scope)
                device.headphoneTerminal = streams.contains { stream in
                    number(stream, kAudioStreamPropertyTerminalType, UInt32(0)) == kAudioStreamTerminalTypeHeadphones
                }
                device.outputJackConnected = number(id, kAudioDevicePropertyJackIsConnected, UInt32(0), scope: scope).map { $0 != 0 }
            }
            return device
        }.sorted{$0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending}
    }
    static func defaultID(_ input:Bool)->AudioDeviceID {
        number(AudioObjectID(kAudioObjectSystemObject),input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice,AudioDeviceID(0)) ?? 0
    }
    static func alive(_ id:AudioDeviceID)->Bool {
        if let alive=number(id,kAudioDevicePropertyDeviceIsAlive,UInt32(0)){return alive != 0}
        // Some virtual drivers don't implement DeviceIsAlive; enumeration + output
        // route verification still confirms they are present.
        return ids(kAudioHardwarePropertyDevices).contains(id)
    }
    static func check(_ status:OSStatus,_ action:String)throws {
        guard status==noErr else{throw CallError("\(action) (код \(status))")}
    }
}

struct Source: Identifiable, Equatable {
    let id: pid_t
    let name: String
    let bundle: String
    let launchDate: Date?
    init(id: pid_t, name: String, bundle: String, launchDate: Date? = nil) {
        self.id = id; self.name = name; self.bundle = bundle; self.launchDate = launchDate
    }
    static func == (lhs: Source, rhs: Source) -> Bool {
        lhs.id == rhs.id && lhs.bundle == rhs.bundle && lhs.launchDate == rhs.launchDate
    }
    enum Presence: Equatable { case present, missing, replaced, exited }
    func presence() -> Presence {
        guard let app = NSRunningApplication(processIdentifier: id) else { return .missing }
        if app.isTerminated { return .exited }
        guard let runningBundle = app.bundleIdentifier else { return .missing }
        guard runningBundle == bundle else { return .replaced }
        // A PID and bundle alone can be reused by another launch. An app
        // without a verifiable launch identity is never admitted to real capture.
        guard let launchDate, let currentLaunch = app.launchDate else { return .missing }
        guard currentLaunch == launchDate else { return .replaced }
        return .present
    }

    static func selected(active: Bool, pinned: Source?, catalog: [Source], pid: pid_t) -> Source? {
        if active, let pinned { return pinned }
        return catalog.first { $0.id == pid }
    }
    static func list()->[Source] {
        // Polled every 2 s on the main thread: filter on the cheap properties
        // first. `isTerminated` and `launchDate` are synchronous LaunchServices
        // round-trips, so they are only read for the few candidate apps.
        let me = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.compactMap { a in
            guard a.processIdentifier != me, let bundle=a.bundleIdentifier,
                  a.activationPolicy == .regular || MeetingDetector.supported.contains(bundle),
                  !bundle.hasPrefix("local.vladimir.livecalltranslator"), !a.isTerminated,
                  let name=a.localizedName, let launchDate=a.launchDate else{return nil}
            return Source(id:a.processIdentifier,name:name,bundle:bundle,launchDate:launchDate)
        }.sorted{$0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending}
    }
    static func preferred(_ sources:[Source],saved:String?,front:String?)->Source?{
        let callApps=[
            "us.zoom.xos","com.microsoft.teams2","com.microsoft.teams",
            "com.skype.skype","com.hnc.Discord","com.tinyspeck.slackmacgap","ru.keepcoder.Telegram",
            "com.google.Chrome","com.apple.Safari","com.microsoft.edgemac","com.brave.Browser","org.mozilla.firefox"
        ]
        // A desktop ChatGPT call and a Codex chat can share a process.
        // Auto-select it only in the foreground or when explicitly saved.
        let foregroundCallApps = callApps + ["com.openai.codex", "com.openai.chat"]
        if let front,foregroundCallApps.contains(front),let source=sources.first(where:{$0.bundle==front}){return source}
        if let saved,let source=sources.first(where:{$0.bundle==saved}){return source}
        for bundle in callApps{if let source=sources.first(where:{$0.bundle==bundle}){return source}}
        return nil // Never choose an arbitrary unrelated application without the user.
    }
    func ownsProcess(pid: pid_t, bundleID: String, allowHelpers: Bool = true) -> Bool {
        if pid == id { return bundleID == bundle }
        guard allowHelpers, !bundleID.isEmpty else { return false }
        if bundleID == bundle { return true }
        // `com.google.Chrome.canary` extends `com.google.Chrome` but is a
        // separate Dock app, not a helper. Helpers are never regular apps.
        return bundleID.hasPrefix(bundle + ".") && !Self.isRegularApp(pid)
    }
    nonisolated(unsafe) static var isRegularApp: (pid_t) -> Bool = {
        NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular
    }
    var hasUniqueBundleOwner: Bool {
        NSWorkspace.shared.runningApplications.filter { !$0.isTerminated && $0.bundleIdentifier == bundle }.count == 1
    }
    func matchingProcesses()->(ids:[AudioObjectID],bundles:[String]) {
        guard presence() == .present else { return ([], []) }
        let allowHelpers = hasUniqueBundleOwner
        let own=ProcessInfo.processInfo.processIdentifier
        var ids:[AudioObjectID]=[], bundles:Set<String>=[bundle]
        for object in HAL.ids(kAudioHardwarePropertyProcessObjectList) {
            guard let pid = HAL.number(object,kAudioProcessPropertyPID,pid_t(0)),pid != own else{continue}
            let reported = HAL.string(object,kAudioProcessPropertyBundleID) ?? ""
            let app = NSRunningApplication(processIdentifier: pid)
            let registered = app?.bundleIdentifier ?? ""
            // The registered identity is authoritative for the main PID. For
            // helpers with no registered app use the HAL-reported bundle.
            let b = pid == id && !registered.isEmpty ? registered :
                (ownsProcess(pid: pid, bundleID: reported, allowHelpers: allowHelpers) && !reported.isEmpty ? reported : registered)
            // Strict exact bundle or its helpers; never global/excluding-other-processes.
            if ownsProcess(pid: pid, bundleID: b, allowHelpers: allowHelpers) {
                ids.append(object)
                if !b.isEmpty {bundles.insert(b)}
            }
        }
        return (ids,Array(bundles).sorted())
    }
}

// Filter before decimation to reject frequencies above the 24 kHz output's
// Nyquist limit. Delay is about 0.67 ms at common hardware sample rates.
private struct CaptureLowPass {
    let coefficients: [Float]
    private var history: [Float]

    init(inputRate: Double) {
        let halfLength = Int(min(256, max(16, (inputRate / 1_500).rounded())))
        let cutoff = 10_500.0 / inputRate
        let weights: [Double] = (-halfLength...halfLength).map { index in
            let x = Double(index)
            let sinc = index == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * x) / (.pi * x)
            let phase = .pi * x / Double(halfLength)
            let blackman = 0.42 + 0.5 * cos(phase) + 0.08 * cos(2 * phase)
            return sinc * blackman
        }
        let gain = weights.reduce(0, +)
        coefficients = weights.map { Float($0 / gain) }
        history = Array(repeating: 0, count: 2 * halfLength)
    }
    mutating func process(_ input: [Float]) -> [Float] {
        // vDSP_conv reads N + P - 1 input samples and P symmetric coefficients.
        var extended = history
        extended.append(contentsOf: input)
        var output = [Float](repeating: 0, count: input.count)
        vDSP_conv(extended, 1, coefficients, 1, &output, 1,
                  vDSP_Length(input.count), vDSP_Length(coefficients.count))
        history = Array(extended.suffix(coefficients.count - 1))
        return output
    }
}

struct StreamResampler {
    private var inputRate: Double = 0
    private var carry: [Float] = []
    private var position: Double = 0
    private var lowPass: CaptureLowPass?

    mutating func push(_ samples: [Float], rate: Double) -> [Float] {
        guard !samples.isEmpty, rate.isFinite, rate > 0 else { return [] }
        if rate != inputRate {
            inputRate = rate
            carry.removeAll(keepingCapacity: true)
            position = 0
            lowPass = rate > 24_000 ? CaptureLowPass(inputRate: rate) : nil
        }
        if rate == 24_000 { return samples }
        let ratio = rate / 24_000
        carry.append(contentsOf: lowPass?.process(samples) ?? samples)
        var out: [Float] = []
        out.reserveCapacity(Int(Double(samples.count) / ratio) + 2)
        while position + 1 < Double(carry.count) {
            let index = Int(position), fraction = Float(position - Double(index))
            out.append(carry[index] * (1 - fraction) + carry[index + 1] * fraction)
            position += ratio
        }
        let remove = min(Int(position), max(0, carry.count - 1))
        if remove > 0 { carry.removeFirst(remove); position -= Double(remove) }
        return out
    }
}

struct CapturedPCM: Sendable {
    let data: Data
    let analysis: PCMAnalysis
    let enqueuedAt: Double
    let capturedAt: Double?
    let routeEpoch:UInt64?
    let containsPostReleaseClock: Bool

    init(data: Data, enqueuedAt: Double = ProcessInfo.processInfo.systemUptime,routeEpoch:UInt64?=nil,
         containsPostReleaseClock:Bool=false, capturedAt: Double? = nil) {
        self.capturedAt = capturedAt
        self.containsPostReleaseClock=containsPostReleaseClock
        self.data = data
        self.analysis = PCMAnalysis(data)
        self.enqueuedAt = enqueuedAt
        self.routeEpoch=routeEpoch
    }
}

final class Packetizer: @unchecked Sendable {
    private var pending = TranslationFrameBuffer()
    private var resampler = StreamResampler()
    private var pendingCaptureTime: Double?
    private let packetBytes: Int
    private let continuation: AsyncStream<CapturedPCM>.Continuation
    private let onOverflow: @Sendable () -> Void
    private var finished = false
    private let onDroppedPacket: (@Sendable (CapturedPCM)->Void)?

    init(_ continuation: AsyncStream<CapturedPCM>.Continuation, packetBytes: Int = AudioCodec.packetBytes,
         onOverflow: @escaping @Sendable () -> Void = {},
         onDroppedPacket: (@Sendable (CapturedPCM)->Void)? = nil) {
        self.onDroppedPacket = onDroppedPacket
        precondition(packetBytes >= 2 && packetBytes.isMultiple(of: 2))
        self.continuation = continuation
        self.packetBytes = packetBytes
        self.onOverflow = onOverflow
    }
    func reset(resuming state: StreamResampler? = nil) { resampler = state ?? StreamResampler(); pending.reset(); pendingCaptureTime = nil }
    func overflow() {
        guard !finished else { return }
        finished = true
        continuation.finish()
        onOverflow()
    }
    func push(_ samples: [Float], rate: Double,routeEpoch:UInt64?=nil,postReleaseClock:Bool=false, capturedAt: Double? = nil) {
        guard !finished else { return }
        push(AudioCodec.encode(resampler.push(samples, rate: rate)),routeEpoch:routeEpoch,postReleaseClock:postReleaseClock,capturedAt:capturedAt)
    }
    func push(_ data: Data,routeEpoch:UInt64?=nil,postReleaseClock:Bool=false,capturedAt:Double?=nil) {
        guard !finished, !data.isEmpty else { return }
        if pending.count == 0 { pendingCaptureTime = capturedAt }
        else {
            let contiguous: Bool
            if let capturedAt, let pendingCaptureTime {
                contiguous = abs(capturedAt - (pendingCaptureTime + Double(pending.count) / 48000)) <= 0.001
            } else { contiguous = capturedAt == nil && pendingCaptureTime == nil }
            if !contiguous {
                // A short packet preserves the previous span and its real clock.
                // Joining across a capture gap would erase both known timestamps.
                if let tail = pending.take(size: pending.count),
                   !emit(tail, routeEpoch: routeEpoch, postReleaseClock: postReleaseClock) { return }
                pendingCaptureTime = capturedAt
            }
        }
        pending.append(data)
        while let frame = pending.take(size:packetBytes) {
            if !emit(frame, routeEpoch: routeEpoch, postReleaseClock: postReleaseClock) { return }
        }
    }
    private func emit(_ frame: Data, routeEpoch: UInt64?, postReleaseClock: Bool) -> Bool {
        let packet = CapturedPCM(data:frame,routeEpoch:routeEpoch,containsPostReleaseClock:postReleaseClock,capturedAt:pendingCaptureTime)
        if let stamp = pendingCaptureTime { pendingCaptureTime = stamp + Double(frame.count) / 48000 }
        switch continuation.yield(packet) {
        case .enqueued:
            return true
        case .dropped:
            if let onDroppedPacket {
                // The local capture lane must outlive a stalled provider.
                onDroppedPacket(packet)
                return true
            }
            overflow()
        default:
            finished = true
        }
        return false
    }
}

// Bounded preallocated hand-off; HAL realtime code performs no network operation
// and no AVFoundation allocation. One producer and one consumer publish cursors.
final class TapRing: @unchecked Sendable {
    let overflowed=Atomic(false)
    private let storage:UnsafeMutablePointer<Float>
    private let times:UnsafeMutablePointer<Double>
    private let capacity:Int
    private let head=Atomic(0),tail=Atomic(0)
    init(capacity:Int=96_000) {
        self.capacity=capacity;storage=UnsafeMutablePointer<Float>.allocate(capacity:capacity)
        storage.initialize(repeating:0,count:capacity)
        times = .allocate(capacity:capacity); times.initialize(repeating:.nan,count:capacity)
    }
    deinit{storage.deinitialize(count:capacity);storage.deallocate();times.deinitialize(count:capacity);times.deallocate()}
    func write(_ input:UnsafePointer<AudioBufferList>,format:AudioStreamBasicDescription,capturedAt:Double?=nil){
        let list=UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating:input))
        // Mono mixdown normally has one float32 buffer. Defensive support for interleaving.
        guard let b=list.first,let raw=b.mData,b.mNumberChannels>0 else{return}
        let channels=Int(b.mNumberChannels), bytes=Int(b.mDataByteSize)
        let float32=(format.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && format.mBitsPerChannel==32
        let int16=(format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 && format.mBitsPerChannel==16
        guard float32 || int16 else{return}
        let frames=bytes/(channels*(float32 ? 4:2))
        guard frames>0 else{return}
        let start=head.load(ordering:.relaxed)
        guard frames <= capacity-(start-tail.load(ordering:.acquiring)) else {overflowed.store(true,ordering:.releasing);return}
        for i in 0..<frames {
            var sample:Float=0
            if float32 {
                let p=raw.assumingMemoryBound(to:Float.self)
                for c in 0..<channels{sample += p[i*channels+c]/Float(channels)}
            } else {
                let p=raw.assumingMemoryBound(to:Int16.self)
                for c in 0..<channels{sample += Float(p[i*channels+c])/(32768*Float(channels))}
            }
            storage[(start+i)%capacity]=sample
            times[(start+i)%capacity] = capturedAt.map { $0 + Double(i) / format.mSampleRate } ?? .nan
        }
        head.store(start+frames,ordering:.releasing)
    }
    var backlogFrames:Int{max(0,head.load(ordering:.acquiring)-tail.load(ordering:.acquiring))}
    func drain(_ maxFrames:Int)->[Float] { drainTimed(maxFrames).samples }
    func drainTimed(_ maxFrames:Int, sampleRate: Double = 24_000)->(samples:[Float], capturedAt:Double?) {
        let start=tail.load(ordering:.relaxed)
        let n=max(0,min(head.load(ordering:.acquiring)-start,maxFrames))
        var out=[Float]();out.reserveCapacity(n)
        let firstTime = n > 0 ? times[start % capacity] : .nan
        for i in 0..<n {
            let stamp = times[(start+i)%capacity]
            if i > 0 && (stamp.isFinite != firstTime.isFinite ||
                (firstTime.isFinite && abs(stamp - firstTime - Double(i) / sampleRate) > 0.1 / sampleRate)) { break }
            out.append(storage[(start+i)%capacity])
        }
        tail.store(start+out.count,ordering:.releasing);return (out,firstTime.isFinite ? firstTime : nil)
    }
    /// One pump has a total frame budget, not a one-callback budget. Preserve
    /// every discontinuity while draining the snapshot that was already queued.
    func drainTimedSpans(_ maxFrames:Int, sampleRate:Double)->[(samples:[Float], capturedAt:Double?)] {
        var remaining = max(0,min(maxFrames,backlogFrames))
        var spans: [(samples:[Float], capturedAt:Double?)] = []
        while remaining > 0 {
            let span = drainTimed(remaining,sampleRate:sampleRate)
            guard !span.samples.isEmpty else { break }
            spans.append(span); remaining -= span.samples.count
        }
        return spans
    }
}

@MainActor
protocol Capture: AnyObject { func stop() }

// HAL startup may wait forever inside a driver. Never make the UI or teardown
// wait for it. Cleanup stays on the same serial queue, after any in-flight call.
final class CaptureDeviceStartup: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "translator.capture.lifecycle", qos: .userInitiated)
    private var waiting: CheckedContinuation<Void, Error>?
    private var terminal: Error?
    private var running = false
    private var requested = false
    private var cleaned = false // lifecycle queue only
    private let begin: @Sendable () throws -> Void
    private let cleanup: @Sendable () -> Void

    init(begin: @escaping @Sendable () throws -> Void, cleanup: @escaping @Sendable () -> Void) {
        self.begin = begin; self.cleanup = cleanup
    }

    func start(timeout: TimeInterval = 5) async throws {
        try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let rejected: Error? = lock.withLock {
                    if let terminal { return terminal }
                    guard !requested else { return CallError("Захват звука уже запускается.") }
                    requested = true; waiting = continuation
                    return nil
                }
                if let rejected { continuation.resume(throwing: rejected); return }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.fail(CallError("Захват звука не запустился за 5 секунд. Повторите подключение к звонку."), onlyWhileStarting: true)
                }
                queue.async { [self] in
                    guard lock.withLock({ terminal == nil }) else { cleanOnce(); return }
                    do {
                        try begin()
                        let ready = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                            guard terminal == nil else { return nil }
                            running = true
                            defer { waiting = nil }
                            return waiting
                        }
                        ready?.resume()
                    } catch { fail(error) }
                }
            }
        }, onCancel: { self.stop() })
    }

    private func fail(_ error: Error, onlyWhileStarting: Bool = false) {
        let result = lock.withLock { () -> (Bool, CheckedContinuation<Void, Error>?) in
            guard terminal == nil, !onlyWhileStarting || !running else { return (false, nil) }
            terminal = error
            defer { waiting = nil }
            return (true, waiting)
        }
        guard result.0 else { return }
        result.1?.resume(throwing: error)
        queue.async { [self] in cleanOnce() }
    }

    func stop() { fail(CancellationError()) }
    private func cleanOnce() {
        guard !cleaned else { return }
        cleaned = true; cleanup()
    }
}

private final class TapDeviceResources: @unchecked Sendable {
    let tap: AudioObjectID, aggregate: AudioObjectID
    let proc: AudioDeviceIOProcID?
    private var started = false // lifecycle queue only
    init(tap: AudioObjectID, aggregate: AudioObjectID, proc: AudioDeviceIOProcID?) {
        self.tap = tap; self.aggregate = aggregate; self.proc = proc
    }
    func start() throws {
        guard let proc else { throw CallError("Нет аудиопотока Core Audio.") }
        try HAL.check(AudioDeviceStart(aggregate, proc), "macOS не разрешила захват системного звука")
        started = true
    }
    func stop() {
        if aggregate != 0, let proc {
            if started { _ = AudioDeviceStop(aggregate, proc) }
            _ = AudioDeviceDestroyIOProcID(aggregate, proc)
        }
        if aggregate != 0 { _ = AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != 0 { _ = AudioHardwareDestroyProcessTap(tap) }
    }
}

@MainActor
final class ProcessTap: Capture {
    private var tap:AudioObjectID=0,aggregate:AudioObjectID=0
    private var proc:AudioDeviceIOProcID?
    private var timer:DispatchSourceTimer?
    private var continuation:AsyncStream<CapturedPCM>.Continuation?
    private var descriptionInUse: CATapDescription?
    private var includedIDs: Set<AudioObjectID> = []
    private var includedBundles: Set<String> = []

    func setOriginalMuted(_ muted: Bool) throws {
        guard tap != 0, let desc = descriptionInUse else { throw CallError("Захват звука уже закрыт.") }
        let previous = desc.muteBehavior
        desc.muteBehavior = muted ? .mutedWhenTapped : .unmuted
        var address = HAL.address(kAudioTapPropertyDescription)
        var object = Unmanaged.passUnretained(desc).toOpaque()
        let result = AudioObjectSetPropertyData(tap,&address,0,nil,UInt32(MemoryLayout.size(ofValue:object)),&object)
        if result != noErr {
            desc.muteBehavior = previous
            try HAL.check(result,"Не удалось изменить громкость оригинала приложения")
        }
    }

    func refreshProcesses(for source: Source) {
        guard tap != 0, let desc = descriptionInUse, source.presence() == .present else { return }
        let group = source.matchingProcesses()
        let ids = Set(group.ids), bundles = Set(group.bundles)
        guard ids != includedIDs || bundles != includedBundles else { return }
        desc.processes = group.ids
        if #available(macOS 26.0, *) { desc.bundleIDs = [] }
        var address = HAL.address(kAudioTapPropertyDescription)
        var object = Unmanaged.passUnretained(desc).toOpaque()
        if AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout.size(ofValue: object)), &object) == noErr {
            includedIDs = ids
            includedBundles = bundles
        }
    }
    private var startup: CaptureDeviceStartup?
    private var ring:TapRing?
    func start(source:Source,mute:Bool,continuation:AsyncStream<CapturedPCM>.Continuation,packetBytes:Int=AudioCodec.packetBytes,onOverflow:@escaping @Sendable () -> Void = {}) async throws {
        self.continuation=continuation
        do {
            guard source.presence() == .present else { throw CallError("Выбранное приложение больше не запущено.") }
            let group=source.matchingProcesses()
            guard !group.ids.isEmpty || ProcessInfo.processInfo.operatingSystemVersion.majorVersion>=26 else{
                throw CallError("Приложение пока не открыло аудиопоток. Запустите звонок и повторите.")
            }
            let desc=CATapDescription()
            desc.name="Live Call Translator";desc.isPrivate=true
            desc.isMixdown=true;desc.isMono=true;desc.isExclusive=false
            desc.processes=group.ids
            if #available(macOS 26.0,*) {
                // A selected process must not silently become a newly launched
                // app or another instance. The session refreshes its own helpers.
                // bundleIDs itself can select a newly launched process; use
                // verified CoreAudio process objects exclusively.
                desc.bundleIDs = []
                desc.isProcessRestoreEnabled = false
            }
            // A timed-out start must leave the original audible, even if HAL returns late.
            desc.muteBehavior = .unmuted
            try HAL.check(AudioHardwareCreateProcessTap(desc,&tap),"Не удалось создать захват звука приложения")
            descriptionInUse = desc
            includedIDs = Set(group.ids)
            includedBundles = Set(group.bundles)
            guard let uid=HAL.string(tap,kAudioTapPropertyUID),
                  let format=HAL.number(tap,kAudioTapPropertyFormat,AudioStreamBasicDescription()),
                  format.mSampleRate>0,format.mFormatID==kAudioFormatLinearPCM else{
                throw CallError("Не удалось получить формат захвата звука.")
            }
            let f32=(format.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && format.mBitsPerChannel==32
            let i16=(format.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 && format.mBitsPerChannel==16
            guard f32 || i16 else{throw CallError("Формат Core Audio не поддерживается.")}
            let settings:[String:Any]=[
                kAudioAggregateDeviceNameKey:"Live Call Translator — private",
                kAudioAggregateDeviceUIDKey:UUID().uuidString,
                kAudioAggregateDeviceIsPrivateKey:true,
                kAudioAggregateDeviceTapAutoStartKey:false,
                kAudioAggregateDeviceTapListKey:[[kAudioSubTapUIDKey:uid,kAudioSubTapDriftCompensationKey:true]]
            ]
            try HAL.check(AudioHardwareCreateAggregateDevice(settings as CFDictionary,&aggregate),"Не удалось создать приватное аудиоустройство")
            let ring=TapRing(capacity:Int(max(96_000,format.mSampleRate*2)))
            self.ring=ring
            try HAL.check(AudioDeviceCreateIOProcIDWithBlock(&proc,aggregate,nil){_,input,inputTime,_,_ in
                let stamp = inputTime.pointee
                let capturedAt = stamp.mFlags.contains(.hostTimeValid) ? AVAudioTime.seconds(forHostTime:stamp.mHostTime) : nil
                ring.write(input,format:format,capturedAt:capturedAt)
            },"Не удалось подготовить аудиопоток")
            // All processing is outside HAL's IO callback.
            let packetizer=Packetizer(continuation,packetBytes:packetBytes,onOverflow:onOverflow)
            let timer=DispatchSource.makeTimerSource(queue:DispatchQueue(label:"translator.tap.pump",qos:.userInitiated))
            timer.schedule(deadline:.now(),repeating:.milliseconds(20),leeway:.milliseconds(3))
            timer.setEventHandler {
                // Don't drain half a second of old capture into a "live" translation
                // just because the realtime ring itself has a larger allocation.
                if ring.overflowed.load(ordering:.acquiring) || ring.backlogFrames>Int(format.mSampleRate*0.5) {
                    packetizer.overflow()
                    return
                }
                for audio in ring.drainTimedSpans(Int(format.mSampleRate/5), sampleRate: format.mSampleRate) {
                    packetizer.push(audio.samples,rate:format.mSampleRate,capturedAt:audio.capturedAt)
                }
            }
            timer.resume();self.timer=timer
            let resources = TapDeviceResources(tap: tap, aggregate: aggregate, proc: proc)
            let startup = CaptureDeviceStartup(begin: { try resources.start() }, cleanup: { resources.stop() })
            self.startup = startup
            try await startup.start()
            try Task.checkCancellation()
            guard self.startup === startup else { throw CancellationError() }
            if mute { try setOriginalMuted(true) }
        } catch {stop();throw error}
    }
    func stop() {
        if let startup { startup.stop() }
        else if tap != 0 || aggregate != 0 {
            let resources = TapDeviceResources(tap: tap, aggregate: aggregate, proc: proc)
            CaptureDeviceStartup(begin: {}, cleanup: { resources.stop() }).stop()
        }
        startup = nil; proc = nil; tap = 0; aggregate = 0
        timer?.cancel(); timer = nil
        continuation?.finish(); continuation = nil; ring = nil
        descriptionInUse = nil; includedIDs = []; includedBundles = []
    }
}

final class MicCaptureGate: @unchecked Sendable {
    private let lock = NSLock()
    private var open: Bool
    private var openedAt = CMTime.zero
    private var generation: UInt64 = 0

    init(initiallyOpen: Bool) { open = initiallyOpen }

    var isOpen: Bool { lock.withLock { open } }

    func setOpen(_ enabled: Bool, at time: CMTime = CMClockGetTime(CMClockGetHostTimeClock())) {
        lock.withLock {
            guard open != enabled else { return }
            open = enabled
            if enabled { openedAt = time }
            generation &+= 1
        }
    }

    func filter(_ samples: [Float], capturedAt time: CMTime) -> (samples: [Float], generation: UInt64) {
        let (allowed, epoch) = lock.withLock {
            (open && time.isNumeric && CMTimeCompare(time, openedAt) >= 0, generation)
        }
        return (allowed ? samples : Array(repeating: 0, count: samples.count), epoch)
    }
}

// Startup admission is separate from push-to-talk. No PCM is queued while
// CoreAudio/AVCapture graphs are being built. The actual capture timestamp
// prevents a delayed delegate callback from replaying pre-ready audio.
final class CaptureStartupAdmission: @unchecked Sendable {
    private let lock=NSLock()
    private var openedAt:CMTime?
    func activate(at:CMTime=CMClockGetTime(CMClockGetHostTimeClock())) {
        lock.withLock { if openedAt == nil { openedAt=at } }
    }
    func allows(_ time:CMTime)->Bool {
        lock.withLock {
            guard let openedAt else{return false}
            // Some devices do not expose a synchronization clock. In that
            // case admission still begins only after graph readiness.
            return !time.isNumeric || CMTimeCompare(time,openedAt)>=0
        }
    }
}

final class MicDelegate: NSObject,AVCaptureAudioDataOutputSampleBufferDelegate,@unchecked Sendable {
    let packetizer:Packetizer
    private let gate: MicCaptureGate?
    private let fastGate:FastTalkCaptureGate?
    private let admission: CaptureStartupAdmission?
    private weak var session: AVCaptureSession?
    private var captureGeneration: UInt64?
    private let onLocalOriginal: @Sendable (Data, UInt64) -> Void
    private var localResampler = StreamResampler()
    private var localEpoch: UInt64?
    init(_ c:AsyncStream<CapturedPCM>.Continuation,gate:MicCaptureGate?,session:AVCaptureSession,admission:CaptureStartupAdmission?=nil,fastGate:FastTalkCaptureGate?=nil,onLocalOriginal:@escaping @Sendable (Data, UInt64)->Void,packetBytes:Int=AudioCodec.packetBytes,onOverflow:@escaping @Sendable () -> Void = {}){
        let onDrop: (@Sendable (CapturedPCM)->Void)?
        if let fastGate {
            onDrop = { packet in
                guard let epoch=packet.routeEpoch else { return }
                fastGate.noteProviderDrop(epoch:epoch, isSilence:packet.data.allSatisfy { $0 == 0 })
            }
        } else { onDrop = nil }
        packetizer=Packetizer(c,packetBytes:packetBytes,onOverflow:onOverflow,onDroppedPacket:onDrop)
        self.gate=gate;self.fastGate=fastGate;self.session=session;self.admission=admission
        self.onLocalOriginal=onLocalOriginal
    }
    func captureOutput(_ output:AVCaptureOutput,didOutput sampleBuffer:CMSampleBuffer,from connection:AVCaptureConnection){
        // Compare actual capture timestamps with the startup/PTT edges.
        let time=session?.synchronizationClock.map {
            CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer),from:$0,to:CMClockGetHostTimeClock())
        } ?? .invalid
        if let admission,!admission.allows(time){return}
        guard let (samples,rate)=AudioCodec.samples(from:sampleBuffer) else{return}
        if let fastGate {
            pushFastSamples(samples,rate:rate,capturedAt:time,gate:fastGate)
            return
        }
        guard let gate else{packetizer.push(samples,rate:rate,capturedAt:time.isValid ? CMTimeGetSeconds(time) : nil);return}
        let gated=gate.filter(samples,capturedAt:time)
        if captureGeneration != gated.generation {
            packetizer.reset()
            captureGeneration=gated.generation
        }
        packetizer.push(gated.samples,rate:rate)
    }

    // Called on the serial microphone delegate queue. The local resampler
    // keeps its filter state across playback handoff, independently of cloud.
    func pushFastSamples(_ samples: [Float], rate: Double, capturedAt time: CMTime, gate fastGate: FastTalkCaptureGate) {
        let split = fastGate.split(capturedAt:time,sampleCount:samples.count,sampleRate:rate,samples:samples)
        if let previous = split.precedingOriginal { deliverLocal(previous, from:samples, rate:rate) }
        if let local = split.original { deliverLocal(local, from:samples, rate:rate) }
        for local in split.laterOriginals { deliverLocal(local, from:samples, rate:rate) }
        guard let admitted = split.provider else { return }
        let stamp=admitted.stamp
        if captureGeneration != stamp.epoch {
            packetizer.reset(resuming: split.resumedResampler)
            captureGeneration = stamp.epoch
        }
        let count=max(0,samples.count-admitted.trimPrefix)
        guard count>0 else{return}
        var chunk=admitted.silence ? Array(repeating:Float(0),count:count) : Array(samples.dropFirst(admitted.trimPrefix))
        if let n=admitted.voicePrefixCount,n<chunk.count {
            chunk.replaceSubrange(n..<chunk.count,with:Array(repeating:Float(0),count:chunk.count-n))
        }
        packetizer.push(chunk,rate:rate,routeEpoch:stamp.epoch,postReleaseClock:split.providerAfterRelease)
    }

    private func deliverLocal(_ local: FastTalkOriginalSlice, from samples: [Float], rate: Double) {
        if localEpoch != local.epoch {
            localResampler = StreamResampler()
            localEpoch = local.epoch
        }
        let pcm = AudioCodec.encode(localResampler.push(Array(samples[local.sampleRange]), rate:rate))
        if !pcm.isEmpty { onLocalOriginal(pcm, local.epoch) }
    }
}

@MainActor
final class CameraMic: Capture {
    // All AVCapture graph operations for successive routes are serialized here.
    // The main actor never waits synchronously for the device to start or stop.
    private final class Graph: @unchecked Sendable {
        private static let queue = DispatchQueue(label:"translator.mic.session",qos:.userInitiated)
        private let stopped = Atomic(false)
        private var session: AVCaptureSession?
        private var delegate: MicDelegate?
        private var observer: NSObjectProtocol?

        func configure(device:Device, continuation:AsyncStream<CapturedPCM>.Continuation,
                       gate:MicCaptureGate?, admission:CaptureStartupAdmission?,fastGate:FastTalkCaptureGate?,
                       onLocalOriginal:@escaping @Sendable (Data, UInt64)->Void, packetBytes:Int,
                       onOverflow:@escaping @Sendable ()->Void, onError:@escaping @Sendable (String)->Void,
                       result:AsyncStream<Result<Void,Error>>.Continuation) {
            Self.queue.async { [self] in
                guard !stopped.load(ordering:.acquiring) else { return }
                defer { result.finish() }
                do {
                    let devices = AVCaptureDevice.DiscoverySession(deviceTypes:[.microphone,.external],mediaType:.audio,position:.unspecified).devices
                    let named = devices.filter { $0.localizedName == device.name }
                    guard let capture = devices.first(where:{$0.uniqueID == device.uid}) ?? (named.count == 1 ? named.first : nil) else {
                        throw CallError("Микрофон «\(device.name)» недоступен.")
                    }
                    let session = AVCaptureSession()
                    self.session = session
                    let delegate = MicDelegate(continuation,gate:gate,session:session,admission:admission,fastGate:fastGate,onLocalOriginal:onLocalOriginal,packetBytes:packetBytes,onOverflow:onOverflow)
                    self.delegate = delegate
                    observer = NotificationCenter.default.addObserver(forName:AVCaptureSession.runtimeErrorNotification,object:session,queue:nil) { [weak self] note in
                        guard let self, !self.stopped.load(ordering:.acquiring) else { return }
                        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                        onError(error?.localizedDescription ?? "Микрофон завершил захват с ошибкой.")
                    }
                    let input = try AVCaptureDeviceInput(device:capture), output = AVCaptureAudioDataOutput()
                    session.beginConfiguration()
                    guard session.canAddInput(input),session.canAddOutput(output) else {
                        session.commitConfiguration()
                        throw CallError("Не удалось подключить микрофон.")
                    }
                    session.addInput(input)
                    session.addOutput(output)
                    output.setSampleBufferDelegate(delegate,queue:DispatchQueue(label:"translator.mic.frames",qos:.userInitiated))
                    session.commitConfiguration()
                    guard !stopped.load(ordering:.acquiring) else { return }
                    session.startRunning()
                    guard session.isRunning else { throw CallError("Микрофон не запустился.") }
                    result.yield(.success(()))
                } catch { result.yield(.failure(error)) }
            }
        }

        func stop() {
            guard !stopped.exchange(true,ordering:.acquiringAndReleasing) else { return }
            Self.queue.async { [self] in
                if let observer { NotificationCenter.default.removeObserver(observer) }
                observer = nil
                if let session, session.isRunning { session.stopRunning() }
                session = nil
                delegate = nil
            }
        }
    }

    private let gate: MicCaptureGate?
    private let fastGate:FastTalkCaptureGate?
    private let onLocalOriginal: @Sendable (Data, UInt64) -> Void
    private let deferAdmission: Bool
    private var admission: CaptureStartupAdmission?
    private var graph: Graph?
    private var continuation: AsyncStream<CapturedPCM>.Continuation?
    private var endWait: (() -> Void)?

    init(gate: MicCaptureGate? = nil, deferAdmission: Bool = false,fastGate:FastTalkCaptureGate?=nil,
         onLocalOriginal:@escaping @Sendable (Data, UInt64)->Void = { _, _ in }) {
        self.onLocalOriginal=onLocalOriginal
        self.gate = gate;self.fastGate=fastGate
        self.deferAdmission = deferAdmission
    }
    func activateCapture() { admission?.activate() }

    static func requirePermission(onRequest: (@MainActor @Sendable () -> Void)? = nil) async throws {
        try Task.checkCancellation()
        let decision = AsyncStream<Bool>.makeStream(bufferingPolicy:.bufferingOldest(1))
        let request = Task.detached(priority:.userInitiated) {
            let status = AVCaptureDevice.authorizationStatus(for:.audio)
            guard !Task.isCancelled else { return }
            if status == .notDetermined {
                await onRequest?()
                guard !Task.isCancelled else { return }
                AVCaptureDevice.requestAccess(for:.audio) { allowed in
                    decision.continuation.yield(allowed)
                    decision.continuation.finish()
                }
            } else {
                decision.continuation.yield(status == .authorized)
                decision.continuation.finish()
            }
        }
        let timeout = Task {
            try? await Task.sleep(for:.seconds(12))
            if !Task.isCancelled { decision.continuation.finish() }
        }
        defer { request.cancel(); timeout.cancel(); decision.continuation.finish() }
        var iterator = decision.stream.makeAsyncIterator()
        let allowed = await iterator.next()
        try Task.checkCancellation()
        guard let allowed else {
            throw CallError("macOS не ответила на запрос микрофона за 12 секунд. Проверьте системный запрос и повторите запуск.")
        }
        guard allowed else {
            throw CallError("Доступ к микрофону запрещён. Разрешите Metaxy в настройках macOS → Конфиденциальность и безопасность → Микрофон.")
        }
    }

    func start(device: Device, continuation: AsyncStream<CapturedPCM>.Continuation,
               packetBytes:Int=AudioCodec.packetBytes, onOverflow:@escaping @Sendable ()->Void = {},
               onError:@escaping @Sendable (String)->Void) async throws {
        stop()
        let graph = Graph()
        self.graph = graph
        self.continuation = continuation
        admission = deferAdmission ? CaptureStartupAdmission() : nil
        do {
            try Task.checkCancellation()
            let permission = Task { try await Self.requirePermission() }
            endWait = { permission.cancel() }
            try await withTaskCancellationHandler(operation: { try await permission.value },
                                                  onCancel: { permission.cancel() })
            try Task.checkCancellation()
            guard self.graph === graph else { throw CancellationError() }
            let result = AsyncStream<Result<Void,Error>>.makeStream(bufferingPolicy:.bufferingOldest(1))
            endWait = { result.continuation.finish() }
            graph.configure(device:device,continuation:continuation,gate:gate,admission:admission,fastGate:fastGate,onLocalOriginal:onLocalOriginal,packetBytes:packetBytes,
                            onOverflow:onOverflow,onError:onError,result:result.continuation)
            let timeout = Task {
                try? await Task.sleep(for:.seconds(12))
                if !Task.isCancelled { result.continuation.finish() }
            }
            defer { timeout.cancel() }
            var iterator = result.stream.makeAsyncIterator()
            let outcome = await iterator.next()
            try Task.checkCancellation()
            guard self.graph === graph else { throw CancellationError() }
            guard let outcome else { throw CallError("Микрофон не запустился за 12 секунд. Проверьте устройство и повторите запуск.") }
            try outcome.get()
            endWait = nil
        } catch {
            guard self.graph === graph else { throw CancellationError() }
            stop()
            throw error
        }
    }

    func stop() {
        endWait?()
        endWait = nil
        continuation?.finish()
        continuation = nil
        graph?.stop()
        graph = nil
        admission = nil
    }
}

// Both the recorder and translator can reach this path during a normal pause.
// Never enumerate screen content just to ask for a new permission.
enum CallScreenAccess {
    static func requireExistingGrant(preflight: () -> Bool = { CGPreflightScreenCaptureAccess() }) throws {
        guard preflight() else {
            throw CallError("Проверь источник и доступ Metaxy к записи системного звука")
        }
    }
}

@MainActor
final class ScreenFallback:Capture {
    private var stream:SCStream?
    private var receiver:CaptureReceiver?
    func start(source:Source,continuation:AsyncStream<CapturedPCM>.Continuation,packetBytes:Int=AudioCodec.packetBytes,onOverflow:@escaping @Sendable () -> Void = {},onError:@escaping @Sendable(String)->Void) async throws {
        try Task.checkCancellation()
        try CallScreenAccess.requireExistingGrant()
        let content=try await SCShareableContent.excludingDesktopWindows(false,onScreenWindowsOnly:false)
        try Task.checkCancellation()
        guard source.presence() == .present, let display=content.displays.first,
              content.applications.contains(where:{$0.processID==source.id && $0.bundleIdentifier==source.bundle}) else{throw CallError("Выбранное приложение закрыто.")}
        let allowHelpers = source.hasUniqueBundleOwner
        let same = content.applications.filter { source.ownsProcess(pid: $0.processID, bundleID: $0.bundleIdentifier, allowHelpers: allowHelpers) }
        let cfg=SCStreamConfiguration();cfg.capturesAudio=true;cfg.excludesCurrentProcessAudio=true
        cfg.sampleRate=24_000;cfg.channelCount=1;cfg.width=2;cfg.height=2
        // Audio-only probe: without this SCK still produces (and drops) video
        // frames at up to 60 fps for the 2×2 surface.
        cfg.minimumFrameInterval=CMTime(value:1,timescale:1)
        let receiver=CaptureReceiver(continuation:continuation,packetBytes:packetBytes,onOverflow:onOverflow,onError:onError)
        let stream=SCStream(filter:SCContentFilter(display:display,including:same,exceptingWindows:[]),configuration:cfg,delegate:receiver)
        self.receiver=receiver;self.stream=stream
        try stream.addStreamOutput(receiver,type:.audio,sampleHandlerQueue:DispatchQueue(label:"translator.sck",qos:.userInitiated))
        try Task.checkCancellation()
        try await stream.startCapture()
        if Task.isCancelled{try? await stream.stopCapture();throw CancellationError()}
    }
    func stop(){
        if let stream{Task{try? await stream.stopCapture()}}
        receiver?.continuation.finish();receiver=nil;stream=nil
    }
}
