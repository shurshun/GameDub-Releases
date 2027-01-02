import AVFoundation
import WebRTC

@MainActor final class Remote {
  private var rtc: WebRTCClient?
  private var api: SessionAPI?
  private var task: Task<Void, Never>?
  private var stopped = false
  private var connected = false
  private var receivedAudio = false
  private var video: RTCVideoTrack?
  var screen: XboxScreen? {
    willSet { if let screen { video?.remove(screen) } }
    didSet {
      video?.isEnabled = screen != nil
      if let screen { video?.add(screen) }
    }
  }
  private var audioTrack: RTCAudioTrack?
  private let mixer: Session
  private let status: (String) -> Void
  private let end: (String) -> Void
  init(_ mixer: Session, status: @escaping (String) -> Void, end: @escaping (String) -> Void) {
    self.mixer = mixer
    self.status = status
    self.end = end
  }
  func start(_ console: String, home: XboxAccount.Home) {
    task = Task {
      do {
        try await connect(console, home: home)
      } catch {
        if !stopped { end(remoteError(error)) }
      }
    }
  }
  func stop() {
    guard !stopped else { return }
    stopped = true
    task?.cancel()
    screen = nil
    video = nil
    rtc?.close()
    rtc = nil
    audioTrack = nil
    if let api { Self.remove(api) }
    api = nil
  }
  private static func remove(_ session: SessionAPI) {
    Task.detached { await session.stop() }
  }
  private func connect(_ console: String, home: XboxAccount.Home) async throws {
    try Task.checkCancellation()
    let info = DeviceInfo.header(osName: "android", sdk: .greenlight, width: 1280, height: 720)
    // Preserve the returned session path even if Stop raced the POST.
    let session = try await Task {
      var s = SessionAPI(
        baseURL: home.base, gsToken: home.ticket.gsToken, kind: .home, deviceInfo: info)
      _ = try await s.play(target: console, locale: "en-US", osName: "android")
      return s
    }.value
    if stopped {
      Self.remove(session)
      return
    }
    api = session
    status("Ожидаю Xbox…")
    try await session.waitForProvisioned(
      maxPolls: 75,
      transferToken: {
        try await MicrosoftAuth.transferToken(refreshToken: home.microsoft.refresh_token)
      })
    try Task.checkCancellation()
    status("Согласую соединение WebRTC…")
    let cfg = try? await session.configuration()
    try Task.checkCancellation()
    let details = cfg?["serverDetails"] as? [String: Any] ?? [:]
    let device = GameAudioDevice { [weak self, weak mixer] buffer in
      mixer?.enqueue(buffer) { [weak self] in self?.audioArrived() }
    }
    let peer = try WebRTCClient(stunServers: ICEHelper.stunServers(details), device: device)
    rtc = peer
    wire(peer)
    let offer = try await peer.createOffer()
    try Task.checkCancellation()
    let answer = try await session.exchangeSDP(offer: offer)
    try Task.checkCancellation()
    try await peer.setRemoteAnswer(answer)
    let candidates = await peer.localCandidatePayload()
    try Task.checkCancellation()
    let remote = try await session.exchangeICE(candidates)
    try Task.checkCancellation()
    await addRemoteCandidates(remote, extra: extraCandidates(details), rtc: peer)
    try Task.checkCancellation()
    var previous = 0
    var lastPacket = ProcessInfo.processInfo.systemUptime
    let start = lastPacket
    var keepaliveAt = start + 30
    while !Task.isCancelled {
      try await Task.sleep(for: .seconds(1))
      let packets = await peer.audioPackets()
      try Task.checkCancellation()
      let now = ProcessInfo.processInfo.systemUptime
      if packets > previous { lastPacket = now }
      previous = packets
      if !receivedAudio && now - start > 25 {
        throw Failure(
          connected
            ? "Xbox подключён, но нет игрового звука"
            : "Xbox недоступен. Проверь Remote Play и доступ к локальной сети.")
      }
      if receivedAudio && (now - lastPacket > 6 || now - mixer.lastInput > 3) {
        throw Failure("Аудиопоток Xbox остановился. Подключись заново.")
      }
      if now >= keepaliveAt {
        try await session.keepalive()
        keepaliveAt = now + 30
      }
    }
  }
  private func audioArrived() {
    guard !stopped, !receivedAudio, connected, mixer.level > 0.0001 else { return }
    receivedAudio = true
    status("Xbox Remote Play · слушаю игру")
  }
  private func wire(_ peer: WebRTCClient) {
    peer.onVideoTrack = { [weak self] track in
      Task { @MainActor in
        guard let self, !self.stopped, self.video !== track else { return }
        if let screen = self.screen { self.video?.remove(screen) }
        self.video = track
        track.isEnabled = self.screen != nil
        if let screen = self.screen { track.add(screen) }
      }
    }

    peer.onAudioTrack = { [weak self] track in
      Task { @MainActor [weak self] in
        guard let self, !stopped else { return }
        track.isEnabled = true
        audioTrack = track
      }
    }
    peer.onIceState = { [weak self] state in
      Task { @MainActor [weak self] in
        guard let self, !stopped else { return }
        switch state {
        case .connected, .completed:
          if !connected {
            connected = true
            status("Xbox подключён · жду звук…")
          }
        case .disconnected, .failed, .closed:
          end("Связь с Xbox потеряна. Для нового сеанса нажми Start.")
        default: break
        }
      }
    }
    peer.onConnectionState = { [weak self] state in
      if state == .closed || state == .failed {
        Task { @MainActor [weak self] in
          guard let self, !stopped else { return }
          end("Соединение WebRTC закрыто")
        }
      }
    }
    peer.message.requestedSize = (1280, 720)
    peer.configurePassiveInput()
    peer.message.onServerDisconnect = { [weak self] reason in
      Task { @MainActor [weak self] in
        guard let self, !stopped else { return }
        end(reason)
      }
    }
  }
  private func extraCandidates(_ sd: [String: Any]) -> [(String, Int)] {
    var out: [(String, Int)] = []
    func port(_ v: Any?) -> Int? { (v as? Int) ?? (v as? String).flatMap(Int.init) }
    if let ip = sd["ipV4Address"] as? String, ICEHelper.isIPv4(ip), let p = port(sd["ipV4Port"]),
      p > 0
    {
      out.append((ip, p))
    }
    if let ip = sd["ipAddress"] as? String, ICEHelper.isIPv4(ip) {
      if let p = port(sd["port"]), p > 0 { out.append((ip, p)) }
      out.append((ip, 9002))
    }
    var seen = Set<String>()
    out = out.filter { seen.insert("\($0.0):\($0.1)").inserted }
    return out
  }

  private func addRemoteCandidates(
    _ remote: [[String: Any]], extra: [(String, Int)], rtc: WebRTCClient
  ) async {
    var foundation = 10
    var defaultMid = "0"
    var defaultIndex: Int32 = 0
    for c in remote {
      guard let (sdp, mid, index) = ICEHelper.remoteCandidate(c) else { continue }
      defaultMid = mid
      defaultIndex = index
      let parts = sdp.split(separator: " ")
      if parts.count > 4, parts[4].hasPrefix("2001"), let t = ICEHelper.teredo(String(parts[4])) {
        await rtc.addRemoteCandidate(
          ICEHelper.hostCandidate(foundation: foundation, ip: t.ip, port: 9002), mid: mid,
          index: index)
        await rtc.addRemoteCandidate(
          ICEHelper.hostCandidate(foundation: foundation + 1, ip: t.ip, port: t.port), mid: mid,
          index: index)
        foundation += 2
      }
      await rtc.addRemoteCandidate(sdp, mid: mid, index: index)
    }
    for (ip, port) in extra {
      await rtc.addRemoteCandidate(
        ICEHelper.hostCandidate(foundation: foundation, ip: ip, port: port), mid: defaultMid,
        index: defaultIndex)
      foundation += 1
    }
  }

}

func remoteError(_ error: Error) -> String {
  if let failure = error as? Failure { return failure.message }
  if let e = error as? MicrosoftAuth.OAuthError {
    switch e.error {
    case "expired_token": return "Код Microsoft истёк. Повтори вход."
    case "authorization_declined": return "Вход отменён в Microsoft."
    default: return "Ошибка входа Microsoft. Выйди из аккаунта и войди снова."
    }
  }
  if let e = error as? HTTPError {
    switch e.status {
    case 401, 403: return "Доступ к Xbox отклонён (\(e.status)). Проверь аккаунт и разрешения."
    case 409: return "Xbox занят другой сессией Remote Play"
    case 0: return "Xbox не подготовил сессию. Проверь консоль и удалённые функции."
    default: return "Сервис Xbox или Microsoft ответил HTTP \(e.status)"
    }
  }
  if let e = error as? URLError { return "Сбой сети (\(e.code.rawValue)). Проверь соединение." }
  if error is DecodingError { return "Неожиданный формат ответа Microsoft или Xbox" }
  return "Не удалось согласовать поток Remote Play"
}
