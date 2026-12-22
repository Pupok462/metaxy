import AppKit
import AVFoundation

/// One source for settings, manual launch and automatic launch. An undetermined
/// permission can be requested during launch; a denied permission needs repair.
enum CallReadiness {
    enum ID: String, CaseIterable, Identifiable {
        case application, output, microphone, virtualMicrophone, credentials, otherVersion, consent
        var id: Self { self }
        var section: StudioSection {
            switch self {
            case .application: return .source
            case .output, .microphone, .virtualMicrophone: return .routes
            case .credentials: return .keys
            case .otherVersion: return .readiness
            case .consent: return .consent
            }
        }
        var deviceRoute: DeviceRoute? {
            switch self {
            case .output: return .listening
            case .microphone: return .microphone
            case .virtualMicrophone: return .call
            default: return nil
            }
        }
    }
    struct Check: Identifiable {
        let id: ID
        let title: String
        let detail: String
        let ready: Bool
        var required = true
        var canResolveDuringStart = false
        var section: StudioSection { id.section }
        var blocksStart: Bool { required && !ready && !canResolveDuringStart }
    }
    struct Issue: Equatable, Identifiable {
        let id = UUID()
        let target: ID
        let message: String
        let resolvesWhenReady: Bool
    }
}

@MainActor extension Interpreter {
    /// Explicit idle opt-in never changes the installation/default policy or grants consent.
    @discardableResult func selectVirtualMicrophone(_ uid: String) -> Bool {
        guard !uid.isEmpty, openingSource == nil,
              let selected = VirtualMicrophone.selection(uid, in: virtuals, active: active,
                                                        diagnosticBusy: diagnosticActivityInProgress) else { return false }
        if selected.uid == virtualUID { return true }
        virtualUID = selected.uid
        consent = false
        persistPreferences()
        return true
    }

    var canRestoreCallTransmission: Bool {
        !virtuals.contains { $0.uid == virtualUID } && virtuals.contains { VirtualMicrophone.provider(for: $0) == .legacy }
    }

    @discardableResult func restoreCallTransmission() -> Bool {
        guard !active, !diagnosticActivityInProgress, canRestoreCallTransmission,
              let bundled = virtuals.first(where: { VirtualMicrophone.provider(for: $0) == .legacy }) else { return false }
        virtualUID = bundled.uid
        consent = false
        persistPreferences()
        return true
    }

    var callTransmissionFailed: Bool {
        active && duplex && (outboundHandoffBlocked || outPhase == .failed)
    }

    var callTransmissionDetail: String {
        if callTransmissionFailed { return outboundHandoffBlockMessage ?? outStatus }
        if virtuals.contains(where: { $0.uid == virtualUID }) { return "Передача голоса готова" }
        return canRestoreCallTransmission ? "Восстановить передачу голоса" : "Переустанови Metaxy, чтобы восстановить передачу голоса."
    }

    var callReadiness: [CallReadiness.Check] {
        let speaker = speakers.first { $0.uid == speakerUID }
        let mic = mics.first { $0.uid == micUID }
        let virtual = virtuals.first { $0.uid == virtualUID }
        let permission = microphoneAuthorization()
        let needsMic = (duplex && outgoingMode.needsMicrophone) || (recordingEnabled && automaticConsentAccepted)
        let micDetail: String
        switch permission {
        case .denied, .restricted: micDetail = "Разреши микрофон в настройках macOS"
        case .notDetermined: micDetail = "Разреши доступ к микрофону"
        default: micDetail = mic?.name ?? "Выбери физический микрофон"
        }
        return [
            .init(id: .application, title: "Приложение звонка", detail: source?.name ?? sourceTitle.map { "Открой " + $0 } ?? "Выбери приложение", ready: source != nil),
            .init(id: .output, title: "Звук", detail: speaker?.name ?? "Выбери наушники или динамики", ready: speaker != nil, required: listeningMode.playsAudio),
            .init(id: .microphone, title: "Микрофон", detail: micDetail, ready: mic != nil && permission == .authorized, required: needsMic, canResolveDuringStart: mic != nil && permission == .notDetermined),
            .init(id: .virtualMicrophone, title: "Голос в звонке", detail: callTransmissionDetail, ready: virtual != nil && !callTransmissionFailed, required: duplex),
            .init(id: .credentials, title: "Подключение моделей", detail: credentialReadinessDetail, ready: credentialsReady, required: !selectedEngines.isEmpty),
            .init(id: .otherVersion, title: "Другие версии Metaxy", detail: anotherVersionRunning ? "Закрой предыдущую версию" : "Других версий не обнаружено", ready: !anotherVersionRunning),
            .init(id: .consent, title: "Согласие участников", detail: callConsentGranted ? "Подтверждено" : "Подтверди перед стартом", ready: callConsentGranted)
        ]
    }

    var firstStartBlocker: CallReadiness.Check? { callReadiness.first { $0.blocksStart } }

    // An explicit start may request microphone access. Background meeting
    // detection must leave that decision to the user in setup.
    var automaticCallBlocker: CallReadiness.Check? {
        callReadiness.first { $0.required && !$0.ready && $0.id != .consent }
    }

    var readyForAutomaticCall: Bool {
        !active && openingSource == nil && !diagnosticActivityInProgress && automaticCallBlocker == nil
    }

    func reportStartIssue(_ target: CallReadiness.ID, message: String? = nil) {
        let detail = message ?? callReadiness.first { $0.id == target }?.detail ?? "Проверь готовность к звонку"
        notice = detail
        startIssue = .init(target: target, message: detail,
                           resolvesWhenReady: callReadiness.first { $0.id == target }?.ready == false)
    }

    func requestMicrophoneAccess() {
        switch microphoneAuthorization() {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor in self?.objectWillChange.send() }
            }
        case .denied, .restricted:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") { NSWorkspace.shared.open(url) }
        default: break
        }
    }
}
