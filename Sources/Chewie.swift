import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import ImageIO

@MainActor final class Chewie: ObservableObject {
  let plan = ChatPlan()
  @Published var count = 0
  private var pending = ""
  private var once = false
  private var cloud: Task<Void,Never>?
  private var recognition: Task<String,Error>?
  private var timer: Task<Void,Never>?
  @Published var visible = false
  @Published var ready = false
  @Published var listening = false
  @Published var mic = false
  @Published var busy = false
  @Published var status = "Локально на Mac"
  @Published var answer = ""
  @Published var question = ""
  @Published var still: Data?
  let audio = ChewieAudio()
  weak var session:Session? {
    didSet { if oldValue !== session { closeOutput() } }
  }
  @Published var starting = false
  @Published var power:Float = 0
  @Published var talking = false
  @Published var audition = ""
  var gain:Float = 1 { didSet { narrator.volume = min(1,gain) } }
  @Published private(set) var meterTicks = 0
  @Published private(set) var wakes = 0
  @Published private(set) var bestDistance = 1.0
  @Published private(set) var inputPeak:Float = 0
  @Published private(set) var micPeak:Float = 0
  @Published private(set) var endpointMS = 0
  @Published private(set) var checks = 0
  @Published var pendingConsent = false
  var hasQuestionFrame:Bool { held?.1 != nil }
  private var held: (Data,String?,String?)?
  private var monitor:Task<Void,Never>?
  private var lastMeter = 0.0
  private var lastPCM = 0.0
  private var retried = false
  private func releaseConsent() {
    recognition?.cancel()
    recognition = nil
    audio.finishQuestion()
    held = nil
    pendingConsent = false
  }
  func consent(_ permission:ChewieAudio.Permission) {
    guard let held else { return }
    cloud?.cancel()
    self.held = nil
    pendingConsent = false
    guard permission != .none else { reset("Вопрос не отправлен"); return }
    audio.permission = permission
    submit(held.0,held.1,held.2)
  }
  private var outputEngine: AVAudioEngine?
  private var outputDevice: UInt32?
  private var outputGeneration = 0
  private let outputPlayer = AVAudioPlayerNode()
  private func closeOutput() {
    outputGeneration += 1
    queued = 0
    outputPlayer.stop()
    outputEngine?.stop()
    outputEngine?.detach(outputPlayer)
    outputEngine = nil
    outputDevice = nil
  }
  private func prepareOutput() throws {
    // Only the LG transport requires a shared offline graph.
    if session?.arcAssistant != nil { return }
    let target = session?.outputID
    if outputDevice == target, outputEngine?.isRunning == true { return }
    closeOutput()
    let engine = AVAudioEngine()
    if let target { try HAL.selectOutput(target,on:engine) }
    engine.attach(outputPlayer)
    engine.connect(outputPlayer,to:engine.mainMixerNode,format:TranslationPCM.format)
    do { try engine.start() }
    catch { engine.detach(outputPlayer); throw error }
    outputDevice = target
    outputEngine = engine
  }
  private var queued = 0
  private var wav:Data?
  @Published var search = UserDefaults.standard.bool(forKey:"chewie.search") {
    didSet {
      UserDefaults.standard.set(search,forKey:"chewie.search")
      if !search { previous?.cancel(); previous = nil }
    }
  }
  var guideDomains = [String]()
  private var previous:Task<[String:Any]?,Never>?
  @Published var source:URL?
  private var sourceKey:String { "guideCache."+game }
  private func rememberFrame() {
    guard search, previous == nil,let screen = remote?.screen else { return }
    previous = Task.detached { screen.image(earlier:true) }
  }

  @Published var showCard = false
  private var memoryKey:String { "chewieHistory.v1."+game }
  func forget() { UserDefaults.standard.removeObject(forKey:memoryKey); UserDefaults.standard.removeObject(forKey:sourceKey); source = nil }

  @Published var training = false
  weak var remote: Remote? {
    didSet {
      objectWillChange.send()
      oldValue?.screen = nil
      if visible { remote?.screen = XboxScreen() }
      if remote != nil { still = nil; answer = ""; question = "" }
    }
  }
  private let speaker = GameSpeaker()
  func unloadVoice(){ speaker.stop();audition="" }
  @Published var game = "" {
    didSet {
      guard oldValue != game else { return }
      speaker.stop()
      audition = ""
    }
  }
  @Published private(set) var pack:GamePack?
  var roles:[GamePack.Narrator] { pack?.info.narrators ?? [] }
  private var preference:String { game+"|"+(pack?.info.edition ?? "") }
  func selectPack(_ next:GamePack?) {
    speaker.stop()
    pack=next?.info.game == game ? next : nil
    let store=UserDefaults.standard
    let mode=store.string(forKey:"assist.source."+preference) ?? store.string(forKey:"assist.source."+game) ?? "auto"
    sourceMode=mode
    let choice=store.string(forKey:"assist.role."+preference) ?? ""
    character=roles.first(where:{$0.id==choice})?.id ?? roles.first?.id ?? ""
    audition=""
  }
  @Published var sourceMode = "auto" {
    didSet {
      UserDefaults.standard.set(sourceMode,forKey:"assist.source."+preference)
      audition = ""
      if !localSpeech { speaker.stop() }
    }
  }
  @Published var character = "" {
    didSet { UserDefaults.standard.set(character,forKey:"assist.role."+preference); audition = "" }
  }
  var supportsVoices:Bool { pack?.info.requiresVoiceModel == true && speaker.installed }
  var localSpeech:Bool { sourceMode == "local" || (sourceMode == "auto" && !roles.isEmpty) }
  var roleName:String { roles.first(where:{$0.id==character})?.name ?? "Диктор" }

  private func narrate(_ text:String,play:(Data)throws->Void) async throws {
    if localSpeech {
      guard supportsVoices else { throw Failure("Нет голосов для этой игры на Mac") }
      guard let role=roles.first(where:{$0.id==character}),let pack else { throw Failure("Выбери диктора") }
      try await speaker.say(text,voice:role,folder:pack.folder,play:play)
    } else {
      try await audio.synthesize(text,play:play)
    }
  }
  private var worker: Process?
  private var input: FileHandle?
  private var capture: ChewieMic?
  @Published var microphones = ChewieMic.devices()
  @Published var microphone = UserDefaults.standard.string(forKey:"chewie.microphone") ?? "" {
    didSet { UserDefaults.standard.set(microphone,forKey:"chewie.microphone") }
  }
  var inputDevice: AVCaptureDevice? {
    microphone.isEmpty ? ChewieMic.preferred(microphones) : microphones.first { $0.uniqueID == microphone }
  }
  private let writer = DispatchQueue(label:"GameDub.assistant")
  private var narrator:AVAudioPlayerNode { session?.arcAssistant ?? outputPlayer }
  private var speechTask: Task<Void,Never>?
  private var token = UUID()
  private var micID = UUID()
  private var paused = false
  var active: Bool { busy || listening || training }

  func start() {
    guard !visible else { return }
    visible = true
    let home=VoiceRuntime.detector
    guard let script = Bundle.main.url(forResource:"chewie",withExtension:"py"),
          VoiceRuntime.present else {
      starting = false; status = "Проверь встроенный детектор в разделе «Модели»"; reveal()
      return
    }
    if remote?.screen == nil { remote?.screen = XboxScreen() }
    let p = Process(), incoming = Pipe(), outgoing = Pipe()
    p.executableURL = VoiceRuntime.interpreter
    p.arguments = ["-I","-B","-u",script.path]
    p.environment = ["HOME":NSHomeDirectory(),"PATH":"/usr/bin:/bin","HF_HUB_OFFLINE":"1",
                     "TOKENIZERS_PARALLELISM":"false","TMPDIR":NSTemporaryDirectory()]
    p.currentDirectoryURL = home
    p.standardInput = incoming
    p.standardOutput = outgoing
    p.standardError = FileHandle.nullDevice
    status = "Запускаю детектор…"
    let id = token
    do {
      try p.run()
      worker = p
      input = incoming.fileHandleForWriting
      // A quiet synthesizer must never block the detector's pipe.
      let reader = outgoing.fileHandleForReading
      DispatchQueue(label:"GameDub.detector.events",qos:.userInitiated).async { [weak self] in
        var buffer = Data()
        while true {
          let chunk = reader.availableData
          guard !chunk.isEmpty else { break }
          buffer.append(chunk)
          guard buffer.count <= 16*1024*1024 else { break }
          while let end = buffer.firstIndex(of:10) {
            let line = buffer[..<end]
            buffer.removeSubrange(...end)
            guard let event = try? JSONDecoder().decode([String:String].self,from:line) else { continue }
            DispatchQueue.main.async { [weak self] in
              guard let self, self.token == id else { return }
              self.receive(event)
            }
          }
        }
        DispatchQueue.main.async { [weak self] in
          guard let self, self.token == id else { return }
          self.stop()
          self.visible = true
          self.status = "Движок остановился. Проверь установку детектора."
        }
      }
    } catch { starting = false; status = "Не удалось запустить uv для Чуви"; reveal() }
  }

  func stop() {
    speaker.stop()
    releaseConsent()
    starting = false; talking = false; power = 0; audition = ""
    pending = ""; cloud?.cancel(); plan.cancel()
    previous?.cancel(); previous = nil; source = nil
    token = UUID()
    speechTask?.cancel()
    session?.arcAssistant?.stop()
    closeOutput()
    wav = nil; queued = 0; showCard = false
    stopMic()
    remote?.screen = nil
    if let input { writer.async { try? input.close() } }
    if let worker, worker.isRunning { worker.terminate() }
    worker = nil
    input = nil
    ready = false
    busy = false
    visible = false
    paused = false
    question = ""
    answer = ""
    still = nil
  }

  private func send(_ message:[String:Any]) {
    guard let input else { return }
    writer.async {
      guard var bytes = try? JSONSerialization.data(withJSONObject:message) else { return }
      bytes.append(10)
      try? input.write(contentsOf:bytes)
    }
  }

  private func reset(_ note:String? = nil) {
    releaseConsent()
    talking = false; power = 0
    wav = nil
    previous?.cancel(); previous = nil
    if once { stopMic() }
    busy = false
    listening = false
    paused = false
    training = false
    send(["kind":"reset"])
    status = note ?? (mic ? "Жду «Чуви»" : "Готово")
    if note != nil || !answer.isEmpty { reveal() }
  }
  private func receive(_ event:[String:String]) {
    let text = event["text"] ?? ""
    switch event["state"] {
    case "ready":
      count = Int(text) ?? 0
      ready = true; reset()
      let next = pending; pending = ""
      if !next.isEmpty { activate(next) }
    case "trained" where training:
      count = Int(text) ?? count
      if count >= 30 { stopMic(); reset("Профиль готов") }
      else { status = "Принято \(count) из 30 · повтори «Чуви»" }
    case "erased": count = 0; reset("Профиль удалён")
    case "retry" where training: status = "Скажи только «Чуви» и сделай паузу"
    case "match" where mic && !busy:
      checks += 1
      bestDistance = min(bestDistance,Double(text) ?? 1)
    case "meter" where mic && !busy:
      micPeak = Float(text) ?? 0
      inputPeak = max(inputPeak,micPeak)
      lastMeter = ProcessInfo.processInfo.systemUptime
      meterTicks += 1
      if meterTicks >= 25 { retried = false }
      power = min(1,sqrt(max(0,Float(text) ?? 0)*6))
    case "listening" where mic && !listening && !busy && !training:
      wakes += 1
      rememberFrame()
      listening = true
      status = "Слушаю вопрос…"
      try? stream(AssistSound.cue,id:token,cue:true)
    case "idle" where mic: reset()
    case "voice" where mic && !training && !busy:
      guard let data = Data(base64Encoded:event["wav"] ?? "") else { reset("Повтори вопрос"); return }
      endpointMS = Int(event["tail"] ?? "") ?? 0
      question = ""
      ask(data)
    case "frame" where busy:
      let recording = wav
      wav = nil
      submit(recording,event["jpeg"],event["previous"])
    case "failed": if training { stopMic() }; reset("Не удалось обработать запрос · "+text)
    default: break
    }
  }
  func choose() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [.jpeg,.png]
    guard panel.runModal() == .OK, let url = panel.url,
          let src = CGImageSourceCreateWithURL(url as CFURL,nil),
          let image = CGImageSourceCreateThumbnailAtIndex(src,0,[
            kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:960,
            kCGImageSourceCreateThumbnailWithTransform:true] as CFDictionary) else { return }
    still = NSBitmapImageRep(cgImage:image).representation(using:.jpeg,properties:[.compressionFactor:0.92])
    answer = ""
    status = "Кадр выбран"
  }
  private func reveal() {
    showCard = true
    speechTask?.cancel()
    speechTask = Task {
      try? await Task.sleep(for:.seconds(12))
      if !Task.isCancelled { showCard = false }
    }
  }
  private func stream(_ data:Data,id:UUID,cue:Bool = false) throws {
    guard token == id else { throw CancellationError() }
    let pcm = try TranslationPCM.decode(data)
    if session?.recovering == true { return }
    try prepareOutput()
    let generation = outputGeneration
    let node = narrator
    node.volume = min(1,gain)
    let peak = AssistSound.amplify(pcm,by:gain)
    if !cue {
      talking = true
      power = min(1,peak*2)
    }
    queued += 1
    node.scheduleBuffer(pcm,completionCallbackType:session?.arcStatus == nil ? .dataPlayedBack : .dataRendered) { [weak self] _ in
      Task { @MainActor in
        guard let self,self.token == id, self.outputGeneration == generation else { return }
        self.queued = max(0,self.queued-1)
        if cue && self.queued == 0 { self.narrator.stop() }
      }
    }
    if !node.isPlaying { node.play() }
  }
  func previewVoice() {
    guard !active, !mic, audio.speak else { return }
    if !localSpeech && !audio.permitted { audio.permission = .once }
    let id = token, name = localSpeech ? roleName : audio.voice.capitalized
    busy = true
    audition = "Подготовка · " + name
    status = audition
    cloud = Task {
      defer {
        if id == token {
          narrator.stop()
          queued = 0
          talking = false
          busy = false
          power = 0
          releaseConsent()
          status = audition
        }
      }
      do {
        try await narrate("Посмотри направо. За стеклом виден проход.") { data in
          try self.stream(data,id:id)
          self.audition = "Звучит · " + name
        }
        let end = Date().addingTimeInterval(12)
        while queued > 0 && Date() < end { try await Task.sleep(for:.milliseconds(50)) }
        if id == token { audition = queued == 0 ? "Готово · " + name : "Звук задержался" }
      } catch { if id == token { audition = error.localizedDescription } }
    }
  }
  private func recognize(_ voice:Data) async throws -> String {
    try Task.checkCancellation()
    try await plan.prepare()
    try Task.checkCancellation()
    status = "Распознаю вопрос…"
    return try await audio.transcribe(voice)
  }
  func ask(_ voice:Data? = nil) {
    guard ready, !busy,!training else { return }
    guard voice != nil || !question.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else { reset("Введи вопрос"); return }
    if voice != nil && !audio.permitted && session == nil { reset("Чуви слышит тебя · локальная проверка"); return }
    paused = true; busy = true; listening = false; answer = ""
    if once { stopMic() }
    status = "Готовлю вопрос…"
    if let voice, audio.permitted {
      recognition = Task { try await recognize(voice) }
    }
    rememberFrame()
    let id = token, screen = remote?.screen, sample = still
    cloud = Task {
      let image = await Task.detached { screen?.image() }.value
      guard token == id else { return }
      if var message = image {
        let earlier = await previous?.value
        guard token == id else { return }
        if let earlier,search { message["previous"] = earlier }
        wav = voice; message["kind"] = "frame"; send(message)
      } else {
        submit(voice,remote == nil ? sample?.base64EncodedString() : nil)
      }
    }
  }
  private func submit(_ voice:Data?,_ jpeg:String?,_ earlier:String? = nil) {
    if let voice, !audio.permitted {
      held = (voice,jpeg,earlier)
      pendingConsent = true
      status = "Чуви услышал вопрос"
      let id = token
      cloud = Task {
        try? await Task.sleep(for:.seconds(75))
        if !Task.isCancelled && token == id && pendingConsent { consent(.none) }
      }
      return
    }
    let id = token, title = game, useSearch = search
    let voiced = (localSpeech || audio.permitted) && audio.speak
    cloud = Task {
      do {
        try Task.checkCancellation()
        if let voice {
          let transcript: String
          if let recognition {
            transcript = try await recognition.value
          } else {
            transcript = try await recognize(voice)
          }
          guard id == token else { return }
          question = transcript
        } else {
          status = "Проверяю подписку…"
          try await plan.prepare()
        }
        try Task.checkCancellation()
        let sites = Guides.sites(title,guideDomains)
        let cache = UserDefaults.standard.stringArray(forKey:sourceKey) ?? []
        if question.lowercased().contains("открой источник") {
          let link = source ?? cache.first.flatMap { Guides.link($0,sites:sites) }
          if let link { NSWorkspace.shared.open(link); reset("Открыт источник") }
          else { reset("Для этой игры пока нет сохранённого источника") }
          return
        }
        source = nil
        status = jpeg == nil ? "ChatGPT · без кадра" : "ChatGPT · анализ кадра"
        let input = String(question.prefix(500))
        let history = title.isEmpty ? [] : UserDefaults.standard.stringArray(forKey:memoryKey) ?? []
        let result = try await plan.answer(input,game:title,jpeg:jpeg,context:history.joined(separator:"\n"),search:useSearch,sites:sites,previous:earlier)
        guard id == token else { return }
        answer = result
        source = plan.citation
        if let link = source,!title.isEmpty {
          let links = [link.absoluteString]+cache.filter{$0 != link.absoluteString}
          UserDefaults.standard.set(Array(links.prefix(6)),forKey:sourceKey)
        }
        if !title.isEmpty {
          UserDefaults.standard.set(Array((history+["Вопрос: "+input+"\nОтвет: "+String(result.prefix(600))]).suffix(6)),forKey:memoryKey)
        }
        if voiced && (localSpeech || audio.permitted) && audio.speak {
          status = "Озвучиваю…"
          try await narrate(result) { try self.stream($0,id:id) }
          let deadline = Date().addingTimeInterval(55)
          while queued > 0 && Date() < deadline { try await Task.sleep(for:.milliseconds(100)) }
          guard id == token else { return }
          narrator.stop()
          try await Task.sleep(for:.milliseconds(350))
        }
        if id == token { reset() }
      } catch {
        if id == token { narrator.stop(); queued = 0; reset(error.localizedDescription) }
      }
    }
  }
  func endTraining() {
    if pending == "train" { pending = "" }
    if training { toggleMic() } else if !mic { micID = UUID() }
  }
  func erase() { if ready && !mic && !busy { send(["kind":"erase"]) } }
  func activate(_ kind:String = "activate") {
    guard !busy,!training else { return }
    answer = ""
    if !mic { starting = true }
    if !ready { pending = kind; if visible && worker == nil { visible = false }; start(); return }
    if !mic { toggleMic(kind); return }
    begin(kind,temporary:false)
  }
  private func begin(_ kind:String,temporary:Bool) {
    reset()
    if kind == "train" {
      training = true
      status = "Скажи «Чуви», затем сделай паузу"
      timer = Task {
        try? await Task.sleep(for:.seconds(120))
        if !Task.isCancelled && training { stopMic(); reset("Запись завершена") }
      }
    } else if kind == "activate" {
      once = temporary
      status = "Слушаю вопрос…"
    }
    send(["kind":kind])
  }
  private func stopMic() {
    monitor?.cancel(); monitor = nil; power = 0
    timer?.cancel(); once = false
    starting = false
    micID = UUID()
    capture?.stop()
    capture = nil
    mic = false
    listening = false
    training = false
  }
  func toggleMic(_ kind:String = "reset") {
    if mic { retried = false; stopMic(); if !busy { reset() }; return }
    let id = UUID()
    micID = id
    Task { [self] in
      defer { if micID == id { starting = false } }
      let granted = await AVCaptureDevice.requestAccess(for:.audio)
      guard micID == id, visible, ready, !busy else { return }
      guard granted else { reset("Разреши микрофон в настройках macOS"); return }
      microphones = ChewieMic.devices()
      guard let device = inputDevice else { reset("Выбери доступный микрофон Чуви"); return }
      let engine = ChewieMic()
      let gate = DispatchSemaphore(value:3)
      engine.receive = { [weak self] data in
        guard gate.wait(timeout:.now()) == .success else { return }
        Task { @MainActor in
          guard let self, self.micID == id, !self.paused, self.mic else { gate.signal(); return }
          self.lastPCM = ProcessInfo.processInfo.systemUptime
          self.send(["kind":"mic","rate":16000,"pcm":data.base64EncodedString()])
          self.writer.async { gate.signal() }
        }
      }
      capture?.stop()
      capture = engine
      do {
        try await engine.start(device)
        guard micID == id, visible, ready, !busy else { engine.stop(); return }
        if localSpeech && audio.speak && !training && kind != "train" { try? speaker.warm() }
        mic = true
        micPeak = 0; endpointMS = 0
        meterTicks = 0; checks = 0; bestDistance = 1; inputPeak = 0; wakes = 0
        lastMeter = ProcessInfo.processInfo.systemUptime
        lastPCM = lastMeter
        begin(kind,temporary:true)
        monitor = Task { [weak self] in
          while !Task.isCancelled {
            try? await Task.sleep(for:.seconds(1))
            guard let self, !Task.isCancelled, self.micID == id else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if self.busy || self.paused { self.lastMeter = now; continue }
            if now - self.lastMeter > 5 {
              let noInput = now - self.lastPCM > 5
              let retry = !self.retried && !self.training && !self.listening && kind == "reset"
              self.stopMic()
              if retry {
                self.retried = true
                if noInput {
                  self.starting = true
                  self.toggleMic()
                } else {
                  self.stop()
                  self.activate("reset")
                }
              } else {
                self.reset(noInput ? "Нет звука от выбранного микрофона. Проверь вход Чуви." :
                  "Микрофон работает, но детектор Чуви не отвечает.")
              }
              return
            }
          }
        }
      } catch {
        guard micID == id else { return }
        stopMic()
        reset(error.localizedDescription)
      }
    }
  }
}

struct ChewieEdge: View {
  @ObservedObject var ai: Chewie
  @Environment(\.accessibilityReduceMotion) var reduce
  var body: some View {
    if ai.visible && ai.active {
      TimelineView(.animation(minimumInterval:1/30,paused:reduce)) { tick in
        let time = reduce ? 0 : tick.date.timeIntervalSinceReferenceDate
        let light = AngularGradient(colors:[.cyan,.indigo,.purple,.pink,.orange,.cyan],
          center:.center,angle:.degrees(time.truncatingRemainder(dividingBy:5)*72))
        let shape = RoundedRectangle(cornerRadius:18,style:.continuous)
        ZStack {
          shape.strokeBorder(light,lineWidth:6).blur(radius:9)
          shape.strokeBorder(light,lineWidth:2)
        }.allowsHitTesting(false).accessibilityHidden(true)
      }
    }
  }
}

struct ChewieBar: View {
  @ObservedObject var ai: Chewie
  let compact: Bool
  var testing = false
  var body: some View {
    if !testing {
      if ai.showCard || (ai.busy && !ai.answer.isEmpty) {
        VStack(alignment:.leading,spacing:5) {
          Text(ai.status).foregroundStyle(.cyan).font(.headline).lineLimit(2)
          if let url = ai.source { Link("Источник · "+(url.host ?? ""),destination:url) }
          if !ai.answer.isEmpty { Text(verbatim:ai.answer).lineLimit(5).textSelection(.enabled) }
        }.padding(14).frame(maxWidth:.infinity,alignment:.leading)
          .background(.white.opacity(0.065),in:RoundedRectangle(cornerRadius:14)).padding(12)
      }
    } else if ai.visible {
      VStack(alignment:.leading,spacing:8) {
        HStack(spacing:10) {
          Image(systemName:ai.busy ? "sparkles" : ai.mic ? "mic.fill" : "waveform")
            .foregroundStyle(ai.mic ? .orange : .cyan).font(.title3)
          Text(ai.status).font(.headline).lineLimit(2)
          Spacer()

          if ai.remote == nil {
            Button { ai.choose() } label: {
              Label(ai.still == nil ? "Кадр" : "Заменить",systemImage:"photo")
            }.disabled(ai.busy || ai.training)
          }
        }
        HStack(spacing:12) {
          Button { ai.toggleMic() } label: {
            Label(ai.mic ? "Выключить" : "Ждать «Чуви»",systemImage:ai.mic ? "mic.fill" : "mic")
          }.disabled(!ai.ready || (ai.busy && !ai.mic)).tint(ai.mic ? .orange : .secondary)
          TextField("Спроси Чуви об игре…",text:$ai.question).textFieldStyle(.plain).font(.system(size:16))
            .onSubmit { ai.ask() }.disabled(!ai.ready || ai.active).help("Начать запись вопроса без слова Чуви")
          Button { ai.ask() } label: { Image(systemName:"arrow.up.circle.fill").font(.title) }
            .buttonStyle(.plain).foregroundStyle(.cyan).accessibilityLabel("Спросить Чуви").help("Отправить введённый вопрос")
            .disabled(ai.question.isEmpty || !ai.ready || ai.active)
        }.padding(.horizontal,12).frame(height:44).background(.white.opacity(0.075),in:RoundedRectangle(cornerRadius:14))
        if let url = ai.source { Link("Источник · "+(url.host ?? ""),destination:url) }
        if !ai.answer.isEmpty {
          ScrollView {
            Text(verbatim:ai.answer).font(.system(size:15)).textSelection(.enabled)
              .frame(maxWidth:.infinity,alignment:.leading)
          }.frame(height:compact ? 85 : 60)
        }
      }.padding(.horizontal,compact ? 16 : 32).padding(.vertical,12).background(ink)
    }
  }
}

struct ChewieSettings: View {
  @ObservedObject var ai:Chewie
  let running:Bool
  @State private var section = 0
  @State private var erase = false
  var body:some View {
    VStack(alignment:.leading,spacing:14) {
      Picker("Чуви",selection:$section) {
        Text("Режим").tag(0)
        Text("Мой голос").tag(1)
        Text("Проверка").tag(2)
      }.labelsHidden().pickerStyle(.segmented)
      Picker("Микрофон",selection:$ai.microphone) {
        Text("Авто · " + (ChewieMic.preferred(ai.microphones)?.localizedName ?? "нет входа")).tag("")
        if !ai.microphone.isEmpty && ai.inputDevice == nil { Text("Недоступен").tag(ai.microphone) }
        ForEach(ai.microphones,id:\.uniqueID) { device in Text(device.localizedName).tag(device.uniqueID) }
      }.disabled(ai.mic || ai.busy).help("Авто выбирает встроенный микрофон, чтобы AirPods оставались в режиме воспроизведения.").onAppear { ai.microphones = ChewieMic.devices() }
      if let input = ai.inputDevice, ChewieMic.bluetooth(input) {
        Text("Микрофон Bluetooth может прервать звук наушников. Для AirPods выбери встроенный вход Mac.")
          .font(.caption).foregroundStyle(amber).fixedSize(horizontal:false,vertical:true)
      }
      if ai.mic {
        Text(String(format:"Микрофон %.1f с · уровень %.4f · пик %.3f · активаций %d · пауза %d мс",Double(ai.meterTicks)/5,ai.micPeak,ai.inputPeak,ai.wakes,ai.endpointMS))
          .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
      }
      switch section {
      case 1:
        Text("Научи Чуви узнавать твой голос").font(.title2.bold())
        Text("Скажи «Чуви» несколько раз с разной интонацией. Делай паузы по секунде. Каждый принятый пример сохраняется на Mac без исходного звука.").fixedSize(horizontal:false,vertical:true)
        ProgressView(value:Double(ai.count),total:30)
        HStack {
          Text("\(ai.count) из 30").monospacedDigit()
          Spacer()
          if ai.training { Button("Завершить") { ai.toggleMic() } }
          else {
            Button(ai.count == 0 ? "Записать голос" : "Продолжить запись") { ai.activate("train") }
              .disabled(!ai.ready || ai.active || ai.count >= 30).help("Произнеси Чуви и сделай паузу. Голосовые признаки останутся на Mac.")
            Button("Сбросить") { erase = true }.disabled(!ai.ready || ai.count == 0 || ai.mic || ai.busy).help("Удалить личные образцы активации")
              .confirmationDialog("Удалить образцы?",isPresented:$erase) {
                Button("Удалить",role:.destructive) { ai.erase() }
              }
          }
        }
        Text(ai.status).foregroundStyle(amber)
      case 2:
        Text("Проверка без запуска игры").font(.title2.bold())
        Text("Выбери кадр и задай вопрос голосом или текстом. Чтобы проверить активацию, включи ожидание и скажи «Чуви». Микрофон включается только по нажатию.").fixedSize(horizontal:false,vertical:true)
        HStack {
          Button("Вопрос без ключевого слова") { ai.activate() }.disabled(!ai.ready || ai.active).help("Начать запись вопроса без слова Чуви")
          Text("ChatGPT").foregroundStyle(.secondary)
        }
        ChewieBar(ai:ai,compact:true,testing:true)
      default: PlanSettings(ai:ai,plan:ai.plan,audio:ai.audio)
      }
    }
    .onChange(of:section) { _,next in
      ai.endTraining()
      if !running { ai.stop() }
      if next != 0 { ai.start() }
    }
    .onDisappear {
      ai.endTraining()
      if !running { ai.stop() }
    }
  }
}
private struct PlanSettings:View {
  @ObservedObject private var manager=VoiceManager.shared
  @ObservedObject var ai:Chewie
  @ObservedObject var plan:ChatPlan
  @ObservedObject var audio:ChewieAudio


  var body:some View {
    VStack(alignment:.leading,spacing:7) {
      HStack {
        if plan.connected {
          Label("Вы вошли в ChatGPT",systemImage:"checkmark.circle.fill").foregroundStyle(.mint)
          Spacer()
          Button("Выйти") { plan.perform("logout") }.disabled(plan.busy)
        } else if plan.busy { ProgressView().controlSize(.small); Button("Отмена") { plan.cancel() } }
        else { Button("Войти через ChatGPT") { plan.perform("login") } }
        Button("Забыть историю") { ai.forget() }.disabled(ai.busy || ai.game.isEmpty).help("Удалить вопросы, ответы и ссылки этой игры на Mac")
      }
      Text("ChatGPT получает вопрос, кадр и до 6 диалогов.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
      Toggle("Поиск по справочникам · текущий и предыдущий кадры",isOn:$ai.search).disabled(ai.busy).help("Искать в справочниках игры с учётом предыдущего кадра")
      Text(ai.search ? "Xbox · до 3 секунд в памяти. «Открой источник» откроет статью." : "Поиск выключен · настройки сохраняются автоматически.").font(.caption).lineLimit(1)
      if !plan.status.isEmpty { Text(plan.status).font(.callout).lineLimit(2) }
      Divider()
      Toggle("Платные запросы OpenAI до ручного отзыва",isOn:Binding(
        get:{ audio.permission == .always },
        set:{ audio.permission = $0 ? .always : .none }
      )).disabled(ai.active || ai.pendingConsent)
        .help("Распознавание вопроса и голос OpenAI оплачиваются по API. Выключи, чтобы отозвать разрешение.")
      if audio.permission == .session {
        Button("Отозвать разрешение до выхода") { audio.permission = .none }.disabled(ai.active)
      }
      Group {
        HStack {
          Picker("Голос",selection:$ai.sourceMode) {
            Text("Авто").tag("auto")
            Text("На Mac").tag("local").disabled(!ai.supportsVoices)
            Text("OpenAI").tag("api")
          }.frame(width:182).disabled(ai.active)
            .help("Авто выбирает диктора из пакета. Для пакетов без дикторов используется платный OpenAI.")
          if ai.localSpeech {
            Picker("Персонаж",selection:$ai.character) {
              ForEach(ai.roles) { Text($0.name).tag($0.id) }
            }.labelsHidden().frame(width:125).disabled(ai.active)
              .help("Выбор сохраняется для этой озвучки. Голос создаётся на Mac.")
          } else {
            Picker("Голос OpenAI",selection:$audio.voice) {
              ForEach(ChewieAudio.voices,id:\.self) { Text($0.capitalized).tag($0) }
            }.labelsHidden().frame(width:125).disabled(ai.active).help("Голос для платной озвучки ответа")
          }
          Button(ai.localSpeech ? "Прослушать" : "Прослушать · API") { ai.previewVoice() }
            .disabled(ai.active || ai.mic || !audio.speak || (ai.localSpeech && !ai.supportsVoices))
            .help(ai.mic ? "Сначала выключи Game Assist" : ai.localSpeech ? "Пример голоса на Mac без отправки текста" : "Короткая фраза через платный API")
        }
        HStack {
          Toggle("Озвучивать ответы",isOn:$audio.speak).disabled(ai.active).help("Выключи, чтобы читать ответы без звука")
          Text(ai.localSpeech && !ai.supportsVoices ? "Нужна модель · Настройки → Модели" : ai.localSpeech ? "Синтез на Mac · распознавание платное" : "Распознавание и синтез · платный API")
            .font(.caption).foregroundStyle(.secondary)
        }
        if !ai.audition.isEmpty { Text(ai.audition).font(.caption).lineLimit(2) }
        Text("Ключ и расходы — в разделе OpenAI").font(.caption).foregroundStyle(.secondary)
      }
      Text(String(format:"Чуви за запуск · %.1f с речи · %d озвучек · ≈ $%.5f",audio.seconds,audio.replies,audio.estimate)+(audio.incomplete ? " · неполно" : "")).font(.callout).monospacedDigit()
    }.controlSize(.regular).onAppear { plan.perform("load") }
  }
}
