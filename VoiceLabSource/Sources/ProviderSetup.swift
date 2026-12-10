import SwiftUI
import AppKit

// Dedicated local preflight tool, independent of the active call UI. No
// capture or playback permissions, only explicitly requested provider test.
@MainActor final class ProviderSetupApplication:NSObject,NSApplicationDelegate{
    var window:NSWindow?
    func applicationDidFinishLaunching(_ notification:Notification){
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:560,height:420),styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
        window.title=L10n.text("Metaxy · Подключение API")
        window.contentView=NSHostingView(rootView:ProviderSetupView())
        window.center();window.makeKeyAndOrderFront(nil);NSApp.activate(ignoringOtherApps:true);self.window=window
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{true}
}
@MainActor struct ProviderSetupView:View{
    @AppStorage(AppLanguage.storageKey) private var appLanguage = AppLanguage.stored().rawValue
    @StateObject private var vm=ProviderSetupState()
    var body:some View{
        VStack(alignment:.leading,spacing:14){
            Text(L10n.text("Подключение API")).font(.title.bold())
            Text(L10n.text("Отдельный тест · реальные звонки не захватываются")).foregroundStyle(.secondary)
            Picker(L10n.text("Провайдер"),selection:$vm.provider){
                ForEach(ExpansionProvider.allCases,id:\.self){p in Text(p.model).tag(p)}
            }.disabled(vm.checking)
            SecureField(L10n.text("Ключ API"),text:$vm.key).disabled(vm.checking)
                .textFieldStyle(.roundedBorder).accessibilityIdentifier("providerAPIKey")
            Text(L10n.text(vm.stored ? "Ключ найден в Связке ключей." : "Ключ хранится в macOS, не в файлах.")).font(.caption).foregroundStyle(.secondary)
            HStack {
                Button(L10n.text("Сохранить ключ")){vm.save()}.disabled(vm.checking || vm.key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                Button(L10n.text("Проверить RU ↔ EN")){vm.check()}.keyboardShortcut(.defaultAction).disabled(vm.checking)
                if vm.checking{ProgressView().controlSize(.small);Button(L10n.text("Отменить")){vm.task?.cancel()}}
            }
            Divider()
            ScrollView{Text(L10n.text(vm.status)).font(.system(.body,design:.monospaced)).frame(maxWidth:.infinity,alignment:.leading).textSelection(.enabled)}
            Spacer(minLength:0)
        }.padding(24).frame(width:560,height:420).studioMonochrome().environment(\.locale, L10n.language.locale)
        .onChange(of:appLanguage) { _, _ in
            NSApp.windows.filter { $0.contentView is NSHostingView<ProviderSetupView> }.forEach {
                $0.title = L10n.text("Metaxy · Подключение API")
            }
        }
        .onAppear{vm.load()}.onChange(of:vm.provider){_,_ in vm.load()}
    }
}
@MainActor final class ProviderSetupState:ObservableObject{
    @Published var provider:ExpansionProvider = .pinch
    @Published var key=""
    @Published var status="Вставьте ключ разработчика. Тест отправит только две короткие синтетические реплики."
    @Published var checking=false
    @Published var stored=false
    var task:Task<Void,Never>?
    func load(){
        key="";stored=false
        status="Нажмите «Проверить RU ↔ EN», чтобы прочитать сохранённый ключ. Если macOS спросит доступ к Связке ключей, подтвердите его."
    }
    func save(){
        let trimmed=key.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty else{return}
        do {
            try KeyStore.saveProvider(trimmed,name:provider.credential)
            ProviderValidation.clear(engine:VoiceEngine(rawValue:provider.rawValue)!)
            key="";stored=true;status="Ключ сохранён в Связке ключей. Запустите тест."
        }catch{status="Не удалось сохранить ключ."}
    }
    func check(){
        guard !checking,let engine=VoiceEngine(rawValue:provider.rawValue) else{return}
        let current=provider
        checking=true;status="Читаем ключ в Связке ключей…"
        task=Task{@MainActor in
            defer{checking=false;task=nil}
            let key=await Task.detached(priority:.userInitiated){KeyStore.loadProvider(current.credential)}.value
            guard !Task.isCancelled else{return}
            guard !key.isEmpty else{stored=false;status="Ключ не найден или доступ к Связке ключей не разрешён.";return}
            stored=true;status="Два независимых потока · подключаемся…"
            do{
                let results=try await ProviderSmoke.duplex(engine:engine,key:key,eleven:"",textKey:"",workspace:"")
                ProviderValidation.save(engine:engine,key:key)
                status="PASS · Голос и текст в обоих направлениях\n"+results.map{"\($0.short) · \(String(format:"%.1f", $0.voice)) с PCM\n\($0.text)"}.joined(separator:"\n\n")
            }catch{
                if CredentialProbeFailure.isDefinitiveDenial(error) {
                    ProviderValidation.clear(engine:engine)
                    status="FAIL · "+ExpansionSafety.localized(current,error:error).localizedDescription
                } else {
                    status="ПРОВЕРКА НЕ ЗАВЕРШЕНА · предыдущая проверка сохранена. "+ExpansionSafety.localized(current,error:error).localizedDescription
                }
            }
        }
    }
}
