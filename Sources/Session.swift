import AVFoundation
import Accelerate

final class Session {
  let engine = AVAudioEngine(), original = AVAudioPlayerNode(), voice = AVAudioPlayerNode()
  let tap = Tap()
  let root: URL
  let clips: [Clip]
  var dialoguePack: DialoguePack?
  private(set) var lastDialogueURL: URL?
  let matcher: Matcher
  private var tracker = MovieTracker()
  private var sampleEnd = 0
  private var remoteInput = false
  private var capture: AVAudioFile?
  private var captureDeadline = 0.0
  private var captureStatus = ""
  private var bestMovie = "—"
  private var bestVotes = 0
  private var scans = 0
  private var plays = 0
  private var audibleSamples = 0
  var recording: Bool { capture != nil }
  var textUsage: TextTranslation? { (translation as? LocalVoice)?.cloud }
  private var translation: LiveVoice?
  var onPhrase: (String,String) -> Void = { _,_ in }
  var onBlock: (Data,[Double],Int) -> Void = { _,_,_ in }
  var translatorReady: Bool { translation?.ready == true }
  private var queuedFrames = 0
  private var audibleBuffers = 0
  var translatedText: String? { translation?.transcript }
  var diagnostics: String {
    if let translation { return translation.summary }
    let summary = "Сигнал \(audibleSamples/8000) с · окон \(scans) · ролик \(bestMovie) (\(bestVotes)) · пусков \(plays)"
    return captureStatus.isEmpty ? summary : summary + "\n" + captureStatus
  }

  func recordXbox() {
    guard remoteInput, !stopped, captureStatus.isEmpty else { return }
    do {
      let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
        appropriateFor: nil, create: true).appendingPathComponent("GameDub")
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let url = dir.appendingPathComponent("Xbox-\(Int(Date().timeIntervalSince1970)).wav")
      let fmt = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1)!
      capture = try AVAudioFile(forWriting: url, settings: fmt.settings)
      captureDeadline = ProcessInfo.processInfo.systemUptime + 90
      captureStatus = "Запись Xbox · 0 / 90 с"
    } catch { captureStatus = "Ошибка записи: " + error.localizedDescription }
  }

  private func closeCapture() {
    guard let name = capture?.url.lastPathComponent else { return }
    capture = nil
    captureStatus = "Сохранено в Application Support/GameDub/" + name
  }

  // Save exactly the mono samples supplied to the matcher, before the output mix.
  private func recordInput(_ samples: [Float]) {
    guard let file = capture else { return }
    let n = min(samples.count, 720000 - Int(file.framePosition))
    guard n > 0, lastInput < captureDeadline else { closeCapture(); return }
    guard let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(n)),
      let channel = b.floatChannelData?[0] else { closeCapture(); return }
    b.frameLength = AVAudioFrameCount(n)
    samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: n) }
    do {
      try file.write(from: b)
      captureStatus = "Запись Xbox · \(file.framePosition / 8000) / 90 с"
      if file.framePosition >= 720000 { closeCapture() }
    } catch {
      capture = nil
      captureStatus = "Ошибка записи: " + error.localizedDescription
    }
  }
  private var movie: String?
  private var blockedUntil = [Int: Double]()
  let capacity = DispatchSemaphore(value: 8)
  var downmix = Downmix(), recent = [Float](), sinceScan = 0
  private var sinceFull = 0
  var stopped = false, speaking = false
  var lastSeen = [Int: Double]()
  private var packLine: (index: Int, until: Double)?
  private var challenger: (index: Int, onset: Double, time: Double)?
  private var predictedStart = [Int: Double]()
  private var lastSignal = 0.0
  var lastInput = ProcessInfo.processInfo.systemUptime
  var startTime = ProcessInfo.processInfo.systemUptime
  var timer: Timer?
  var demo: AVAudioFile?
  var endAt: Double?
  var originalLevel: Float = 0.8, duckLevel: Float = 0.22
  var onHit: (String, Bool) -> Void = { _, _ in }
  var onEnd: (String) -> Void = { _ in }
  var level: Float = 0
  var outputID: UInt32 = 0
  private var arc: ARCOutput?
  private var mixed: AVAudioPCMBuffer?
  private var fractionalFrames = 0.0
  var arcStatus: String? { arc?.status }
  private var generation = 0
  private var queuedOriginalFrames = 0
  private var startupFrames = 0
  private var wasActive = 0.0
  init(_ root: URL, _ clips: [Clip], _ matcher: Matcher) {
    self.root = root
    self.clips = clips
    self.matcher = matcher
  }
  func start(source: Endpoint?, test: Int, output: UInt32, remoteFormat: AVAudioFormat? = nil,
             translationKey: String? = nil, testURL: URL? = nil, localHome: URL? = nil, liveAI: Bool = false, timbreOnly: Bool = false, game: String = "")
    throws
  {
    var format: AVAudioFormat
    if let remoteFormat {
      remoteInput = true
      format = remoteFormat
    } else if let source {
      format = try tap.open(source)
    } else {
      let file = try AVAudioFile(forReading: testURL ?? root.appendingPathComponent("\(test).wav"))
      if (translationKey != nil || localHome != nil) && Double(file.length)/file.processingFormat.sampleRate > 180 {
        throw Failure("Локальная проверка ограничена тремя минутами на запись")
      }
      demo = file
      format = file.processingFormat
    }
    outputID = output
    if let localHome {
      let local = try LocalVoice(format, home: localHome, live: liveAI, hybridKey: liveAI ? translationKey : nil, timbreOnly: timbreOnly, game: game)
      local.onPhrase = onPhrase
      local.onBlock = onBlock
      translation = local
    } else if let translationKey {
      translation = try Translation(format, key: translationKey)
    }
    if let live = translation {
      live.audio = { [weak self] in self?.playTranslation($0) }
      live.fail = { [weak self] message in self?.onEnd(message) }
    }
    if ARCOutput.handles(output) {
      guard output == ARCOutput.speechID, UserDefaults.standard.bool(forKey:"lgRootConfirmed") else { throw Failure("Выход LG недоступен") }
      let link = ARCOutput(output: output)
      try link.open(Bundle.main.resourceURL?.appendingPathComponent("Library") ?? root)
      arc = link
      try engine.enableManualRenderingMode(.offline, format: ARCOutput.format, maximumFrameCount: 4096)
      guard let buffer = AVAudioPCMBuffer(pcmFormat: ARCOutput.format, frameCapacity: 4096)
      else { throw Failure("LG · нет буфера") }
      mixed = buffer
    } else {
      try HAL.selectOutput(output, on: engine)
    }
    engine.attach(original)
    engine.attach(voice)
    engine.connect(original, to: engine.mainMixerNode, format: format)
    engine.connect(
      voice, to: engine.mainMixerNode,
      format: translation == nil ? AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) : TranslationPCM.format)
    original.volume = originalLevel
    try engine.start()
    if arc == nil {
      // A Bluetooth output may take a device cycle to begin rendering.
      startupFrames = Int(format.sampleRate * min(0.35, max(0, engine.outputNode.presentationLatency)))
    }
    original.play()
    translation?.start()
    startTime = ProcessInfo.processInfo.systemUptime
    lastInput = startTime
    wasActive = startTime
    lastSignal = startTime
    if source != nil {
      try tap.start(format) { [weak self] pcm in
        self?.enqueue(pcm)
      }
    }
    let t = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in self?.tick(source) }
    timer = t
    RunLoop.main.add(t, forMode: .common)
  }
  func enqueue(_ pcm: AVAudioPCMBuffer, accepted: @escaping @MainActor () -> Void = {}) {
    guard capacity.wait(timeout: .now()) == .success else { return }
    let stamp = ProcessInfo.processInfo.systemUptime
    // A queued buffer owns its slot even when Stop releases the session first.
    DispatchQueue.main.async { [weak self, capacity] in
      defer { capacity.signal() }
      guard let self else { return }
      guard !self.stopped, ProcessInfo.processInfo.systemUptime - stamp < 0.1 else { return }
      self.receive(pcm)
      if !self.stopped { accepted() }
    }
  }
  private func tick(_ source: Endpoint?) {
    let now = ProcessInfo.processInfo.systemUptime
    do { try arc?.check(now); try translation?.check(now) } catch { onEnd(error.localizedDescription); return }
    if recording && now >= captureDeadline { closeCapture() }
    guard engine.isRunning else {
      onEnd("Аудиовыход остановлен")
      return
    }
    let target: Float = movie != nil ? (voice.volume > 0 ? 0 : originalLevel) : (speaking ? min(duckLevel, originalLevel) : originalLevel)
    original.volume += (target - original.volume) * (speaking ? 0.5 : 0.14)
    if let file = demo {
      if let translation, !translation.ready { startTime = now; return }
      if let arc, !arc.ready { startTime = now; return }
      do {
        // On the LG path there is no hardware clock. Pace the local demo
        // against uptime, including dialogue that outlasts its English cue.
        if arc != nil {
          let due = Int((now - startTime) * 48000) - Int(engine.manualRenderingSampleTime)
          guard due >= 960 else { return }
          if file.framePosition >= file.length && (speaking || translation != nil) {
            try renderARC(min(1920, due))
          }
        }
        while queuedOriginalFrames < Int(file.processingFormat.sampleRate * 0.12) && file.framePosition < file.length {
          let n = AVAudioFrameCount(file.processingFormat.sampleRate * 0.04)
          guard let b = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: n) else {
            break
          }
          try file.read(into: b, frameCount: n)
          guard b.frameLength > 0 else { break }
          receive(b)
          if stopped || arc != nil { break }
        }
        if stopped { return }
        if file.framePosition >= file.length, let translation {
          try translation.finish()
          if !translation.closed || queuedFrames > 0 { return }
        }
        if file.framePosition >= file.length && queuedOriginalFrames == 0 && !speaking {
          if endAt == nil { endAt = now + (arc == nil ? max(0.35, engine.outputNode.presentationLatency + 0.05) : 0.35) }
          if let endAt, now > endAt { onEnd("Тест завершён") }
        }
      } catch { onEnd(error.localizedDescription) }
    } else if let source {
      if now - lastInput > 2 {
        onEnd("Нет данных. Проверь разрешение записи системного аудио и Remote Play.")
        return
      }
      if now - lastSignal > 12 {
        onEnd("12 секунд тишины. Проверь источник и разрешение записи системного аудио.")
        return
      }
      if now - wasActive > 0.5 {
        if HAL.value(source.id, kAudioProcessPropertyPID, Int32(0)) != source.pid {
          onEnd("Процесс источника завершён")
        } else if HAL.value(source.id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1 {
          wasActive = now
        } else if now - wasActive > 1.5 {
          onEnd("Источник перестал выводить звук")
        }
      }
    }
  }
  private func renderARC(_ frames: Int) throws {
    guard let arc, let mixed else { return }
    var remaining = frames
    while remaining > 0 {
      let n = AVAudioFrameCount(min(remaining, 4096))
      guard try engine.renderOffline(n, to: mixed) == .success, mixed.frameLength == n else {
        throw Failure("LG · не удалось свести звук")
      }
      try arc.send(mixed)
      remaining -= Int(n)
    }
  }
  private func receive(_ pcm: AVAudioPCMBuffer) {
    lastInput = ProcessInfo.processInfo.systemUptime
    if demo == nil && queuedOriginalFrames > Int(pcm.format.sampleRate * 0.15) + startupFrames {
      onEnd("Аудиовыход не успевает за источником")
      return
    }
    if arc != nil {
      // HDMI already carries the game. Keep input available only to the matcher.
      if arc?.speechOnly != true { original.scheduleBuffer(pcm) }
      fractionalFrames += Double(pcm.frameLength) * 48000 / pcm.format.sampleRate
      let frames = Int(fractionalFrames)
      fractionalFrames -= Double(frames)
      do { try renderARC(frames) } catch { onEnd(error.localizedDescription); return }
    } else {
      // Only unrendered frames are backlog. Bluetooth playback may follow much later.
      let frames = Int(pcm.frameLength)
      queuedOriginalFrames += frames
      original.scheduleBuffer(pcm, completionCallbackType: .dataRendered) { [weak self] _ in
        DispatchQueue.main.async {
          guard let self, !self.stopped else { return }
          self.queuedOriginalFrames -= frames
          // Discard unused startup allowance as the queue drains. Never increase it.
          self.startupFrames = min(self.startupFrames, self.queuedOriginalFrames)
        }
      }
    }
    let samples = downmix.push(pcm)
    guard !samples.isEmpty else { return }
    let peak = vDSP.maximumMagnitude(samples)
    if recording { recordInput(samples) }
    if peak > 0.0001 { lastSignal = lastInput; audibleSamples += samples.count }
    level = max(level * 0.9, peak)
    if let translation {
      do { try translation.push(pcm, peak: peak) } catch { onEnd(error.localizedDescription) }
      return
    }
    sampleEnd += samples.count
    recent += samples
    sinceScan += samples.count
    if recent.count > 9600 { recent.removeFirst(recent.count - 9600) }
    sinceFull += samples.count
    guard sinceScan >= 320, recent.count >= (matcher.bank == nil ? 1280 : 1920) else { return }
    sinceScan %= 320
    let full = sinceFull >= 960 && recent.count >= 4800
    if full { sinceFull %= 960 }
    let stamp = lastInput
    let window = recent
    let matcher = self.matcher
    let end = sampleEnd
    matcher.analysis.async { [weak self] in
      guard let self, ProcessInfo.processInfo.systemUptime - stamp < 0.16 else { return }
      let action = self.tracker.update(matcher, window, end: end, full: full)
      if full {
        let hit = self.tracker.latest
        DispatchQueue.main.async {
          guard !self.stopped else { return }
          self.scans += 1
          if let hit, hit.votes > self.bestVotes, matcher.titles.indices.contains(hit.index) {
            self.bestVotes = hit.votes
            self.bestMovie = matcher.titles[hit.index]
          }
        }
      }
      if case .hold = action { return }
      var match: Hit?
      if case .dialogue = action {
        var candidate: Int?
        match = matcher.find(window, full: full, prepare: { candidate = $0 })
        if match == nil {
          if let candidate {
            DispatchQueue.main.async { [weak self] in self?.prepareLine(candidate) }
          }
          return
        }
      }
      let line = match
      DispatchQueue.main.async {
        guard !self.stopped else { return }
        switch action {
        case .begin(let name, let position):
          // Localized movie tracks also contain effects and music.
          if self.arc?.speechOnly != true { self.startMovie(name, position, end) }
        case .release:
          self.finishMovie()
        case .dialogue:
          if let line, ProcessInfo.processInfo.systemUptime - stamp < 0.3 {
            self.play(line, Double(end)/8000, window.count)
          }
        case .hold: break
        }
      }
    }
  }

  private func playTranslation(_ buffer: AVAudioPCMBuffer) {
    guard !stopped else { return }
    let frames = Int(buffer.frameLength)
    let limit = translation?.closing == true ? 20 : (translation is LocalVoice ? 13 : 3)
    guard queuedFrames + frames <= 24000 * limit else {
      onEnd("Перевод отстал от игры. Очередь сброшена")
      return
    }
    let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: frames)
    let audible = vDSP.maximumMagnitude(samples) > 0.012 && voice.volume > 0
    queuedFrames += frames
    if audible { audibleBuffers += 1; speaking = true }
    voice.scheduleBuffer(buffer, completionCallbackType: arc == nil ? .dataPlayedBack : .dataRendered) {
      [weak self] _ in
      DispatchQueue.main.async {
        guard let self, !self.stopped else { return }
        self.queuedFrames -= frames
        if audible { self.audibleBuffers -= 1 }
        self.speaking = self.audibleBuffers > 0
      }
    }
    if !voice.isPlaying { voice.play() }
  }
  private func startMovie(_ name: String, _ position: Double, _ end: Int) {
    do {
      let file = try AVAudioFile(forReading: root.appendingPathComponent("movies/\(name).ru.wav"))
      var played = Double(sampleEnd)/8000
      if let render = original.lastRenderTime, let clock = original.playerTime(forNodeTime: render) {
        played = Double(clock.sampleTime)/clock.sampleRate
      }
      let seek = max(0, position - max(0, min(0.18, Double(end)/8000 - played)))
      let frame = AVAudioFramePosition(seek * file.processingFormat.sampleRate)
      guard frame < file.length else { return }
      generation += 1
      let token = generation
      voice.stop()
      movie = name
      speaking = true
      voice.scheduleSegment(file, startingFrame: frame, frameCount: AVAudioFrameCount(file.length - frame),
        at: nil, completionCallbackType: arc == nil ? .dataPlayedBack : .dataRendered) { [weak self] _ in
        DispatchQueue.main.async {
          guard let self, !self.stopped, self.generation == token else { return }
          self.finishMovie()
        }
      }
      if voice.volume > 0 { original.volume = 0 }
      voice.play()
      plays += 1
      onHit(name, true)
    } catch { onEnd(error.localizedDescription) }
  }

  private func finishMovie() {
    guard let name = movie else { return }
    generation += 1
    voice.stop()
    movie = nil
    speaking = false
    original.volume = originalLevel
    onHit(name, false)
  }
  // A tentative match may prepare one local WAV. Only a confirmed hit can play it.
  private var preparing = false
  private var prepared: (index: Int, file: AVAudioFile, buffer: AVAudioPCMBuffer?)?
  private func prepareLine(_ index: Int) {
    guard !stopped, !preparing, prepared?.index != index, clips.indices.contains(index),
          let url = dialoguePack?.tracks[clips[index].id],
          Double(sampleEnd) / 8000 >= blockedUntil[index, default: 0] else { return }
    let format = voice.outputFormat(forBus: 0)
    preparing = true
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let result = try? Self.prepareFile(url, format)
      DispatchQueue.main.async { [weak self] in
        guard let self, !self.stopped else { return }
        self.preparing = false
        if let result { self.prepared = (index, result.0, result.1) }
      }
    }
  }
  private static func prepareFile(_ url: URL, _ target: AVAudioFormat) throws
    -> (AVAudioFile, AVAudioPCMBuffer?) {
    let file = try AVAudioFile(forReading: url)
    if file.processingFormat == target { return (file, nil) }
    guard Double(file.length) <= file.processingFormat.sampleRate * 32 else {
      throw Failure("Длинная запись будет обработана после подтверждения")
    }
    return (file, try convertedVoice(file, target))
  }
  private var decodeTicket = 0
  private func play(_ hit: Hit, _ time: Double, _ sampleCount: Int) {
    guard clips.indices.contains(hit.index) else { return }
    // Repeated matches of one long line predict the same start even after silent gaps.
    let onset = time - Double(sampleCount) / 8000 - Double(hit.offset) * 0.02
    // A shared radio effect can briefly match another line near the end of a
    // known source. Require a second aligned window before interrupting it.
    if let active = packLine, time < active.until, hit.index != active.index {
      let prior = challenger
      challenger = (hit.index, onset, time)
      guard let prior, prior.index == hit.index, time - prior.time <= 0.16,
            abs(prior.onset - onset) < 0.08 else { return }
    }
    challenger = nil
    let previous = lastSeen.updateValue(time, forKey: hit.index)
    if let prior = predictedStart[hit.index], abs(onset - prior) < 0.65 { return }
    guard time - (previous ?? -10) > 2.5 else { return }
    guard time >= blockedUntil[hit.index, default: 0] else { return }
    predictedStart[hit.index] = onset
    let clip = clips[hit.index]
    if let bank = dialoguePack?.compressed {
      let end = hit.index+1<clips.count ? clips[hit.index+1].ru : nil
      let home = Bundle.main.bundleURL.deletingLastPathComponent()
      decodeTicket += 1
      let ticket = decodeTicket, stamp = ProcessInfo.processInfo.systemUptime
      DispatchQueue.global(qos:.userInitiated).async { [weak self] in
        let result = Result { try GamePack.unpack(bank,offset:clip.ru,end:end,home:home) }
        DispatchQueue.main.async { [weak self] in
          guard let self, !self.stopped, self.decodeTicket==ticket else { return }
          do {
            let file = try result.get()
            guard ProcessInfo.processInfo.systemUptime-stamp < 0.75 else { return }
            self.schedule(file,hit,clip,onset,time)
          } catch { self.onEnd(error.localizedDescription) }
        }
      }
      return
    }
    do {
      let url = dialoguePack?.tracks[clip.id] ?? clip.url(root, false)
      let cached = prepared?.index == hit.index ? prepared : nil
      prepared = nil
      let file = try cached?.file ?? AVAudioFile(forReading: url)
      lastDialogueURL = url
      schedule(file,hit,clip,onset,time,readyBuffer:cached?.buffer)
    } catch { onEnd(error.localizedDescription) }
  }
  private func schedule(_ file:AVAudioFile,_ hit:Hit,_ clip:Clip,_ onset:Double,_ time:Double,readyBuffer:AVAudioPCMBuffer? = nil) {
    do {
      let duration = matcher.durations.indices.contains(hit.index) ? matcher.durations[hit.index] : 0
      if dialoguePack != nil { packLine = (hit.index, onset + duration + 0.08) }
      blockedUntil[hit.index] = max(onset + duration, time + Double(file.length)/file.processingFormat.sampleRate)
      // Stream output-ready dialogue without decoding a minute of PCM on the main queue.
      let buffer = file.processingFormat == voice.outputFormat(forBus: 0)
        ? nil : try readyBuffer ?? Self.convertedVoice(file, voice.outputFormat(forBus: 0))
      generation += 1
      let token = generation
      voice.stop()
      speaking = true
      plays += 1
      onHit(clip.id, true)
      let finished: AVAudioPlayerNodeCompletionHandler = { [weak self] _ in
        DispatchQueue.main.async {
          guard let self, !self.stopped, self.generation == token else { return }
          self.speaking = false
          self.onHit(clip.id, false)
        }
      }
      if let buffer {
        voice.scheduleBuffer(buffer, completionCallbackType: arc == nil ? .dataPlayedBack : .dataRendered, completionHandler: finished)
      } else {
        voice.scheduleFile(file, at: nil, completionCallbackType: arc == nil ? .dataPlayedBack : .dataRendered, completionHandler: finished)
      }
      voice.play()
    } catch { onEnd(error.localizedDescription) }
  }
  private static func convertedVoice(_ file: AVAudioFile, _ target: AVAudioFormat) throws -> AVAudioPCMBuffer {
    let f = file.processingFormat
    guard let from = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(file.length))
    else { throw Failure("Пустой файл") }
    try file.read(into: from)
    let capacity =
      AVAudioFrameCount(Double(from.frameLength) * target.sampleRate / f.sampleRate) + 1024
    guard let converter = AVAudioConverter(from: f, to: target),
      let buffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity)
    else { throw Failure("Ошибка формата озвучки") }
    var sent = false
    var error: NSError?
    converter.convert(to: buffer, error: &error) { _, status in
      if sent {
        status.pointee = .endOfStream
        return nil
      }
      sent = true
      status.pointee = .haveData
      return from
    }
    if let error { throw error }
    guard buffer.frameLength > 0 else { throw Failure("Нет звука в записи") }
    return buffer
  }
  func stop() {
    guard !stopped else { return }
    stopped = true
    prepared = nil
    translation?.stop()
    timer?.invalidate()
    timer = nil
    closeCapture()
    arc?.stop()
    arc = nil
    tap.close()
    original.stop()
    voice.stop()
    engine.stop()
    recent.removeAll()
    demo = nil
  }
}
