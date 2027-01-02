import AVFoundation
import SwiftUI

@MainActor final class Model: ObservableObject {
  @Published var compact = false
  private var matcher: Matcher?
  var clips = [Clip]()
  var session: Session? { didSet { chewie.session = session } }
  @Published var inputs = [Endpoint]()
  @Published var outputs = [Endpoint]()
  static let xbox = UInt32.max
  @Published var source: UInt32 = Model.xbox
  @Published var consoles: [XboxConsole] = []
  @Published var selected = ""
  @Published var code = ""
  @Published var verificationURL = URL(string: "https://microsoft.com/devicelogin")!
  @Published var busy = false
  private var login: Task<Void, Never>?
  let chewie = Chewie()
  private var remote: Remote? { didSet { chewie.remote = remote } }
  private var home: XboxAccount.Home?
  var xboxMode: Bool { source == Self.xbox }
  @Published var liveGame = UserDefaults.standard.string(forKey: "liveXboxGame") ?? "" {
    didSet { UserDefaults.standard.set(liveGame,forKey:"liveXboxGame") }
  }
  var xboxHybrid: Bool { xboxMode && mode == .hybrid }
  var gameTitle: String {
    xboxHybrid ? String(liveGame.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
      : (current?.info.game ?? "")
  }
  func openMicrosoft() {
    if !NSWorkspace.shared.open(verificationURL) {
      status = "Скопируй ссылку и открой её в браузере"
    }
  }
  func copyLogin(_ value:String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(value,forType:.string)
  }
  func discover(startAfter: Bool = false) {
    guard !busy, !running else { return }
    busy = true
    home = nil
    status = "Вход в Microsoft…"
    login = Task {
      do {
        let token = try await XboxAccount.access { [weak self] code, url in
          guard let self, !Task.isCancelled else { return }
          self.verificationURL = url
          self.code = code
          self.status = "Введи код на странице Microsoft"
          self.openMicrosoft()
        }
        try Task.checkCancellation()
        code = ""
        status = "Ищу консоли Xbox…"
        let account = try await XboxAccount.home(token)
        let list = try await account.consoles()
        try Task.checkCancellation()
        home = account
        consoles = list
        let previous = UserDefaults.standard.string(forKey: "lastConsole") ?? ""
        let wanted = selected.isEmpty ? previous : selected
        let matched = list.first { $0.id == wanted }
        selected = matched?.id ?? list.first?.id ?? ""
        busy = false
        status =
          list.isEmpty
          ? "Консолей нет. Проверь удалённые функции Xbox." : "Выбери консоль и нажми «Запустить»"
        if startAfter, matched != nil, account.ticket.isFresh, account.microsoft.isFresh { start() }
      } catch {
        guard !Task.isCancelled else { return }
        code = ""
        busy = false
        status = remoteError(error)
      }
    }
  }
  func logout() {
    stop("Аккаунт Xbox отключён")
    consoles = []
    selected = ""
    home = nil
    UserDefaults.standard.removeObject(forKey: "lastConsole")
    do { try XboxAccount.clear() } catch { status = remoteError(error) }
  }
  @Published var output: UInt32 = 0
  enum Mode:String { case clips, hybrid, openAI }
  @Published var timbreOnly = UserDefaults.standard.object(forKey:"live.timbre") as? Bool ?? true {
    didSet { UserDefaults.standard.set(timbreOnly,forKey:"live.timbre") }
  }
  @Published var mode = Mode(rawValue:UserDefaults.standard.string(forKey:"live.mode") ?? "") ?? .clips {
    didSet { UserDefaults.standard.set(mode.rawValue,forKey:"live.mode") }
  }
  var ai: Bool { mode != .clips }
  private let base = Bundle.main.bundleURL.deletingLastPathComponent()
  @Published private(set) var library: [GamePack] = []
  @Published private(set) var current: GamePack?
  @Published var loading = false
  @Published var transfer: Task<GamePack, Error>?
  var pendingPack: URL?
  @Published var noisy = false {
    didSet { if let current { UserDefaults.standard.set(noisy,forKey:"demo.noise."+current.id) } }
  }
  @Published var clipIndex = 0 {
    didSet {
      if let current, let clip {
        UserDefaults.standard.set([clip.bank,clip.id],forKey:"demo.clip."+current.id)
      }
    }
  }
  @Published var demoIDs = [Int]()
  private var tracks: DialoguePack?
  var games: [String] { Array(Set(library.map { $0.info.game })).sorted() }
  func featured(_ game:String) -> GamePack? {
    let choices = library.filter { $0.info.game == game }
    return choices.first { $0.cover != nil } ?? choices.first { $0.icon != nil } ?? choices.first
  }
  var editions: [GamePack] { library.filter { $0.info.game == current?.info.game } }
  var clip: Clip? { clips.indices.contains(clipIndex) ? clips[clipIndex] : nil }
  var sample: URL? {
    guard let current, let clip else { return nil }
    return try? current.audio(clip,"tests")
  }
  func copyPrompt() {
    guard let url = Bundle.main.url(forResource:"Prepare",withExtension:"md"),
          let text = try? String(contentsOf:url,encoding:.utf8) else {
      status = "Не найден текст задания"; return
    }
    NSPasteboard.general.clearContents()
    status = NSPasteboard.general.setString(text,forType:.string) ? "Промпт скопирован" : "Не удалось скопировать промпт"
  }
  func addPack() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.prompt = "Подключить"
    panel.message = "Выбери папку с manifest.json. GameDub запомнит её расположение."
    guard panel.runModal() == .OK, let url = panel.url else { return }
    do { select(try GamePack(url)) }
    catch { status = "Пакет не подключён · " + error.localizedDescription }
  }
  func select(_ pack: GamePack) {
    guard !loading, !running, !busy else { return }
    loading = true
    status = "Проверяю пакет · " + pack.info.game
    DispatchQueue.global(qos:.userInitiated).async {
      let result = Result { try pack.load(playbackHome: Bundle.main.bundleURL.deletingLastPathComponent()) }
      DispatchQueue.main.async { [self] in
        loading = false
        switch result {
        case .failure(let error):
          status = "Пакет не подключён · " + error.localizedDescription
          if current == nil && library.first?.id == pack.id {
            library.removeFirst()
            if let next = library.first { select(next) }
          }
        case .success(let data):
          if let n = library.firstIndex(where: { $0.id == pack.id }) { library[n] = pack }
          else { library.append(pack) }
          current = pack
          clips = data.clips
          matcher = data.matcher
          tracks = data.tracks
          if pack.info.format == 2 {
            let names = (try? FileManager.default.contentsOfDirectory(atPath:pack.folder.appendingPathComponent("source/Voice").path)) ?? []
            demoIDs = names.filter { $0.hasSuffix(".wav") }.compactMap { Int($0.dropLast(4)) }.filter { data.clips.indices.contains($0) }.sorted()
          } else {
            demoIDs = Array(clips.indices)
          }
          let saved = UserDefaults.standard.stringArray(forKey:"demo.clip."+pack.id)
          let restored = saved.flatMap { pair in demoIDs.first { [clips[$0].bank,clips[$0].id] == pair } }
          clipIndex = restored ?? (pack.info.format == 2 ? demoIDs.first :
            clips.firstIndex { (try? pack.audio($0,"tests")) != nil }) ?? 0
          noisy = UserDefaults.standard.bool(forKey:"demo.noise."+pack.id)
          diagnostics = ""
          line = ""
          ready = true
          status = "Готово к запуску"
          UserDefaults.standard.set(library.map { $0.id },forKey:"gameDubFolders")
          UserDefaults.standard.set(pack.id,forKey:"gameDubLast")
        }
      }
    }
  }
  private static func level(_ key:String,_ initial:Float) -> Float {
    guard let n = UserDefaults.standard.object(forKey:key) as? NSNumber else { return initial }
    return max(0,min(n.floatValue,1))
  }
  @Published var original = Model.level("mix.game",0.75) {
    didSet { session?.originalLevel = original; UserDefaults.standard.set(original,forKey:"mix.game") }
  }
  @Published var voice = Model.level("mix.voice",1) {
    didSet { session?.voiceLevel = voice; UserDefaults.standard.set(voice,forKey:"mix.voice") }
  }
  @Published var assistLevel = min(2,max(0,UserDefaults.standard.object(forKey:"mix.assist") as? Float ?? 1)) {
    didSet {
      chewie.gain = assistLevel
      UserDefaults.standard.set(assistLevel,forKey:"mix.assist")
    }
  }
  @Published var duck = Model.level("mix.duck",0.20) {
    didSet { session?.duckLevel = duck; UserDefaults.standard.set(duck,forKey:"mix.duck") }
  }
  @Published var status = "Загрузка базы…"
  @Published var recorded = false
  @Published var diagnostics = ""
  @Published var line = ""
  @Published var playing = false
  @Published var running = false
  @Published var ready = false
  @Published var meter: Float = 0
  @Published var dubMeter: Float = 0
  @Published var elapsed = 0
  private var timer: Timer?
  private var outputCheck: AVAudioEngine?
  private var deviceListener: AudioObjectPropertyListenerBlock?
  nonisolated private static var deviceAddress: AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
  }
  deinit {
    if let deviceListener {
      var address = Self.deviceAddress
      AudioObjectRemovePropertyListenerBlock(1, &address, .main, deviceListener)
    }
  }
  init() {
    chewie.gain = assistLevel
    refresh()
    restoreSource()
    var address = Self.deviceAddress
    let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
      DispatchQueue.main.async { self?.refreshOutputs() }
    }
    if AudioObjectAddPropertyListenerBlock(1, &address, .main, listener) == noErr {
      deviceListener = listener
    }
    let defaults = UserDefaults.standard
    let dirs = (try? FileManager.default.contentsOfDirectory(at:base.appendingPathComponent("Packs"), includingPropertiesForKeys:nil, options:.skipsHiddenFiles)) ?? []
    let stored = (defaults.stringArray(forKey:"gameDubFolders") ?? []).map { URL(fileURLWithPath:$0,isDirectory:true) }
    for folder in dirs.sorted(by:{ $0.path > $1.path }) + stored {
      if let pack = try? GamePack(folder), !library.contains(where: { $0.id == pack.id }) { library.append(pack) }
    }
    if let first = library.first(where:{ $0.id == defaults.string(forKey:"gameDubLast") }) ?? library.first {
      if let index = library.firstIndex(where:{ $0.id == first.id }) { library.swapAt(0,index) }
      select(first)
    } else { status = "Добавь папку с пакетом озвучки" }
  }
  private func applicationID(_ device:Endpoint) -> String? {
    NSRunningApplication(processIdentifier:device.pid)?.bundleIdentifier
  }
  func chooseSource(_ id:UInt32) {
    source = id
    let app = inputs.first(where:{ $0.id == id }).flatMap(applicationID)
    UserDefaults.standard.set(id == Self.xbox ? "xbox" : app.map { "app."+$0 } ?? "local",forKey:"gameDub.source")
  }
  private func restoreSource() {
    guard let saved = UserDefaults.standard.string(forKey:"gameDub.source"), saved != "xbox" else { return }
    let matches = inputs.filter { applicationID($0).map { "app."+$0 == saved } == true }
    source = !ai && matches.count == 1 ? matches[0].id : 0
  }
  func refresh() {
    inputs = HAL.sources()
    refreshOutputs()
    if !xboxMode && !inputs.contains(where: { $0.id == source }) { source = 0 }
  }
  @Published var rooted = UserDefaults.standard.bool(forKey:"lgRootConfirmed") {
    didSet {
      UserDefaults.standard.set(rooted,forKey:"lgRootConfirmed")
      if !rooted && ARCOutput.handles(output) { output = 0 }
      refreshOutputs()
    }
  }
  func chooseOutput(_ id: UInt32) {
    output = id
    let uid = ARCOutput.handles(id) ? "lg.speech" : HAL.name(id,kAudioDevicePropertyDeviceUID)
    UserDefaults.standard.set(uid,forKey:"gameDub.outputUID")
  }
  private func refreshOutputs() {
    chewie.microphones = ChewieMic.devices()
    outputs = HAL.outputs()
    if rooted { outputs.append(Endpoint(id:ARCOutput.speechID,name:ARCOutput.speechName)) }
    guard !outputs.contains(where: { $0.id == output }) else { return }
    if output != 0 {
      if let session, !ARCOutput.handles(output) {
        session.suspendOutput()
        return
      }
      stop("Выход отключён. Выбери устройство и нажми «Запустить».")
      output = 0
      return
    }
    if let uid = UserDefaults.standard.string(forKey:"gameDub.outputUID"),
       let device = outputs.first(where:{ ARCOutput.handles($0.id) ? uid == "lg.speech" : HAL.name($0.id,kAudioDevicePropertyDeviceUID) == uid }) {
      output = device.id
      return
    }
    let preferred = HAL.value(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0)) ?? 0
    if outputs.contains(where: { $0.id == preferred }) { output = preferred }
  }
  func checkOutput() {
    guard !running, !busy, outputCheck == nil,
      let name = outputs.first(where: { $0.id == output })?.name else { return }
    let engine = AVAudioEngine(), player = AVAudioPlayerNode()
    do {
      try HAL.selectOutput(output, on: engine)
      let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
      let frames = 19200
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))!
      buffer.frameLength = buffer.frameCapacity
      for i in 0..<frames {
        let envelope = Double(min(i, frames-1-i, 960)) / 960
        let value = Float(0.08 * envelope * sin(2 * Double.pi * 520 * Double(i) / 48000))
        for channel in 0..<2 { buffer.floatChannelData![channel][i] = value }
      }
      engine.attach(player)
      engine.connect(player, to: engine.mainMixerNode, format: format)
      try engine.start()
      outputCheck = engine
      busy = true
      status = "Проверяю выход · " + name
      player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self, weak engine] _ in
        DispatchQueue.main.async {
          guard let self, let engine, self.outputCheck === engine else { return }
          self.stop("Проверочный сигнал завершён · " + name)
        }
      }
      player.play()
      DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self, weak engine] in
        guard let self, let engine, self.outputCheck === engine else { return }
        self.stop("Нет подтверждения воспроизведения · " + name)
      }
    } catch { status = error.localizedDescription }
  }
  func start() {
    guard ready, !loading, let current, let matcher, !running, !busy else { return }
    if ARCOutput.handles(output) && (!rooted || output != ARCOutput.speechID || !TVLink.validTarget) {
      status = "Проверь адрес и подтверждение root в настройках выхода"; return
    }
    guard !ai || xboxMode || source == 0 else { status = "Выбери Xbox или локальную запись"; return }
    if xboxMode
      && (home?.ticket.isFresh != true || home?.microsoft.isFresh != true || selected.isEmpty)
    {
      discover(startAfter: true)
      return
    }
    let endpoint = inputs.first(where: { $0.id == source })
    guard xboxMode || source == 0 || endpoint != nil else {
      status = "Обнови список источников"
      return
    }
    var localAudio: URL?
    if source == 0 {
      guard let clip, let url = try? current.audio(clip,noisy && sample != nil ? "tests" : "source") else {
        status = "В пакете нет исходной записи для теста"; return
      }
      localAudio = url
    }
    let s = Session(current.folder, clips, matcher)
    if !ai { s.dialoguePack = tracks }
    session = s
    s.onHit = { [weak self] id, speaking in
      self?.line = id
      self?.playing = self?.session?.speaking ?? speaking
    }
    s.onEnd = { [weak self] text in self?.stop(text) }
    s.restored = { [weak self, weak s] id in
      guard let self, let s, self.session === s else { return }
      self.output = id
      self.refreshOutputs()
    }
    s.originalLevel = original
    s.duckLevel = duck
    do {
      try s.start(
        source: endpoint, test: clipIndex, output: output,
        remoteFormat: xboxMode ? GameAudioDevice.format : nil,
        translationKey: (mode == .openAI || mode == .hybrid) ? try TranslationKey.read() : nil, testURL: localAudio,
        localHome: mode == .hybrid ? Bundle.main.bundleURL.deletingLastPathComponent() : nil, liveAI: mode == .hybrid,
        timbreOnly: timbreOnly, game: gameTitle)
      s.voiceLevel = voice
      (ai ? s.voice as AVAudioNode : s.dialogueBus as AVAudioNode).installTap(onBus:0,bufferSize:1024,format:nil) { [weak self,weak s] buffer,_ in
        guard let x = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        var peak:Float = 0
        for i in stride(from:0,to:Int(buffer.frameLength),by:4) { peak = max(peak,abs(x[i])) }
        let value = min(1,peak*1.8)
        DispatchQueue.main.async { [weak self,weak s] in
          guard let self, let s, self.session === s else { return }
          self.dubMeter = max(value,self.dubMeter * 0.72)
        }
      }
      running = true
      recorded = false
      diagnostics = ""
      elapsed = 0
      line = ""
      status = source == 0 ? "Локальный тест" : "Слушаю выбранный процесс"
      if xboxMode, let home {
        UserDefaults.standard.set(selected, forKey: "lastConsole")
        status = "Подключаюсь к Xbox…"
        let connection = Remote(s, status: { [weak self] in self?.status = $0 }, end: s.onEnd)
        remote = connection
        connection.start(selected, home: home)
      }
      timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let s = self.session else { return }
          self.elapsed = Int(ProcessInfo.processInfo.systemUptime - s.startTime)
          self.diagnostics = [s.arcStatus, s.diagnostics].compactMap { $0 }.joined(separator: "\n")
          if let text = s.translatedText { self.line = text; self.playing = s.speaking }
          self.meter = min(1, s.level * 3)
        }
      }
    } catch { stop(error.localizedDescription) }
  }
  func stop(_ reason: String) {
    chewie.stop()
    outputCheck?.stop()
    outputCheck = nil
    login?.cancel()
    login = nil
    code = ""
    busy = false
    remote?.stop()
    remote = nil
    timer?.invalidate()
    if running, let s = session { (ai ? s.voice as AVAudioNode : s.dialogueBus as AVAudioNode).removeTap(onBus:0) }
    dubMeter = 0
    session?.stop()
    if let session {
      diagnostics = session.diagnostics
      if let text = session.translatedText { line = text }
    }
    session = nil
    playing = false
    running = false
    meter = 0
    status = reason
  }
}
struct Panel: View {
  @Environment(\.openWindow) private var openWindow
  @ObservedObject var model: Model
  @ObservedObject var updates: Updates
  @State private var showStats=false
  @State private var setupTV=false
  @AppStorage("lgVerifiedAddress") private var lastTV=""
  @State private var browsing = false
  @State private var search = ""

  private var aiOptions: some View {
    VStack(alignment: .leading, spacing: 7) {
      Button("Настроить OpenAI") { tab=4 }
      Text(model.mode == .hybrid ? "В OpenAI уходят название игры, текст, до 8 пар реплик, события, герои и термины. Аудио остаётся на Mac. Оплата по токенам. Stop очищает контекст." : "Start отправит звук выбранного источника в OpenAI · $0,034/мин, включая паузы")
        .font(.caption).foregroundStyle(.secondary)
    }
  }
  private var catalog: some View {
    VStack {
      TextField("Поиск по банку или названию", text: $search)
      List(model.demoIDs.filter { index in
        let clip = model.clips[index]
        return search.isEmpty || (clip.bank + " " + clip.id).localizedCaseInsensitiveContains(search)
      }, id: \.self) { index in
        Button {
          model.clipIndex = index
          browsing = false
        } label: {
          Text(model.clips[index].bank + " · " + model.clips[index].id)
        }.buttonStyle(.plain)
      }
    }.padding().frame(width: 460, height: 340)
  }
  private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
  let gold = Color(red: 0.96, green: 0.78, blue: 0.49)
  func volume(_ label: String, _ value: Binding<Float>) -> some View {
    HStack {
      Text(label).frame(width: 165, alignment: .leading)
      Slider(value: value, in: 0...1).accessibilityLabel(label)
      Text("\(Int((value.wrappedValue*100).rounded()))%").monospacedDigit().frame(
        width: 48, alignment: .trailing)
    }
  }
  var controls: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing:6) {
        ForEach(0..<6) { i in
          Button { tab = i } label: {
            Label(["Игры","Источник","Выход","Чуви","OpenAI","Модели"][i],systemImage:["square.grid.2x2","gamecontroller","hifispeaker","sparkles","key","cube.box"][i])
              .font(.system(size:14,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.92).frame(maxWidth:.infinity,minHeight:44)
              .foregroundStyle(tab == i ? ink : porcelain)
              .background(tab == i ? amber : Color.white.opacity(0.07),in:RoundedRectangle(cornerRadius:12))
          }.buttonStyle(.plain)
        }
      }
      Group {
        switch tab {
        case 0: gamesPage
        case 1: sourcePage
        case 2: outputPage
        case 5: ModelPanel(model:model)
        case 4: AccountPanel(plan:model.chewie.plan)
        default: ChewieSettings(ai:model.chewie,running:model.running)
        }
      }.controlSize(.large).font(.system(size:15)).padding(18).frame(maxWidth:.infinity,alignment:.leading)
        .background(.white.opacity(0.055),in:RoundedRectangle(cornerRadius:18))
      if (tab == 1 || tab == 2) && !model.status.hasPrefix("Готово") { Text(model.status).lineLimit(2).foregroundStyle(.secondary) }
    }.padding(20).frame(width:674)
  }
  @State private var tab = 0
  @State private var filter = ""
  private func show(_ index:Int) { tab = index; settings = true }
  private var gamesPage: some View {
    VStack(alignment:.leading,spacing:14) {
      if model.mode == .clips {
      HStack {
        TextField("Искать среди игр",text:$filter)
        Link("Каталог озвучек ↗",destination:URL(string:"https://github.com/shurshun/GameDub/blob/main/Catalog.md")!)
      }
      ScrollView {
        LazyVGrid(columns:[GridItem(.adaptive(minimum:98))],spacing:12) {
          ForEach(model.games.filter { filter.isEmpty || $0.localizedCaseInsensitiveContains(filter) },id:\.self) { game in
            if let pack = model.featured(game) {
              Button { model.select(pack) } label: {
                VStack {
                  Cover(pack:pack,width:76).padding(3).overlay(RoundedRectangle(cornerRadius:12).stroke(model.current?.info.game == game ? amber : .clear,lineWidth:2))
                  Text(game).font(.headline).lineLimit(1)
                }
              }.buttonStyle(.plain).help(game)
            }
          }
        }.padding(4)
      }.frame(height:155)
      }
        if model.xboxHybrid {
          TextField("Название игры для перевода (необязательно)", text: $model.liveGame)
            .accessibilityLabel("Игра для Live").help("Название игры для контекста перевода")
        } else {
          HStack {
            if let current = model.current {
              if let icon = current.icon {
                Image(decorative:icon,scale:1).resizable().frame(width:26,height:26)
                  .clipShape(RoundedRectangle(cornerRadius:5))
              }
              Picker("Игра",selection:Binding(get:{ current.info.game },set:{ game in
                if let pack = model.featured(game) { model.select(pack) }
              })) {
                ForEach(model.games,id: \.self) { Text($0).tag($0) }
              }
            } else { Text("Библиотека пакетов").foregroundStyle(.secondary); Spacer() }
            Menu("Пакеты") {
              Button("Установить пакет…") { model.choosePackage() }
              Button("Экспортировать пакет…") { model.exportPackage() }.disabled(model.current == nil)
              Button("Добавить папку…") { model.addPack() }
            }.fixedSize().help("Установить, подключить или экспортировать пакет озвучки")
            Menu("Промпт") {
              Button("Скопировать промпт") { model.copyPrompt() }
              Link("Открыть на GitHub",destination:URL(string:"https://github.com/shurshun/GameDub/blob/main/Prepare.md")!)
            }.fixedSize().help("Инструкция для создания совместимого пакета")
          }
          if let current = model.current {
            HStack {
              Picker("Пакет",selection:Binding(get:{current.id},set:{ id in
                if let p = model.library.first(where:{ $0.id == id }) { model.select(p) }
              })) {
                ForEach(model.editions) { pack in Text(pack.title).tag(pack.id) }
              }
              Button { NSWorkspace.shared.open(current.folder) } label: { Image(systemName:"folder") }
                .help("Открыть в Finder")
              Button { model.select(current) } label: { Image(systemName:"arrow.clockwise") }
                .help("Проверить и перечитать пакет")
            }
          }
        }
        Divider()
        Picker("Режим", selection: $model.mode) {
          Text("Готовые записи").tag(Model.Mode.clips)
          Text("Live · Гибрид").tag(Model.Mode.hybrid)
          Text("OpenAI · аудио").tag(Model.Mode.openAI)
        }.pickerStyle(.segmented)
        Text(model.mode == .clips ? "Сопоставляет звук игры с готовыми репликами пакета. Работает без облачного перевода." : model.mode == .hybrid ? "Mac распознаёт и озвучивает речь. OpenAI переводит текст с учётом контекста." : "Передаёт звук игры в OpenAI для потокового перевода. Требуется отдельный API-ключ.")
          .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        if model.mode == .openAI || model.mode == .hybrid { aiOptions }

        if model.mode == .hybrid {
          Toggle("Только тембр", isOn: $model.timbreOnly)
            .help("Использовать тембр персонажа без копирования английской интонации. Выключи для режима 0.8.")
        }
    }.disabled(locked)
  }
  private var sourcePage: some View {
    VStack(alignment:.leading,spacing:14) {
      VStack(alignment:.leading,spacing:12) {
        HStack {
          Picker("Источник", selection: Binding(get:{ model.source },set:{ model.chooseSource($0) })) {
            Text("Xbox Remote Play").tag(Model.xbox)
            Text("Локальный тест · записи пакета").tag(UInt32(0))
            if !model.ai { ForEach(model.inputs) { e in Text(e.name).tag(e.id) } }
          }.help("Выбрать Xbox, запись или приложение")
          Button {
            model.refresh()
          } label: {
            Image(systemName: "arrow.clockwise")
          }.help("Обновить источники и выходы")
        }
        .disabled(model.busy || !model.ready)
        .onChange(of: model.source) { _, id in
          if id == 0 { model.status = "Локальный тест · выбери запись и нажми «Запустить»" }
          else if model.ready { model.status = "Источник выбран · нажми «Запустить»" }
        }
        if model.xboxMode {
          HStack {
            Button(model.consoles.isEmpty ? "Войти и найти Xbox" : "Найти Xbox") {
              model.discover()
            }.help("Найти доступные консоли Microsoft")
            if !model.consoles.isEmpty {
              Picker("Консоль", selection: Binding(get:{ model.selected },set:{
                model.selected = $0
                UserDefaults.standard.set($0,forKey:"lastConsole")
              })) {
                ForEach(model.consoles) { c in Text(c.name).tag(c.id) }
              }.labelsHidden().help("Выбрать консоль для Remote Play")
            }
            Spacer()
            Button("Выйти") { model.logout() }.help("Отключить аккаунт Xbox на этом Mac")
          }.disabled(model.busy)
          if model.code.isEmpty {
            Text("Звук с консоли · изображение и геймпад остаются на Xbox").font(.caption)
              .foregroundStyle(.secondary)
          }
        } else if model.source == 0 {
          HStack {
            Button(model.clip?.id ?? "Выбрать запись") {
              search = ""
              browsing = true
            }.lineLimit(1).popover(isPresented:$browsing) { catalog }.help("Выбрать реплику для локальной проверки")
            if model.sample != nil { Toggle("С шумом",isOn:$model.noisy) }
          }
        } else {
          Text("Весь звук выбранного процесса, включая его вкладки.").font(.caption)
            .foregroundStyle(.secondary)
        }
      }.disabled(locked)
      if !model.code.isEmpty {
        VStack(alignment:.leading) {
          HStack {
            Text(model.code).monospaced().bold().textSelection(.enabled)
            Button("Открыть Microsoft") { model.openMicrosoft() }.help("Открыть страницу входа в браузере")
            Button("Копировать код") { model.copyLogin(model.code) }.help("Скопировать код входа Microsoft")
            Button("Копировать ссылку") { model.copyLogin(model.verificationURL.absoluteString) }.help("Скопировать адрес страницы входа")
          }
          Text(model.verificationURL.absoluteString).font(.caption).textSelection(.enabled)
        }
      }
    }
  }
  private var outputPage: some View {
    VStack(alignment:.leading,spacing:14) {
      Group {
        HStack {
          Picker("Выход", selection: Binding(get:{ model.output },set:{ model.chooseOutput($0) })) {
            if model.output == 0 { Text("Выбери выход").tag(UInt32(0)) }
            ForEach(model.outputs) { e in Text(e.name).tag(e.id) }
          }.help("Куда выводить звук GameDub")
          if model.output != 0 && !ARCOutput.handles(model.output) {
            Button("Проверить звук") { model.checkOutput() }.help("Воспроизвести тестовый звук на выбранном устройстве")
          }
        }
      }.disabled(locked)
      HStack {
        VStack(alignment:.leading) {
          Text("LG webOS · только озвучка").bold()
          Text(model.rooted && !lastTV.isEmpty ? "Последняя проверка · "+lastTV : "Нужен LG с root и webOS Brew").font(.caption)
          Text("Оригинал остаётся на HDMI").font(.caption).foregroundStyle(.secondary)
        }
        Spacer()
        Button("Настроить LG…"){setupTV=true}.disabled(locked)
          .help("Проверить соединение, установить приёмник и послушать тест")
      }.sheet(isPresented:$setupTV){TVSetup(model:model)}
      Divider()
      VStack(spacing: 9) {
        if model.output != ARCOutput.speechID { volume("Игра", $model.original) }
        volume("Озвучка", $model.voice)
        if model.output != ARCOutput.speechID { volume("Игра во время реплик", $model.duck) }
      }
    }
  }
  private var diagnostics: some View {
    VStack(alignment:.leading) {
      if updates.pending { Text("Обновление установится после Stop.").font(.caption) }
      VStack(alignment: .leading, spacing: 10) {
        HStack {
          Circle().fill(model.playing ? gold : model.running ? .mint : .gray).frame(
            width: 8, height: 8)
          Text(model.status).lineLimit(3).fixedSize(horizontal: false, vertical: true)
          Spacer()
          Text(String(format: "%02d:%02d", model.elapsed / 60, model.elapsed % 60))
            .monospacedDigit()
        }
        if let job = model.transfer {
          Button("Отменить перенос") { job.cancel() }
        }
        ProgressView(value: model.meter).tint(.mint)
        if !model.diagnostics.isEmpty {
          Text(model.diagnostics).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        if model.xboxMode && model.running && !model.ai {
          Button("Записать вход Xbox на Mac · до 90 с") { model.recorded = true; model.session?.recordXbox() }
            .disabled(model.recorded).help("Сохранить локально до 90 секунд только игрового звука Xbox")
        }
        Text(
          model.ai ? (model.line.isEmpty ? "Текст перевода" : String(model.line.suffix(160))) : model.line.isEmpty
            ? "Входной сигнал" : (model.playing ? "Звучит · " : "Последняя · ") + model.line
        )
        .lineLimit(3).font(.system(.caption, design: .monospaced)).foregroundStyle(
          model.playing ? gold : .secondary)
      }.padding(14).background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
      if model.running || model.busy {
        Button("Стоп") { model.stop("Остановлено") }.help("Завершить сеанс и выключить микрофон")
      }
    }
  }
  @State private var settings = false
  @State private var credits = false
  @State private var mixer = false
  private var locked: Bool { model.loading || model.busy || model.running || model.transfer != nil }
  private var mini: Bool { model.running && model.compact }
  private var sourceName: String {
    if model.xboxMode { return model.consoles.first { $0.id == model.selected }?.name ?? "Xbox Remote Play" }
    return model.inputs.first { $0.id == model.source }?.name ?? "Локальный тест"
  }
  private var destination: String {
    if model.output == ARCOutput.speechID { return "Телевизор LG" }
    return model.outputs.first { $0.id == model.output }?.name ?? "Выбери выход"
  }
  private var titleBar: some View {
    ZStack {
      HStack {
        Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:28,height:28)
        Text("GameDub").font(.headline)
        Text(version).foregroundStyle(.secondary)
      }
      HStack(spacing:14) {
        Spacer()
        if model.running {
          Button { model.compact.toggle() } label: {
            Image(systemName:mini ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left")
          }.help(mini ? "Витрина" : "Мини-плеер")
        }
        if mini { Button { settings = true } label: { Image(systemName:"gearshape").font(.title3) }
          .accessibilityLabel("Настройки").keyboardShortcut(",",modifiers:.command).help("Открыть настройки GameDub · ⌘,") }
      }.menuStyle(.borderlessButton).fixedSize(horizontal:false,vertical:true).buttonStyle(.plain)
    }.padding(.horizontal,20).frame(height:52)
  }

  private var transport: some View {
    HStack(spacing:14) {
      if model.running || model.busy {
        Button { model.stop("Остановлено") } label: { Label("Стоп",systemImage:"stop.fill").actionStyle() }.help("Остановить озвучку, отключить Xbox и выключить микрофон")
      } else {
        Button { model.start() } label: { Label("Запустить озвучку",systemImage:"play.fill").actionStyle() }
          .disabled(locked || !model.ready || model.output == 0).help("Начать прослушивание источника и воспроизведение озвучки")
      }
      if !model.ai && model.current != nil {
        Button { credits = true } label: {
          Label("Об озвучке",systemImage:"info.circle").font(.headline)
            .padding(.horizontal,18).frame(height:46).background(.white.opacity(0.12),in:RoundedRectangle(cornerRadius:13))
        }.help("Открыть карточку авторов, источники и справочники игры")
      }
    }.buttonStyle(.plain)
  }

  private var hero: some View {
    ZStack(alignment:.leading) {
      if let banner = model.current?.banner, !model.ai {
        Image(decorative:banner,scale:1).resizable().scaledToFill()
          .frame(width:690,height:393,alignment:.trailing).clipped()
      }
      LinearGradient(colors:[ink,ink.opacity(0.83),ink.opacity(0.06)],startPoint:.leading,endPoint:.trailing)
      LinearGradient(colors:[.clear,ink],startPoint:.center,endPoint:.bottom)
      VStack(alignment:.leading,spacing:17) {
        Picker("Режим",selection:$model.mode) {
          Text("Готовые записи").tag(Model.Mode.clips)
          Text("Live · Гибрид").tag(Model.Mode.hybrid)
          Text("OpenAI · аудио").tag(Model.Mode.openAI)
        }.labelsHidden().frame(width:180,alignment:.leading).disabled(locked).help("Выбрать готовый пакет или перевод во время игры")
        Text(model.gameTitle.isEmpty ? (model.ai ? "Live" : "Добавь озвучку") : model.gameTitle)
          .font(.system(size:44,weight:.bold)).lineLimit(1).minimumScaleFactor(0.55)
        if let pack = model.current, !model.ai {
          Menu {
            ForEach(model.editions) { item in Button(item.info.edition) { model.select(item) } }
          } label: {
            Text(pack.info.edition).lineLimit(1)
          }.menuStyle(.borderlessButton).tint(ink).frame(width:300)
            .padding(.horizontal,14).frame(height:36).background(porcelain,in:RoundedRectangle(cornerRadius:10)).disabled(locked).help("Сменить издание озвучки")
          HStack {
            if let url = pack.info.project {
              Link(pack.info.author ?? "Источник",destination:url).help(url.absoluteString)
            } else { Text(pack.info.author ?? "Автор не указан") }
            Text("·  \(pack.countLabel)")
          }.font(.title3)
        } else if model.ai {
          Button("Настройки перевода…") { show(0) }
        } else {
          Button("Установить пакет…") { model.choosePackage() }.disabled(locked)
        }
        transport
        HStack {
          Circle().fill(model.running ? Color.mint : amber).frame(width:7,height:7)
          Text(model.status).lineLimit(2).textSelection(.enabled)
          if let transfer = model.transfer { Button("Отменить") { transfer.cancel() } }
        }.foregroundStyle(.secondary)
      }.frame(width:620,alignment:.leading).padding(.leading,38)
    }.frame(width:690,height:393).clipped()
  }
  private var mixButton: some View {
    Button { mixer.toggle() } label: {
      Image(systemName:"slider.horizontal.3").font(.title2).frame(width:48,height:48)
        .background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:11))
    }.buttonStyle(.plain).accessibilityLabel("Микшер").help("Показать или скрыть громкость игры, дубляжа и Game Assist")
      .popover(isPresented:Binding(get:{ mixer && !mini },set:{ mixer = $0 })) { Mixer(model:model) }
  }
  private var shelf: some View {
    HStack(spacing:18) {
      ScrollView(.horizontal,showsIndicators:false) {
        LazyHStack(spacing:16) {
          ForEach(model.games,id:\.self) { game in
            if let pack = model.featured(game) {
              Button { model.select(pack) } label: {
                Cover(pack:pack,width:119).padding(3)
                  .overlay(RoundedRectangle(cornerRadius:12).stroke(model.current?.info.game == game ? amber : .clear,lineWidth:2))
              }.help(game)
            }
          }
          Button { model.choosePackage() } label: {
            Image(systemName:"plus").font(.title).frame(width:119,height:178)
              .overlay(RoundedRectangle(cornerRadius:10).stroke(.secondary,style:StrokeStyle(dash:[5])))
          }.accessibilityLabel("Установить пакет").help("Установить пакет озвучки с диска")
        }.padding(3)
      }.buttonStyle(.plain).disabled(locked || model.xboxHybrid)
      Button { show(0) } label: {
        VStack(spacing:14) {
          Image(systemName:"square.grid.2x2").font(.largeTitle)
          Text("Все игры").font(.title3.bold())
        }.frame(width:115,height:178).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:16))
      }.buttonStyle(.plain).help("Открыть библиотеку и управление пакетами")
    }.padding(.horizontal,24).frame(width:690,height:210)
  }
  private func device(_ name:String,_ label:String,_ symbol:String,_ index:Int) -> some View {
    Button { show(index) } label: {
      HStack(spacing:15) {
        Image(systemName:symbol).font(.system(size:39)).symbolRenderingMode(.hierarchical).frame(width:60)
        VStack(alignment:.leading,spacing:7) {
          Text(label).foregroundStyle(.secondary)
          Text(name).font(.system(size:17,weight:.semibold)).lineLimit(2)
        }
        Spacer(minLength:0)
        Image(systemName:"chevron.right").foregroundStyle(.secondary)
      }.padding(14).frame(height:104).background(.white.opacity(0.075),in:RoundedRectangle(cornerRadius:16))
        .overlay(RoundedRectangle(cornerRadius:16).stroke(.white.opacity(0.13)))
    }.buttonStyle(.plain).help(index == 1 ? "Выбрать Xbox, локальную запись или приложение" : "Настроить наушники, динамики или телевизор")
  }
  private func level(_ label:String,_ amount:Binding<Float>,limit:Float = 1) -> some View {
    VStack(spacing:4) {
      HStack { Text(label); Spacer(); Text("\(Int((amount.wrappedValue*100).rounded()))%").foregroundStyle(amber).monospacedDigit() }
      Slider(value:amount,in:0...limit).accessibilityLabel(label).controlSize(.large).help(mixHelp(label))
    }.font(.system(size:16,weight:.medium))
  }
  private var inspector: some View {
    VStack(alignment:.leading,spacing:10) {
      Text("Подключение").font(.system(size:26,weight:.bold)).padding(.bottom,4)
      device(sourceName,"Источник",model.xboxMode ? "gamecontroller.fill" : "waveform",1)
      device(destination,"Выход",ARCOutput.handles(model.output) ? "tv" : destination.lowercased().contains("airpods") ? "airpodspro" : "hifispeaker.2.fill",2)
      Text("Баланс").font(.title.bold()).padding(.top,10)
      if model.output == ARCOutput.speechID { Text("Игра напрямую по HDMI").foregroundStyle(.secondary) }
      else { level("Игра",$model.original) }
      level("Озвучка",$model.voice)
      if model.output != ARCOutput.speechID { level("Игра во время реплик",$model.duck) }
      if model.running { level("Game Assist",$model.assistLevel,limit:2) }
      Spacer()
      Button { show(0) } label: {
        Label("Настройки",systemImage:"gearshape").font(.system(size:17,weight:.semibold))
          .frame(maxWidth:.infinity,minHeight:50).background(.white.opacity(0.09),in:RoundedRectangle(cornerRadius:13))
      }.buttonStyle(.plain).keyboardShortcut(",",modifiers:.command).help("Игры, источник, выход и Чуви · ⌘,")
    }.padding(20).frame(width:310,height:655).background(LinearGradient(colors:[Color(red:0.15,green:0.21,blue:0.25),ink],startPoint:.topLeading,endPoint:.bottomTrailing))
  }
  private var player: some View {
    VStack(spacing:14) {
      HStack(spacing:16) {
        if let pack = model.current, !model.ai {
          Button { credits = true } label: { Cover(pack:pack,width:70) }.buttonStyle(.plain).help("Открыть сведения об озвучке")
        }
        VStack(alignment:.leading,spacing:7) {
          Text(model.gameTitle.isEmpty ? "Live" : model.gameTitle).font(.title2.bold())
          if model.ai { Text(model.mode == .hybrid ? "Live · Гибрид" : "OpenAI · аудио") }
          else { Button(model.current?.info.author ?? "Об озвучке") { credits = true }.buttonStyle(.plain).foregroundStyle(amber).font(.system(size:14,weight:.medium)) }
          Text(sourceName + " → " + destination).foregroundStyle(.secondary).lineLimit(2)
          if model.output == ARCOutput.speechID { Text("Только реплики").font(.caption) }
        }.lineLimit(1)
        Spacer()
        Button { model.stop("Остановлено") } label: {
          Label("Стоп",systemImage:"stop.fill").actionStyle()
        }.buttonStyle(.plain).help("Остановить озвучку и выключить Чуви")
      }
      HStack {
        Text(String(format:"%02d:%02d",model.elapsed/60,model.elapsed%60)).monospacedDigit()
        LevelHistory(meter:model.meter,dub:model.dubMeter)
      }
      HStack {
        if mixer { Text("Баланс").font(.headline); Spacer() } else {
        Label("Озвучка",systemImage:"speaker.wave.2.fill")
        Slider(value:$model.voice,in:0...1).accessibilityLabel("Озвучка")
        Text("\(Int(model.voice*100))%").monospacedDigit()
        }
        mixButton
      }
      if mixer { Divider(); Mixer(model:model) }
    }.padding(.horizontal,15).padding(.vertical,10).frame(width:540)
  }
  private var display: some View {
    VStack(spacing:0) {
      if mini { titleBar; player } else {
        HStack(spacing:0) {
          VStack(spacing:0) { titleBar; hero; shelf }.frame(width:690)
          inspector
        }
      }
      if model.running {
        Divider()
        AssistPanel(ai:model.chewie)
        ChewieBar(ai:model.chewie,compact:mini)
      }
    }.frame(width:mini ? 540 : 1000).background(ink).preferredColorScheme(.dark).tint(amber)
      .task { VoiceManager.shared.start(); await Billing.shared.refreshLoop() }
      .overlay { ChewieEdge(ai:model.chewie) }
      .onChange(of:model.gameTitle,initial:true) { _,game in
        if model.chewie.game != game && model.chewie.visible { model.chewie.stop() }
        model.chewie.game = game
        model.chewie.selectPack(model.current)
        model.chewie.guideDomains = model.current?.info.game == game ? (model.current?.info.guideDomains ?? []) : []
      }
      .onChange(of:model.current?.id) { _,_ in
        model.chewie.selectPack(model.current)
        model.chewie.guideDomains = model.current?.info.game == model.gameTitle ? (model.current?.info.guideDomains ?? []) : []
      }
  }
  var body: some View {
    display
      .sheet(isPresented:$credits) { if let pack = model.current { Credits(pack:pack) } }
      .sheet(isPresented:$settings) {
        VStack {
          HStack {
            Text("Настройки").font(.title2.bold())
            Spacer()
            Button("Диагностика") { showStats = true }.popover(isPresented:$showStats) { diagnostics.padding().frame(width:450) }.help("Показать входной сигнал, совпадения и длительность сеанса")
            Button("Проверить обновления…") { settings = false; DispatchQueue.main.async { updates.check() } }.disabled(locked || !updates.canCheck).help("Проверить обновления GameDub через Sparkle")
            Button("Готово") { settings = false }.keyboardShortcut(.cancelAction).help("Закрыть настройки · Esc")
          }.padding([.top,.horizontal],18)
          controls.frame(width:680,height:550,alignment:.top)
        }.background(ink).preferredColorScheme(.dark)
      }
      .onChange(of:model.running) { _,running in
        mixer = false
        model.compact = running
        // Keep an open settings sheet stable while Xbox finishes connecting.
      }
      .onChange(of:model.compact) { _,_ in mixer = false }
      .onChange(of:model.code) { _,code in if !code.isEmpty { show(1) } }
      .onChange(of:model.mode) { _,mode in
        if mode != .clips && !model.xboxMode { model.source = 0 }
        model.status = model.ai ? "Настрой перевод перед запуском" : "Готово"
        model.line = ""
        model.diagnostics = ""
        if model.ai { show(0) }
      }
      .onAppear { Launcher.observeReopen(openWindow) }
      .onDisappear { model.stop("Остановлено") }
      .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification))
    { _ in model.stop("Остановлено") }
  }
}
struct GameDub: App {
  @StateObject private var model = Model()
  @StateObject private var updates = Updates()
  var body: some Scene {
    Window("GameDub", id: "main") {
      Panel(model: model, updates: updates)
        .onAppear { updates.start(model) }
        .onOpenURL { model.installPackage($0) }
        .onChange(of: model.loading) { _, loading in
          if !loading, let url = model.pendingPack {
            model.pendingPack = nil
            model.installPackage(url)
          }
        }
        .onChange(of: model.running || model.busy || model.transfer != nil) { _, active in
          if !active { updates.resumeIfIdle() }
        }
    }.windowStyle(.hiddenTitleBar).windowResizability(.contentSize)
      .commands {
        CommandGroup(after: .appInfo) {
          Button(model.running || model.busy ? "Обновления доступны после Stop" : "Проверить обновления…") { updates.check() }
            .disabled(!updates.canCheck || model.running || model.busy)
          Button("Скопировать путь к утилите gamedub") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/gamedub").path, forType: .string)
          }
        }
      }
    MenuBarExtra("GameDub",systemImage:"gamecontroller.fill") {
      GameMenu(model:model)
    }
  }
}

struct GameMenu: View {
  @ObservedObject var model: Model
  @Environment(\.openWindow) var openWindow
  var body: some View {
    Button("Показать GameDub") { show(false) }
    if model.running {
      Button("Мини-плеер") { show(true) }
      Button("Стоп") { model.stop("Остановлено") }
    }
    Divider()
    Button("Завершить GameDub") { NSApp.terminate(nil) }
  }
  func show(_ compact: Bool) {
    model.compact = compact
    openWindow(id:"main")
    NSApp.activate()
    NSApp.windows.first { $0.canBecomeMain }?.deminiaturize(nil)
  }
}
