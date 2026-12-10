import Foundation
import Darwin

private final class MeetingCatalogProtocol: URLProtocol {
    static var respond: (URLRequest) throws -> (Int, Data) = { _ in (500, Data()) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (code, data) = try Self.respond(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

@MainActor enum MeetingLLMConnectionTests {
    static func run() async {
        func check(_ value: Bool, _ title: String) { SelfTests.assert(value, "meeting LLM connection: " + title) }
        check(MeetingAccountStatus.parse(route: .codex, code: 0, output: "Logged in using ChatGPT\n") == .signedIn, "Codex subscription status")
        check(MeetingAccountStatus.parse(route: .codex, code: 0, output: "Logged in using an API key") == .otherAccount, "API billing is not subscription billing")
        check(MeetingAccountStatus.parse(route: .codex, code: 1, output: "Logged in using ChatGPT") == .failed, "failed command cannot authenticate")
        check(MeetingAccountStatus.parse(route: .codex, code: 1, output: "Not logged in") == .signedOut, "signed-out status")
        check(MeetingAccountStatus.parse(route: .claude, code: 0, output: "{\"loggedIn\":true,\"authMethod\":\"claude.ai\"}") == .signedIn, "Claude subscription status")
        check(MeetingAccountStatus.parse(route: .claude, code: 0, output: "{\"loggedIn\":true,\"authMethod\":\"api_key\"}") == .otherAccount, "Claude API account distinguished")
        check(MeetingAccountStatus.parse(route: .claude, code: 0, output: "{}") == .failed, "unknown auth status does not imply success")
        let env = MeetingAccountProcess.environment(["HOME": "/tmp", "PATH": "/usr/bin", "OPENAI_API_KEY": "fixture", "ANTHROPIC_API_KEY": "fixture", "CLAUDE_CODE_OAUTH_TOKEN": "fixture"])
        check(env.count == 2 && env["HOME"] == "/tmp", "subscription process does not inherit API secrets")
        check(MeetingAccountProcess.loginURL(in: "Visit https://claude.ai/oauth/authorize?code=test")?.host == "claude.ai", "official sign-in link")
        check(MeetingAccountProcess.loginURL(in: "https://claude.ai.evil.test/auth") == nil && MeetingAccountProcess.loginURL(in: "https://user@claude.ai/auth") == nil, "lookalike and credential-bearing login links rejected")
        check(MeetingAccountProcess.arguments(.claude, login: true) == ["auth", "login", "--claudeai"], "Claude login explicitly selects subscription")
        do {
            // Explicit synthetic-test dependency; production CLI selection is unchanged.
            let fixturePython = ProcessInfo.processInfo.environment["METAXY_SELFTEST_PYTHON"] ?? "/usr/bin/python3"
            let safePathCharacters = CharacterSet(charactersIn: "/abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-")
            var isDirectory: ObjCBool = false
            guard fixturePython.hasPrefix("/"),
                  fixturePython.unicodeScalars.allSatisfy({ safePathCharacters.contains($0) }),
                  FileManager.default.fileExists(atPath: fixturePython, isDirectory: &isDirectory), !isDirectory.boolValue,
                  FileManager.default.isExecutableFile(atPath: fixturePython) else {
                throw CallError("Synthetic test Python must be an executable absolute path without shebang arguments.")
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("between-connection-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let suite = "meeting-connection-test-" + UUID().uuidString
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let config = root.appendingPathComponent("processors.json")
            let fixture = root.appendingPathComponent("catalog.py")
            try """
            #!\(fixturePython)
            import sys,json,time,os
            args=sys.argv[1:]
            def send(value):
                text=json.dumps(value)+'\\n'
                sys.stdout.write(text[:7]);sys.stdout.flush();time.sleep(.015)
                sys.stdout.write(text[7:]);sys.stdout.flush()
            if args==['login','status']:
                print('Logged in using ChatGPT');sys.exit(0)
            if args==['login']: sys.exit(0)
            if args==['auth','status','--json']:
                send({'loggedIn':True,'authMethod':'claude.ai'});sys.exit(0)
            if args==['auth','login','--claudeai']: sys.exit(0)
            first=json.loads(sys.stdin.readline())
            if 'app-server' in args:
                assert args==['-c','model_provider="openai"','app-server']
                assert first['method']=='initialize'
                send({'id':1,'result':{}})
                assert json.loads(sys.stdin.readline())['method']=='initialized'
                for page in range(2):
                    req=json.loads(sys.stdin.readline())
                    assert req['method']=='model/list' and req['params']['modelProvider']=='openai'
                    assert req['params']['includeHidden']==False
                    if page: assert req['params']['cursor']=='page2'
                    send({'id':req['id'],'result':{'data':[{'model':'dynamic-'+str(page),'displayName':'Model '+str(page)}], 'nextCursor':'page2' if page==0 else None}})
            else:
                assert '--strict-mcp-config' in args and '--no-session-persistence' in args
                assert first['type']=='control_request' and first['request']['subtype']=='initialize'
                send({'type':'control_response','response':{'request_id':first['request_id'],'subtype':'success','response':{'models':[{'value':'provider-model','displayName':'Provider Model'}]}}})
            time.sleep(10)
            """.write(to: fixture, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.path)
            for route in [MeetingProcessingRoute.codex, .claude] {
                var draft = MeetingProcessingDraft(route: route); draft.executable = fixture.path
                let models = try await MeetingModelCatalog.cli(draft: draft)
                check(models.map(\.id) == (route == .codex ? ["dynamic-0", "dynamic-1"] : ["provider-model"]), "official \(route.rawValue) discovery protocol and partial JSON lines")
            }
            let settings = MeetingProcessingController(configURL: config, defaults: defaults, storeKey: { _, _ in check(false, "subscription must not write an API key") }, loadKey: { _ in "" })
            settings.draft.executable = fixture.path
            settings.useAccount()
            check(settings.savedRoute == nil, "unverified account cannot be connected")
            settings.checkAccount()
            for _ in 0..<150 where settings.account == .checking { try await Task.sleep(for: .milliseconds(10)) }
            check(settings.account == .signedIn && settings.savedRoute == nil, "auth discovery alone does not change selected connection (account=\(String(describing: settings.account)), savedRoute=\(settings.savedRoute?.rawValue ?? "nil"))")
            settings.checkAccount(login: true, activateAfterLogin: false)
            for _ in 0..<150 where settings.account == .checking { try await Task.sleep(for: .milliseconds(10)) }
            check(settings.account == .signedIn && settings.savedRoute == nil && !FileManager.default.fileExists(atPath: config.path), "center login authenticates without activating an unsaved connection")
            settings.useAccount()
            check(settings.savedRoute == .codex && FileManager.default.fileExists(atPath: config.path), "reuse signed-in account saves working CLI profile")
            settings.select(.claude, persist: false); settings.draft.executable = fixture.path
            settings.checkAccount(login: true)
            for _ in 0..<150 where settings.account == .checking { try await Task.sleep(for: .milliseconds(10)) }
            check(settings.account == .signedIn && settings.savedRoute == .claude, "login is followed by fresh subscription verification and saving")
            settings.select(.api, persist: false)
            check(settings.savedRoute == .claude && settings.activeModel.isEmpty, "opening an incomplete connection preserves active profile")
            settings.selectActive()
            check(settings.draft.route == .claude, "model list uses the active saved connection")

            var stored: [String: String] = [:], discoveries = 0
            let api = MeetingProcessingController(configURL: root.appendingPathComponent("api.json"), defaults: defaults,
                storeKey: { stored[$0] = $1 }, loadKey: { stored[$0] ?? "" }, catalog: { draft, credential in
                    discoveries += 1
                    check(draft.provider == "openai" && credential == "fixture-value", "catalog is scoped to selected provider and credential")
                    try? await Task.sleep(for: .milliseconds(70))
                    return [MeetingModelOption(id: "from-account", title: "Account model")]
                })
            api.select(.api, persist: false); api.refreshModels()
            check(discoveries == 0 && !api.loadingModels, "empty API key causes no network request")
            api.key = "fixture-value"; api.refreshModels()
            try await Task.sleep(for: .milliseconds(10)); api.key = "changed-value"
            try await Task.sleep(for: .milliseconds(100))
            check(api.models.isEmpty && !api.loadingModels, "old catalog is discarded after changing key")
            api.key = "fixture-value"; api.refreshModels()
            for _ in 0..<100 where api.loadingModels { try await Task.sleep(for: .milliseconds(10)) }
            check(api.models.map(\.id) == ["from-account"], "provider catalog supplies model choices")
            api.draft.model = "from-account"; api.connectAPI()
            check(api.savedRoute == .api && stored["openai"] == "fixture-value" && api.key.isEmpty, "connect stores key through credential adapter and clears field")
            let disk = try String(contentsOf: api.configURL, encoding: .utf8)
            check(!disk.contains("fixture-value") && disk.contains("from-account"), "model persists without credential in configuration")
            api.selectAPI("openrouter")
            check(api.models.isEmpty && api.draft.model.isEmpty && api.apiPreset == "openrouter", "provider switch clears stale model and catalog")
            check(api.activeModel == "from-account", "an unsaved API provider cannot replace the connected model")
            api.selectActive()
            check(api.draft.provider == "openai" && api.draft.model == "from-account", "model discovery restores the saved connection even within the same API route")

            var draft = MeetingProcessingDraft(route: .api)
            let request = try MeetingModelCatalog.request(draft: draft, key: "fixture-value")
            check(request.url?.absoluteString == "https://api.openai.com/v1/models" && request.httpMethod == "GET" && request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-value", "catalog request uses GET and authorization header")
            for endpoint in ["http://external.test/v1", "https://user:password@external.test/v1", "https://external.test/v1?token=test", "https://external.test/v1#token"] {
                draft.endpoint = endpoint
                check((try? MeetingModelCatalog.request(draft: draft, key: "fixture")) == nil, "unsafe catalog address rejected")
            }
            draft = MeetingProcessingDraft(route: .ollama)
            check(try MeetingModelCatalog.request(draft: draft, key: "").url?.path == "/api/tags", "Ollama uses installed-model catalog")
            let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [MeetingCatalogProtocol.self]
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            var pages = 0
            MeetingCatalogProtocol.respond = { request in
                pages += 1
                let page = request.url?.query == nil ? "{\"data\":[{\"id\":\"account-only\"}],\"has_more\":true,\"last_id\":\"next\"}" : "{\"data\":[{\"id\":\"second\"},{\"id\":\"account-only\"}]}"
                return (200, Data(page.utf8))
            }
            draft = MeetingProcessingDraft(route: .api)
            let models = try await MeetingModelCatalog.http(draft: draft, key: "fixture", session: session)
            check(models.map(\.id) == ["account-only", "second"] && pages == 2, "API catalog follows pagination and deduplicates")
            MeetingCatalogProtocol.respond = { _ in (401, Data("private-provider-error".utf8)) }
            do { _ = try await MeetingModelCatalog.http(draft: draft, key: "fixture", session: session); check(false, "401 must fail") }
            catch { check(!error.localizedDescription.contains("private-provider-error"), "auth denial does not expose provider response") }
            MeetingCatalogProtocol.respond = { _ in (200, Data("{\"data\":[]}".utf8)) }
            do { _ = try await MeetingModelCatalog.http(draft: draft, key: "fixture", session: session); check(false, "empty catalog must fail") }
            catch { check(true, "empty catalog handled without invented model choices") }
            MeetingCatalogProtocol.respond = { _ in (200, Data("{\"models\":[{\"name\":\"installed-local\"}]}".utf8)) }
            let local = try await MeetingModelCatalog.http(draft: MeetingProcessingDraft(route: .ollama), key: "", session: session)
            check(local.map(\.id) == ["installed-local"], "local catalog uses model names returned by Ollama")

            let process = MeetingAccountProcess()
            let task = Task { try await process.run(executable: "/bin/sleep", arguments: ["10"], timeout: 10) }
            try await Task.sleep(for: .milliseconds(30)); task.cancel()
            do { _ = try await task.value; check(false, "cancelled process must fail") }
            catch { check(error is CancellationError, "cancellation stops owned process") }
            let start = ProcessInfo.processInfo.systemUptime
            do { _ = try await MeetingAccountProcess().run(executable: "/bin/sleep", arguments: ["10"], timeout: 0.1); check(false, "timeout must fail") }
            catch { check(ProcessInfo.processInfo.systemUptime - start < 2, "timeout is bounded and does not block UI") }
        } catch { check(false, "fixtures failed: " + error.localizedDescription) }
    }

    /// Read-only real installed CLIs: initialization and catalogs, no model turn.
    static func catalogSmoke(directory: URL) async -> Int32 {
        var report: [[String: Any]] = []
        for route in [MeetingProcessingRoute.codex, .claude] {
            do {
                let models = try await MeetingModelCatalog.cli(draft: MeetingProcessingDraft(route: route))
                report.append(["connection": route.rawValue, "status": "PASS", "models": models.map(\.id), "generation_requested": false])
            } catch { report.append(["connection": route.rawValue, "status": "FAIL", "message": error.localizedDescription]) }
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("catalog.json"))
        } catch { return 2 }
        return report.allSatisfy { $0["status"] as? String == "PASS" } ? 0 : 1
    }
}
