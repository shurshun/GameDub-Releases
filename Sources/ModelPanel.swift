import SwiftUI
import CryptoKit

@MainActor final class VoiceManager:ObservableObject {
  static let shared=VoiceManager()
  let root=URL.applicationSupportDirectory.appending(path:"GameDub/Models").resolvingSymlinksInPath()
  private let legacy=URL.applicationSupportDirectory.appending(path:"GameDub/Assistant/Voices/model").resolvingSymlinksInPath()
  @Published private(set) var store:VoiceStore?
  private var release:URL {root.appending(path:"installed.json")}
  private var proposal:URL {root.appending(path:"pending.json")}
  @Published private(set) var next:VoiceStore?
  @Published private(set) var available=false
  @Published private(set) var message="Не установлена"
  @Published private(set) var meter=""
  @Published private(set) var progress=0.0
  @Published private(set) var busy=false
  @Published private(set) var downloading=false
  private var worker:Task<Void,Error>?
  private var first=true
  private var last=Date()
  private var baseline:Int64=0
  private let fm=FileManager.default
  var supported:Bool {
    #if arch(arm64)
    return VoiceRuntime.present && ProcessInfo.processInfo.physicalMemory>=8*1024*1024*1024
    #else
    return false
    #endif
  }
  var old:URL? { fm.fileExists(atPath:legacy.appending(path:"model.safetensors").path) ? legacy:nil }
  static func bytes(_ n:Int64)->String {ByteCountFormatter.string(fromByteCount:n,countStyle:.file)}
  init() {
    do {
      try fm.createDirectory(at:root,withIntermediateDirectories:true)
      let bundled=try VoiceCatalog.builtIn()
      let current=(try? VoiceRelease.read(Data(contentsOf:release))) ?? bundled
      store=VoiceStore(root:root,catalog:current)
      if let pending=try? VoiceRelease.read(Data(contentsOf:proposal)),pending.revision != current.revision {
        next=VoiceStore(root:root,catalog:pending)
      }
    }catch{message=error.localizedDescription}
  }
  func start() {
    guard first,let store else {return}
    first=false
    if fm.fileExists(atPath:store.folder.path){run(check:true)}
    else if let old,!UserDefaults.standard.bool(forKey:"vox.removed"){run(source:old)}
    else if store.partial>0 {message="Приостановлено · "+Self.bytes(store.partial)}
  }
  private func update(_ n:Int64) {
    guard busy,let store else {return}
    progress=Double(n)/Double(store.catalog.bytes)
    let elapsed=Date().timeIntervalSince(last)
    if n<baseline {baseline=n;last=Date()}
    else if elapsed>0.5 && n>baseline {
      let rate=Double(n-baseline)/elapsed
      meter=Self.bytes(n)+" · "+Self.bytes(Int64(rate))+"/с · ≈ "+String(Int(Double(store.catalog.bytes-n)/rate))+" с"
    }
    if n==store.catalog.bytes {meter="Проверка SHA-256…"}
  }
  func updates() {
    guard !busy else {return}
    busy=true;message="Проверяю обновления VoxCPM2…"
    Task {
      defer {busy=false}
      do {
        let url=URL(string:"https://github.com/shurshun/GameDub/releases/download/voice-models/voxcpm2.json")!
        let (data,response)=try await URLSession.shared.data(for:URLRequest(url:url,timeoutInterval:18))
        guard let http=response as? HTTPURLResponse,http.statusCode==200 else {
          throw Failure("Отдельный каталог обновлений пока недоступен")
        }
        let catalog=try VoiceRelease.read(data)
        if catalog.revision==store?.catalog.revision {message="Установлена актуальная версия";return}
        try data.write(to:proposal,options:.atomic)
        next=VoiceStore(root:root,catalog:catalog)
        message="Доступна новая версия · "+VoiceManager.bytes(catalog.bytes)
      }catch{message=error.localizedDescription}
    }
  }
  func run(source:URL?=nil,check:Bool=false,upgrade:Bool=false) {
    guard !busy,let store=upgrade ? next:self.store,supported else {return}
    busy=true;downloading=source==nil && !check
    meter="";last=Date();baseline=downloading ? store.partial:0;progress=0
    message=check ? "Проверяю файлы…":downloading ? "Скачиваю с Hugging Face…":"Проверяю локальные файлы…"
    let job=Task.detached(priority:.utility) { [self] in
      if check {try store.verify(store.model)}
      else {try await store.install(from:source){ n in Task { @MainActor in self.update(n) } }}
    }
    worker=job
    Task {
      defer {worker=nil;busy=false;downloading=false;meter=""}
      do {
        try await job.value
        if upgrade {
          let data=try Data(contentsOf:proposal)
          guard try VoiceRelease.read(data).revision==store.catalog.revision else {throw Failure("Каталог изменился")}
          try data.write(to:release,options:.atomic)
          let previous=self.store
          self.store=store;next=nil
          try? fm.removeItem(at:proposal)
          if let previous,previous.folder != store.folder {try? fm.removeItem(at:previous.folder)}
        }
        available=true;message="Установлена · SHA-256 совпадает"
        UserDefaults.standard.set(false,forKey:"vox.removed")
      }catch{
        if check {available=false}
        message=job.isCancelled ? "Пауза · "+Self.bytes(store.partial):error.localizedDescription
      }
    }
  }
  func pause(){worker?.cancel()}
  func choose(){
    let panel=NSOpenPanel()
    panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.prompt="Проверить и установить"
    panel.message="Папка VoxCPM2-8bit с весами, конфигурацией и токенизатором"
    if panel.runModal() == .OK,let url=panel.url {run(source:url.resolvingSymlinksInPath())}
  }
  func remove(){
    guard !busy,let store else {return}
    do {
      if let next {try? fm.removeItem(at:next.staging)}
      for path in [store.folder,store.staging] where fm.fileExists(atPath:path.path) {try fm.removeItem(at:path)}
      available=false;message="Не установлена";progress=0
      UserDefaults.standard.set(true,forKey:"vox.removed")
    } catch { message=error.localizedDescription }
  }
}
struct ModelPanel:View {
  @ObservedObject var model:Model
  @ObservedObject private var voice=VoiceManager.shared
  @State private var confirm=false
  @State private var result=""
  private var users:String {
    Set(model.library.filter{ $0.info.requiresVoiceModel }.map{$0.info.game}).sorted().joined(separator:", ")
  }
  var body:some View {
    VStack(alignment:.leading,spacing:13) {
      if let s=voice.store {
        HStack{
          Text("Занято "+VoiceManager.bytes((voice.available ? s.catalog.bytes:0)+s.partial+(voice.next?.partial ?? 0))).bold()
          Spacer()
          Text("Свободно "+VoiceManager.bytes(s.free)).foregroundStyle(.secondary)
        }
        Divider()
        HStack {
          Label("VoxCPM2 · 8 бит",systemImage:"waveform").bold()
          Spacer()
          Text(VoiceManager.bytes(s.catalog.bytes)+" · "+String(s.catalog.revision.prefix(7))).monospacedDigit()
        }
        Text(users.isEmpty ? "Синтез голосов Чуви из пакетов" : "Дикторы · "+users).lineLimit(2)
        Text(voice.supported ? voice.message:"Нужны Apple Silicon, 8 ГБ памяти и встроенный движок").foregroundStyle(voice.available ? Color.green:Color.orange).lineLimit(2)
        if voice.busy {
          ProgressView(value:voice.downloading ? voice.progress:nil)
          HStack {
            Text(voice.meter).font(.callout)
            Spacer()
            if voice.downloading {Button("Пауза"){voice.pause()}}
          }
        } else {
          HStack {
            if voice.available {
              Button("Проверить"){model.chewie.unloadVoice();voice.run(check:true)}
              if let next=voice.next {
                Button(next.partial>0 ? "Продолжить обновление":"Обновить"){model.chewie.unloadVoice();voice.run(upgrade:true)}
              } else {
                Button("Найти обновления"){voice.updates()}.help("Проверить подписанный каталог GameDub на GitHub")
              }
            } else {
              Button(s.partial>0 ? "Продолжить":"Скачать"){voice.run()}.buttonStyle(.borderedProminent)
              if let old=voice.old {Button("Использовать найденную"){voice.run(source:old)}}
            }
            Button("Из папки…"){voice.choose()}
            Spacer()
            if voice.available || s.partial>0 || FileManager.default.fileExists(atPath:s.folder.path) {
              Button("Удалить",role:.destructive){confirm=true}
            }
          }.disabled(!voice.supported || model.running || model.chewie.active || model.chewie.mic)
        }
        Divider()
        Label("Детектор «Чуви» и голосовой движок",systemImage:"mic").bold()
        Text("Встроены в GameDub · обновляются вместе с приложением").font(.callout)
        HStack {
          Button("Проверить компоненты"){
            let fm=FileManager.default
            let names=["wake130","wake170","wake215","anti140","anti195"]
            let ok=VoiceRuntime.present && names.allSatisfy{VoiceStore.size(VoiceRuntime.detector.appending(path:$0+".pcm"))>0} &&
              ["chewie.py","game_voice.py"].allSatisfy{fm.fileExists(atPath:VoiceRuntime.resources.appending(path:$0).path)}
            result=ok ? "Файлы на месте":"Переустанови GameDub"
          }
          Text(result).font(.callout)
        }
        Text("Готовые игровые реплики работают без VoxCPM2.").foregroundStyle(.secondary).font(.callout)
      }else{Text(voice.message)}
    }.controlSize(.regular)
      .confirmationDialog("Удалить VoxCPM2? Локальные голоса станут недоступны.",isPresented:$confirm){
        Button("Удалить модель",role:.destructive){model.chewie.unloadVoice();voice.remove()}
      } message:{Text(users.isEmpty ? "Пакеты сохранятся.":"Модель используют "+users+". Пакеты сохранятся.")}
  }
}
