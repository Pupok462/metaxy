import Foundation
import Security

@MainActor enum ProviderManagementTests {
    static func run() async {
        func check(_ condition: Bool, _ title: String) { SelfTests.assert(condition, "provider management: " + title) }

        // Diagnostic CLI follows only approved application slots, with no
        // interactive access or fallback around an explicit refusal.
        var lookups = 0
        let denied = KeyStore.resolveSmokeKey(migrationBlocked: false) { _ in
            lookups += 1
            return .unavailable(-25308)
        }
        if case .unavailable = denied { check(lookups == 1, "CLI does not fall through after access denial") }
        else { check(false, "CLI preserves access-denied result") }
        lookups = 0
        let disconnected = KeyStore.resolveSmokeKey(migrationBlocked: true) { _ in lookups += 1; return .missing }
        if case .missing = disconnected { check(lookups == 1, "CLI respects legacy migration block") }
        else { check(false, "CLI migration block refuses fallback") }
        lookups = 0
        let migrated = KeyStore.resolveSmokeKey(migrationBlocked: false) { _ in
            lookups += 1
            return lookups == 3 ? .available("local-fixture") : .missing
        }
        if case .available(let fixture) = migrated {
            check(fixture == "local-fixture" && lookups == 3, "CLI accepts an authorized legacy slot when newer items are missing")
        } else { check(false, "CLI restores documented legacy key") }
        lookups = 0
        let legacyDenied = KeyStore.resolveSmokeKey(migrationBlocked: false) { _ in
            lookups += 1
            return lookups == 1 ? .missing : .unavailable(-25293)
        }
        if case .unavailable = legacyDenied { check(lookups == 2, "CLI stops at legacy permission denial") }
        else { check(false, "CLI preserves legacy access denial") }

        let boot = Interpreter()
        var initial = DarwinBoolean(false)
        check(SecKeychainGetUserInteractionAllowed(&initial) == errSecSuccess, "read initial Keychain policy")
        let snapshot = KeyStore.startupCredentials { name, _ in
            var enabled = DarwinBoolean(true)
            check(SecKeychainGetUserInteractionAllowed(&enabled) == errSecSuccess && !enabled.boolValue, "no startup authentication UI")
            return name == "eleven" ? .unavailable(-25308) : .missing
        }
        var restored = DarwinBoolean(!initial.boolValue)
        check(SecKeychainGetUserInteractionAllowed(&restored) == errSecSuccess && restored.boolValue == initial.boolValue,
              "restore interaction after startup")
        for (slot, result) in snapshot { boot.restoreCredential(slot, result: result) }
        check(boot.lockedCredentials == [.eleven], "locked and absent credentials remain distinct")
        await boot.unlockCredential(.eleven) { _ in .unavailable(-25308) }
        check(boot.elevenKey.isEmpty && boot.lockedCredentials == [.eleven], "denial stays retryable")
        await boot.unlockCredential(.eleven) { name in name == "eleven" ? .available("fixture") : .missing }
        check(boot.elevenKey == "fixture" && boot.key.isEmpty && boot.lockedCredentials.isEmpty, "unlock only selected provider")

        let vm = Interpreter()
        vm.key = "local-test-key"
        check(vm.credentialReady(.live) && vm.capabilityStatus(.openAI).contains("не проверен"),
              "legacy key stays usable without claiming validation")
        let partial = CredentialCapabilityState(slot: .openAI, key: vm.key, workspace: "", passed: [.realtimeTranslate], failed: [.live, .captionASR])
        vm.credentialCapabilities[.openAI] = partial
        check(!vm.credentialReady(.live) && !vm.credentialReady(.liveTechnical) && vm.credentialReady(.translate),
              "OpenAI model capabilities are independent; both Live profiles share the same endpoint")
        check(!vm.credentialReady(.openAICaptions) && vm.capabilityStatus(.openAI) == "Частичный доступ",
              "streaming captions aren't inferred from a voice model's access")
        vm.key = "replacement-test-key"
        check(vm.credentialReady(.live) && vm.capabilityState(.openAI) == nil,
              "capability evidence cannot follow a different credential")

        let qwen = CredentialCapabilityState(slot: .qwen, key: "fixture", workspace: "ws-test", passed: [.nativeDuplex], failed: [])
        check(qwen.matches(slot: .qwen, key: "fixture", workspace: "ws-test") &&
              !qwen.matches(slot: .qwen, key: "fixture", workspace: "ws-other"),
              "Qwen workspace scopes capability evidence")
        check(!qwen.matches(slot: .pinch, key: "fixture", workspace: "ws-test"),
              "capability evidence is scoped to the correct credential slot")

        vm.elevenKey = "eleven-fixture"
        vm.textKey = "responses-fixture"
        vm.credentialCapabilities[.eleven] = CredentialCapabilityState(slot: .eleven, key: vm.elevenKey, workspace: "", passed: [.elevenDialogue], failed: [.elevenScribe])
        check(!vm.credentialReady(.streamingCascadeWS), "TTS alone cannot establish cascade readiness")
        vm.credentialCapabilities[.eleven] = CredentialCapabilityState(slot: .eleven, key: vm.elevenKey, workspace: "", passed: [.elevenScribe, .elevenDialogue], failed: [.nativeDuplex])
        vm.credentialCapabilities[.responses] = CredentialCapabilityState(slot: .responses, key: vm.textKey, workspace: "", passed: [], failed: [.responses])
        check(!vm.credentialReady(.streamingCascadeWS), "cascade requires its independent Responses capability")
        vm.credentialCapabilities[.responses] = CredentialCapabilityState(slot: .responses, key: vm.textKey, workspace: "", passed: [.responses], failed: [])
        check(vm.credentialReady(.streamingCascadeWS) && !vm.credentialReady(.elevenNative),
              "verified cascade stages do not imply native ElevenLabs entitlement")
        check(StudioCredential.eleven.requiredCapabilities(for: .streamingCascadeWS) == [.elevenScribe, .elevenDialogue] &&
              StudioCredential.eleven.requiredCapabilities(for: .elevenNative) == [.nativeDuplex] &&
              StudioCredential.responses.requiredCapabilities(for: .streamingCascadeWS) == [.responses],
              "model-specific key replacement checks the correct capabilities")

        // A partially connected provider has no selectable models but can
        // still open its independent management panel and remove the key.
        let partialProvider = Interpreter()
        partialProvider.elevenKey = "tts-only-fixture"
        check(!partialProvider.hasCredential(.streamingCascadeWS) && !partialProvider.credentialReady(.elevenNative) &&
              partialProvider.providerDestination(.eleven) == .manage(.eleven),
              "hidden and partially configured provider has an independent management route")
        partialProvider.credentialCapabilities[.eleven] = CredentialCapabilityState(slot: .eleven, key: partialProvider.elevenKey,
            workspace: "", passed: [.elevenDialogue], failed: [.elevenScribe])
        let unavailable = CredentialMutationStorage(write: { _, _ in throw CallError("fixture storage denied") },
                                                     clearEvidence: { _ in check(false, "failed write cannot clear evidence") },
                                                     saveWorkspace: { _ in check(false, "unexpected workspace write") })
        do {
            try partialProvider.updateCredential(.eleven, value: nil, workspace: "", storage: unavailable)
            check(false, "failed key removal must fail")
        } catch {
            check(partialProvider.elevenKey == "tts-only-fixture" && partialProvider.capabilityState(.eleven) != nil,
                  "failed storage removal preserves the partial key and evidence")
        }
        var removed = false, evidenceCleared = false
        let memory = CredentialMutationStorage(write: { slot, value in removed = slot == .eleven && value == nil },
                                               clearEvidence: { slot in evidenceCleared = slot == .eleven },
                                               saveWorkspace: { _ in check(false, "unexpected workspace write") })
        do {
            try partialProvider.updateCredential(.eleven, value: nil, workspace: "", storage: memory)
            check(removed && evidenceCleared && partialProvider.elevenKey.isEmpty &&
                  partialProvider.capabilityState(.eleven) == nil && partialProvider.providerDestination(.eleven) == .key(.eleven),
                  "disconnect clears stored evidence and returns provider to connection form")
        } catch { check(false, "independent disconnection succeeds") }

        let lock = Interpreter()
        lock.key = "stored-fixture"
        lock.validatingModelCredential = true
        var invoked = false
        do {
            try await lock.connectModelCredential(.openAI, candidate: "new-fixture", workspace: "", target: nil, probe: { _, _ in
                invoked = true
                return CredentialProbeReport()
            })
            check(false, "concurrent validation must be rejected")
        } catch {
            check(!invoked && lock.key == "stored-fixture", "concurrent validation rejected before network work")
        }
        do {
            try lock.updateCredential(.openAI, value: nil, workspace: "")
            check(false, "credential removal during validation must be rejected")
        } catch { check(lock.key == "stored-fixture", "credential removal guarded before Keychain access") }
        lock.testOutput()
        lock.testMicrophone()
        lock.runBenchmark()
        lock.checkExpansion()
        lock.checkAPI()
        lock.start()
        check(!lock.testingOutput && !lock.testingMic && !lock.testingModels && !lock.checking && !lock.active && !lock.canStart,
              "validation blocks manual start and audio/API tests")
        lock.validatingModelCredential = false

        // A stored key is checked directly, with an in-memory evidence sink;
        // this test never calls Keychain, UserDefaults persistence, or the network.
        var checkedKey = ""
        var savedState: CredentialCapabilityState?
        do {
            try await lock.revalidateModelCredential(.openAI, saveState: { state, _ in savedState = state }, probe: { key, _ in
                checkedKey = key
                check(lock.diagnosticActivityInProgress && !lock.canManageCredentials, "revalidation holds the activity gate while suspended")
                return CredentialProbeReport(results: [.live: .passed, .realtimeTranslate: .issue(.accessDenied)])
            })
            check(checkedKey == "stored-fixture" && lock.key == checkedKey && savedState?.passed == [.live] && !lock.validatingModelCredential,
                  "revalidation uses stored key and records exact partial result without key replacement")
        } catch { check(false, "fixture revalidation succeeds") }

        check(CredentialProbeFailure.isDefinitiveDenial(CallError("OpenAI streaming translation HTTP 403")) &&
              CredentialProbeFailure.isDefinitiveDenial(CallError("Scribe: auth_error")) &&
              !CredentialProbeFailure.isDefinitiveDenial(CallError("OpenAI streaming translation HTTP 429")) &&
              !CredentialProbeFailure.isDefinitiveDenial(URLError(.timedOut)),
              "auth denial distinguished from rate limit and timeout")
        let previous = lock.capabilityState(.openAI)
        let lifecycleSuite = "local.metaxy.lifecycle.test." + UUID().uuidString
        let lifecycleDefaults = UserDefaults(suiteName: lifecycleSuite)!
        defer { lifecycleDefaults.removePersistentDomain(forName: lifecycleSuite) }
        let lifecycleScope = StudioCredential.openAI.rawValue + "/"
        let expiry = Date().addingTimeInterval(-86400)
        let oldChecked = Date().addingTimeInterval(-7200)
        CredentialLifecycleMetadata(fingerprint: CredentialLifecycleMetadata.fingerprint(key: lock.key, scope: lifecycleScope), expiresAt: expiry, source: .user, checkedAt: oldChecked)
            .save(slot: StudioCredential.openAI.rawValue, defaults: lifecycleDefaults)
        do {
            let report = try await lock.revalidateModelCredential(.openAI, saveState: { _, _ in
                check(false, "inconclusive revalidation does not overwrite old evidence")
            }, lifecycleDefaults: lifecycleDefaults, probe: { _, _ in CredentialProbeReport(results: [.live: .issue(.transport(.timedOut)),
                                                               .realtimeTranslate: .issue(.http(429))]) })
            check(report.inconclusive.contains(.live) && lock.capabilityState(.openAI) == previous &&
                  lock.credentialReady(.live), "transient failure preserves verified access")
            let metadata = CredentialLifecycleMetadata.load(slot: StudioCredential.openAI.rawValue, key: lock.key, scope: lifecycleScope, defaults: lifecycleDefaults)
            check(metadata?.expiresAt == expiry && metadata?.status() == .expired && (metadata?.checkedAt ?? oldChecked) > oldChecked,
                  "timeout records latest attempt and preserves expired metadata")
        } catch { check(false, "inconclusive revalidation returns a separate result") }

        do {
            let event: [String: Any] = ["type": "error", "error": ["type": "authentication_error", "code": "invalid_api_key", "message": "synthetic"]]
            let wrapped = ProviderSessionFailure.event(event, engine: .live)!
            try await lock.revalidateModelCredential(.openAI, saveState: { _, _ in }, lifecycleDefaults: lifecycleDefaults, probe: { _, _ in
                CredentialProbeReport(results: [.live: .issue(CredentialProbeFailure(wrapped))])

            })
            check(!lock.credentialReady(.live) && lock.capabilityState(.openAI)?.failed.contains(.live) == true &&
                  lock.key == "stored-fixture", "definitive denial revokes only capability evidence, not original key")
            let metadata = CredentialLifecycleMetadata.load(slot: StudioCredential.openAI.rawValue, key: lock.key, scope: lifecycleScope, defaults: lifecycleDefaults)
            check(metadata?.expiresAt == expiry && (metadata?.checkedAt ?? oldChecked) > oldChecked,
                  "rejection preserves expiry and records latest attempt")
        } catch { check(false, "definitive rejection returns a result") }

        // A replacement selected from a particular model must preserve that
        // model's ability to run, even when a different capability succeeds.
        do {
            try await lock.connectModelCredential(.openAI, candidate: "partial-replacement", workspace: "", target: .live,
                                                   probe: { _, _ in CredentialProbeReport(results: [.realtimeTranslate: .passed,
                                                                                                     .live: .issue(.accessDenied)]) })
            check(false, "partial key must not replace target model's credential")
        } catch { check(lock.key == "stored-fixture" && !lock.validatingModelCredential, "failed target probe preserves installed key") }

        do {
            try await lock.revalidateModelCredential(.openAI, saveState: { _, _ in check(false, "cancelled validation must not persist") }, probe: { _, _ in
                throw CancellationError()
            })
            check(false, "cancelled validation must fail")
        } catch { check(lock.key == "stored-fixture" && !lock.validatingModelCredential, "cancelled revalidation releases lock and preserves key") }

        // Hold the first capability until another result is delivered to the UI.
        // A serial check must fail this assertion without hanging the suite.
        let gate = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let deadline = Task {
            try? await Task.sleep(for: .seconds(1))
            gate.continuation.finish()
        }
        defer { deadline.cancel() }
        var updates: [CredentialCapability: CredentialProbeResult] = [:]
        do {
            let report = try await StudioCredential.openAI.probe(candidate: "fixture", workspace: "", onResult: { capability, result in
                updates[capability] = result
                if capability == .responses { gate.continuation.yield(true); gate.continuation.finish() }
            }, check: { capability in
                switch capability {
                case .live:
                    var iterator = gate.stream.makeAsyncIterator()
                    check(await iterator.next() == true, "OpenAI results arrive while the first endpoint is still pending")
                    throw URLError(.timedOut)
                case .realtimeTranslate: throw CallError("permission_denied: sensitive error detail")
                case .captionASR: throw NSError(domain: NSURLErrorDomain, code: URLError.cannotFindHost.rawValue)
                default: break
                }
            })
            check(updates == report.results && report.passed == [.responses] && report.failed == [.realtimeTranslate] &&
                  report.inconclusive == [.live, .captionASR], "each endpoint gets a result without discarding transient reasons")
            check(updates[.live] == .issue(.transport(.timedOut)) && updates[.captionASR] == .issue(.transport(.cannotFindHost)) &&
                  updates[.realtimeTranslate] == .issue(.accessDenied), "probe reports safe, specific reasons without provider text")
        } catch { check(false, "independent endpoint verification delivers a report") }
        check(CredentialProbeFailure(CallError("OpenAI streaming translation HTTP 429")) == .http(429) &&
              CredentialProbeFailure(CallError("unexpected sensitive detail")) == .unexpectedResponse,
              "HTTP status is retained while arbitrary server text is discarded")
        let exhausted = CredentialProbeFailure(CallError("credit_balance_exhausted: test account has no credits"))
        let quotaEvent: [String: Any] = ["type": "error", "error": ["type": "server_error", "code": "api_key_spend_limit_exceeded"]]
        let quotaFailure = ProviderSessionFailure.event(quotaEvent, engine: .live)!
        check(quotaFailure.recovery == .none && CredentialProbeFailure(quotaFailure) == .usageLimitExceeded,
              "server_error with terminal spend limit does not reconnect and retains billing classification")
        check(exhausted == .creditsExhausted && !exhausted.isDefinitiveDenial &&
              CredentialProbeFailure(CallError("OpenAI streaming translation HTTP 429", providerCode: "credit_balance_exhausted")) == exhausted,
              "billing errors from WebSocket and HTTP preserve existing credential evidence")
    }
}
