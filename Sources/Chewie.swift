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
  @Published var readAloud = false
  @Published var training = false
  weak var remote: Remote? {
    didSet {
      objectWillChange.send()
      oldValue?.screen = nil
      if visible { remote?.screen = XboxScreen() }
      if remote != nil { still = nil; answer = ""; question = "" }
    }
  }
  var game = ""
  private var worker: Process?
  private var input: FileHandle?
  private var capture: AVAudioEngine?
  private let writer = DispatchQueue(label:"GameDub.assistant")
  private let speaker = AVSpeechSynthesizer()
  private var speechTask: Task<Void,Never>?
  private var token = UUID()
  private var micID = UUID()
  private var paused = false
  var active: Bool { busy || listening || training }

  func start() {
    guard !visible else { return }
    visible = true
    let home = URL.applicationSupportDirectory.appending(path:"GameDub/Assistant").resolvingSymlinksInPath()
    guard let script = Bundle.main.url(forResource:"chewie",withExtension:"py"),
          FileManager.default.isExecutableFile(atPath:home.appending(path:"env/bin/python").path) else {
      status = "Нет локальных моделей в Application Support/GameDub/Assistant"
      return
    }
    remote?.screen = XboxScreen()
    let p = Process(), incoming = Pipe(), outgoing = Pipe()
    p.executableURL = URL(fileURLWithPath:"/opt/homebrew/bin/uv")
    p.arguments = ["run","--offline","--no-project","--python","env/bin/python","python","-I",script.path]
    p.environment = ["HOME":NSHomeDirectory(),"PATH":"/opt/homebrew/bin:/usr/bin:/bin","HF_HUB_OFFLINE":"1",
                     "TOKENIZERS_PARALLELISM":"false","TMPDIR":NSTemporaryDirectory()]
    p.currentDirectoryURL = home
    p.standardInput = incoming
    p.standardOutput = outgoing
    p.standardError = FileHandle.nullDevice
    status = "Загружаю Qwen на Mac…"
    let id = token
    do {
      try p.run()
      worker = p
      input = incoming.fileHandleForWriting
      Task { [weak self] in
        do {
          for try await line in outgoing.fileHandleForReading.bytes.lines {
            guard let self, token == id else { return }
            if let event = try? JSONDecoder().decode([String:String].self,from:Data(line.utf8)) {
              receive(event)
            }
          }
        } catch {}
        if let self, self.token == id {
          self.stop()
          self.visible = true
          self.status = "Движок остановился. Проверь локальные модели."
        }
      }
    } catch { status = "Не удалось запустить uv для Чуви" }
  }

  func stop() {
    pending = ""; cloud?.cancel(); plan.cancel()
    token = UUID()
    speechTask?.cancel()
    speaker.stopSpeaking(at:.immediate)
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
    if once { stopMic() }
    busy = false
    listening = false
    paused = false
    training = false
    send(["kind":"reset"])
    status = note ?? (mic ? "Жду «Чуви»" : "На этом Mac")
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
    case "listening" where mic: listening = true; status = "Слушаю вопрос…"
    case "idle" where mic: reset()
    case "recognizing" where mic: paused = true; status = "Распознаю речь…"
    case "query" where mic:
      guard !text.isEmpty else { reset("Повтори вопрос"); return }
      question = text
      ask()
    case "unsure":
      guard plan.enabled, let jpeg = event["jpeg"] else { receive(["state":"answer","text":text]); return }
      let id = token
      status = "Спрашиваю ChatGPT…"
      cloud = Task {
        do {
          let reply = try await plan.answer(question,game:game,jpeg:jpeg)
          if id == token { receive(["state":"answer","text":"ChatGPT · "+reply]) }
        } catch {
          if id == token { answer = text; reset(error.localizedDescription) }
        }
      }
    case "answer":
      answer = text
      if readAloud {
        paused = true
        status = "Отвечаю…"
        let line = AVSpeechUtterance(string:text)
        line.voice = AVSpeechSynthesisVoice(language:"ru-RU")
        speaker.speak(line)
        speechTask = Task { [weak self] in
          repeat { try? await Task.sleep(for:.milliseconds(250)) }
          while !Task.isCancelled && self?.speaker.isSpeaking == true
          if !Task.isCancelled { self?.reset() }
        }
      } else { reset() }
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
  func ask() {
    guard ready, !busy else { return }
    let text = question.trimmingCharacters(in:.whitespacesAndNewlines)
    guard !text.isEmpty else { reset("Введи вопрос"); return }
    paused = true
    busy = true
    listening = false
    answer = ""
    status = "Смотрю на экран…"
    let id = token, screen = remote?.screen, sample = still
    Task {
      let image = await Task.detached { screen?.image() }.value
      guard token == id else { return }
      var message = image ?? [:]
      if let sample, remote == nil { message["image"] = sample.base64EncodedString() }
      guard message["image"] != nil else { reset(remote == nil ? "Выбери кадр или подключи Xbox" : "Нет свежего кадра Xbox"); return }
      message["kind"] = "ask"
      message["direct"] = plan.mode == .cloud
      message["text"] = String(text.prefix(400))
      message["game"] = game
      send(message)
    }
  }
  func endTraining() {
    if pending == "train" { pending = "" }
    if training { toggleMic() } else if !mic { micID = UUID() }
  }
  func erase() { if ready && !mic && !busy { send(["kind":"erase"]) } }
  func activate(_ kind:String = "activate") {
    guard !busy,!training else { return }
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
      listening = true; status = "Слушаю вопрос…"
    }
    send(["kind":kind])
  }
  private func stopMic() {
    timer?.cancel(); once = false
    micID = UUID()
    capture?.inputNode.removeTap(onBus:0)
    capture?.stop()
    capture = nil
    mic = false
    listening = false
    training = false
  }
  func toggleMic(_ kind:String = "reset") {
    if mic { stopMic(); if !busy { reset() }; return }
    let id = UUID()
    micID = id
    Task { [self] in
      let granted = await AVCaptureDevice.requestAccess(for:.audio)
      guard micID == id, visible, ready, !busy else { return }
      guard granted else { status = "Разреши микрофон в настройках macOS"; return }
      let engine = AVAudioEngine()
      let node = engine.inputNode
      let fmt = node.outputFormat(forBus:0)
      let rate = fmt.sampleRate
      guard rate > 0, fmt.channelCount > 0, fmt.commonFormat == .pcmFormatFloat32 else {
        status = "Проверь микрофон"; return
      }
      let gate = DispatchSemaphore(value:3)
      node.installTap(onBus:0,bufferSize:1024,format:fmt) { [weak self] buffer,_ in
        guard let samples = buffer.floatChannelData?[0], gate.wait(timeout:.now()) == .success else { return }
        let data = Data(bytes:samples,count:Int(buffer.frameLength)*4)
        Task { @MainActor in
          guard let self, self.micID == id, !self.paused, self.mic else { gate.signal(); return }
          self.send(["kind":"mic","rate":rate,"pcm":data.base64EncodedString(),"float":true])
          self.writer.async { gate.signal() }
        }
      }
      capture = engine
      do { try engine.start(); mic = true; begin(kind,temporary:true) }
      catch { stopMic(); status = "Микрофон недоступен" }
    }
  }
}

struct ChewieToggle: View {
  @ObservedObject var ai: Chewie
  var body: some View {
    HStack(spacing:4) {
      Button { ai.activate() } label: { Image(systemName:"mic.circle.fill").font(.title).foregroundStyle(.cyan) }
        .keyboardShortcut(" ",modifiers:.option).disabled(ai.active).help("Задать вопрос без ключевого слова").accessibilityLabel("Задать вопрос")
    Button { if ai.visible { ai.stop() } else { ai.start() } } label: {
      HStack(spacing:7) {
        Image(systemName:ai.mic ? "mic.fill" : "sparkles")
          .foregroundStyle(LinearGradient(colors:[.cyan,.indigo,.pink],startPoint:.topLeading,endPoint:.bottomTrailing))
        Text("Чуви").font(.system(size:14,weight:.semibold))
      }.padding(.horizontal,13).frame(height:34)
        .background(.white.opacity(ai.visible ? 0.16 : 0.06),in:Capsule())
    }.buttonStyle(.plain).help(ai.visible ? "Отключить Чуви" : "Открыть локального ассистента")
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
    if ai.visible {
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
          Toggle(isOn:$ai.readAloud) { Image(systemName:ai.readAloud ? "speaker.wave.2" : "speaker.slash") }
            .toggleStyle(.button).help("Читать ответы системным голосом через выход macOS")
          if !testing { Button { ai.stop() } label: { Image(systemName:"xmark") }.buttonStyle(.plain).help("Закрыть Чуви") }
        }
        HStack(spacing:12) {
          Button { ai.toggleMic() } label: {
            Label(ai.mic ? "Выключить" : "Ждать «Чуви»",systemImage:ai.mic ? "mic.fill" : "mic")
          }.disabled(!ai.ready || (ai.busy && !ai.mic)).tint(ai.mic ? .orange : .secondary)
          TextField("Спроси Чуви об игре…",text:$ai.question).textFieldStyle(.plain).font(.system(size:16))
            .onSubmit { ai.ask() }.disabled(!ai.ready || ai.active)
          Button { ai.ask() } label: { Image(systemName:"arrow.up.circle.fill").font(.title) }
            .buttonStyle(.plain).foregroundStyle(.cyan).accessibilityLabel("Спросить Чуви")
            .disabled(ai.question.isEmpty || !ai.ready || ai.active)
        }.padding(.horizontal,12).frame(height:44).background(.white.opacity(0.075),in:RoundedRectangle(cornerRadius:14))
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
              .disabled(!ai.ready || ai.active || ai.count >= 30)
            Button("Сбросить") { erase = true }.disabled(!ai.ready || ai.count == 0 || ai.mic || ai.busy)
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
          Button("Вопрос без ключевого слова") { ai.activate() }.disabled(!ai.ready || ai.active)
          Text(ai.plan.mode.rawValue).foregroundStyle(.secondary)
        }
        ChewieBar(ai:ai,compact:true,testing:true)
      default: PlanSettings(plan:ai.plan)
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
  @ObservedObject var plan:ChatPlan
  var body:some View {
    VStack(alignment:.leading,spacing:12) {
      Text("Как отвечает Чуви").font(.title2.bold())
      Picker("Режим",selection:$plan.mode) {
        ForEach(ChatPlan.Mode.allCases,id:\.self) { mode in Text(mode.rawValue).tag(mode) }
      }.labelsHidden().pickerStyle(.segmented).disabled(plan.busy)
      Text(plan.mode == .local ? "Qwen анализирует кадр и отвечает на Mac. Для вопросов не нужен интернет." :
        plan.mode == .hybrid ? "Сначала отвечает Qwen. Если информации не хватает, вопрос, игра и один кадр передаются в ChatGPT." :
        "Каждый вопрос, название игры и один кадр отправляются в ChatGPT. Голос распознаётся на Mac.")
        .fixedSize(horizontal:false,vertical:true)
      if plan.mode != .local {
        Divider()
        HStack {
          if plan.connected {
            Label("Вы вошли в ChatGPT",systemImage:"checkmark.circle.fill").foregroundStyle(.mint)
            Spacer()
            Button("Выйти") { plan.perform("logout") }.disabled(plan.busy)
          } else if plan.busy { ProgressView().controlSize(.small); Button("Отмена") { plan.cancel() } }
          else { Button("Войти через ChatGPT") { plan.perform("login") } }
        }
        if plan.connected {
          HStack {
            Toggle("Автовыбор",isOn:$plan.automatic)
            if !plan.automatic {
              if plan.models.isEmpty { Button("Загрузить модели") { plan.perform("models") } }
              else {
                Picker("Модель",selection:Binding(get:{plan.model.isEmpty ? plan.models.first?.0 ?? "" : plan.model},set:plan.choose)) {
                  ForEach(plan.models,id:\.0) { m in Text(m.1).tag(m.0) }
                }
              }
            }
          }.disabled(plan.busy)
          Text("Для игры рекомендуем авто — первая модель из списка подписки. Для коротких подсказок попробуй mini, для сложных загадок — полную модель с анализом изображений.").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
        Text(plan.status).lineLimit(2).foregroundStyle(amber)
      }
    }.onAppear { plan.perform("load") }
  }
}
