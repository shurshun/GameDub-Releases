import AVFoundation
import WebRTC

// The sending peer uses a local fixture instead of a microphone.
final class FileDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
  static let intro = CommandLine.arguments.contains("--intro")
  let samples: [Int16]
  var delegate: RTCAudioDeviceDelegate?
  let deviceInputSampleRate = 48000.0, deviceOutputSampleRate = 48000.0
  let inputIOBufferDuration = 0.01, outputIOBufferDuration = 0.01
  let inputLatency = 0.0, outputLatency = 0.0
  let inputNumberOfChannels = 1, outputNumberOfChannels = 2
  let isPlaying = false, isPlayoutInitialized = false
  var isRecording = false, isRecordingInitialized = false
  var isInitialized: Bool { delegate != nil }
  let wake = DispatchSemaphore(value: 0)
  let finished = DispatchGroup()
  init(_ url: URL) throws {
    let file = try AVAudioFile(forReading: url)
    let b = AVAudioPCMBuffer(
      pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
    try file.read(into: b)
    samples = UnsafeBufferPointer(start: b.floatChannelData![0], count: Int(b.frameLength)).map {
      Int16(clamping: Int($0 * 32767))
    }
  }
  func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
    self.delegate = delegate
    return true
  }
  func terminateDevice() -> Bool {
    _ = stopRecording()
    delegate = nil
    return true
  }
  func initializePlayout() -> Bool { true }
  func startPlayout() -> Bool { true }
  func stopPlayout() -> Bool { true }
  func initializeRecording() -> Bool {
    isRecordingInitialized = true
    return true
  }
  func startRecording() -> Bool {
    guard !isRecording, let send = delegate?.deliverRecordedData else { return isRecording }
    isRecording = true
    finished.enter()
    Thread.detachNewThread { [self] in
      defer { finished.leave() }
      var offset = 0
      var next = DispatchTime.now()
      repeat {
        var time = AudioTimeStamp()
        var flags = AudioUnitRenderActionFlags()
        time.mHostTime = mach_absolute_time()
        time.mFlags = .hostTimeValid
        samples.withUnsafeBytes { p in
          var data = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(
              mNumberChannels: 1,
              mDataByteSize: 960,
              mData: UnsafeMutableRawPointer(mutating: p.baseAddress!.advanced(by: offset))))
          _ = send(&flags, &time, 0, 480, &data, nil, nil)
        }
        offset += 960
        if offset + 960 > samples.count * 2 { offset = Self.intro ? samples.count * 2 - 960 : 0 }
        next = next + .milliseconds(10)
      } while wake.wait(timeout: next) == .timedOut
    }
    return true
  }
  func stopRecording() -> Bool {
    if isRecording {
      wake.signal()
      finished.wait()
      isRecording = false
    }
    return true
  }
}

@main struct RemotePlayback {
  @MainActor static func main() async throws {
    let root = URL(fileURLWithPath: "GameVoice.app/Contents/Resources/Library")
    let clips = try Clip.read(root)
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    try await checkQueuedStop(root, clips, matcher)
    for round in 1...(FileDevice.intro ? 1 : 5) {
      print("WebRTC", round)
      try await play(root, clips, matcher)
    }
  }

  // Retain the semaphore so an imbalance fails this test without trapping in libdispatch.
  @MainActor static func checkQueuedStop(_ root: URL, _ clips: [Clip], _ matcher: Matcher) async throws {
    let frame = AVAudioPCMBuffer(pcmFormat: GameAudioDevice.format, frameCapacity: 480)!
    frame.frameLength = 480
    for _ in 0..<100 {
      var session: Session? = Session(root, clips, matcher)
      let released = { [weak session] in session == nil }
      let slots = session!.capacity
      for _ in 0..<10 {
        session!.enqueue(frame) { fatalError("Received stale audio after Stop") }
      }
      precondition(countSlots(slots) == 0)
      session!.stop()
      session = nil
      precondition(released())
      await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
      let returned = countSlots(slots)
      guard returned == 8 else {
        for _ in returned..<max(8, returned) { slots.signal() }
        print("FAIL: returned", returned, "of 8 slots")
        exit(1)
      }
    }
    print("100 queued stops OK")
  }

  private static func countSlots(_ slots: DispatchSemaphore) -> Int {
    var count = 0
    while slots.wait(timeout: .now()) == .success { count += 1 }
    for _ in 0..<count { slots.signal() }
    return count
  }

  @MainActor static func play(_ root: URL, _ clips: [Clip], _ matcher: Matcher) async throws {
    let mixer = Session(root, clips, matcher)
    mixer.engine.mainMixerNode.outputVolume = 0
    var hits = [String]()
    var error = ""
    let start = ProcessInfo.processInfo.systemUptime
    var events = [Double]()
    mixer.onHit = { id, on in
      let elapsed = ProcessInfo.processInfo.systemUptime - start
      print("event", id, on, elapsed)
      events.append(elapsed)
      if on { hits.append(id) }
    }
    mixer.onEnd = { error = $0 }
    let output = HAL.value(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0))!
    try mixer.start(source: nil, test: 0, output: output, remoteFormat: GameAudioDevice.format)
    let receiver = try WebRTCClient(
      stunServers: [], device: GameAudioDevice { [weak mixer] b in mixer?.enqueue(b) })
    receiver.configurePassiveInput()
    let probe = ChannelProbe()
    precondition(MessageChannel.disconnectStatus(["reason":"KickForNoClientConnection"]).contains("KickForNoClientConnection"))
    precondition(MessageChannel.disconnectStatus(["code":42]).hasSuffix("42"))
    precondition(MessageChannel.disconnectStatus([:]).hasSuffix("причина не указана"))
    let sender = try FileDevice(FileDevice.intro ? URL(fileURLWithPath: ".local/501.wav") : root.appendingPathComponent("121.wav"))
    let factory = RTCPeerConnectionFactory(
      encoderFactory: RTCDefaultVideoEncoderFactory(),
      decoderFactory: RTCDefaultVideoDecoderFactory(), audioDevice: sender)
    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    let peer = factory.peerConnection(with: config, constraints: constraints, delegate: probe)!
    defer {
      mixer.stop()
      receiver.close()
      peer.close()
    }
    let audio = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "fixture")
    peer.add(audio, streamIds: ["fixture"])
    let offer = try await receiver.createOffer()
    precondition(offer.contains("stereo=1") && receiver.pc.senders.allSatisfy { $0.track == nil })
    _ = await receiver.gatheredCandidates()
    try await peer.setRemoteDescription(receiver.pc.localDescription!)
    let answer = try await peer.answer(for: constraints)
    try await peer.setLocalDescription(answer)
    for _ in 0..<50 where peer.iceGatheringState != .complete {
      try await Task.sleep(for: .milliseconds(50))
    }
    try await receiver.setRemoteAnswer(peer.localDescription!.sdp)
    var low: Float = 1
    for _ in 0..<(FileDevice.intro ? 1080 : 160) {
      try await Task.sleep(for: .milliseconds(50))
      low = min(low, mixer.original.volume)
      if !error.isEmpty || (!FileDevice.intro && low < 0.24 && mixer.voice.isPlaying) { break }
    }
    let packets = await receiver.audioPackets()
    probe.verify()
    precondition(packets > 0)
    print("packets", packets)
    print(
      "ICE", receiver.pc.iceConnectionState.rawValue, "audio", mixer.level, "hits", hits, "duck",
      low, "error", error)
    guard hits == [FileDevice.intro ? "planesequence" : clips.first { $0.en == 121 && $0.bank == "1" }!.id], low < 0.24, error.isEmpty
    else { exit(1) }
    if FileDevice.intro {
      guard events.count == 2, events[0] < 6, (51...54).contains(events[1]),
        !mixer.voice.isPlaying, mixer.original.volume > 0.68 else { exit(2) }
    }
    mixer.stop()
    let last = mixer.lastInput
    try await Task.sleep(for: .milliseconds(220))
    precondition(!mixer.engine.isRunning && !mixer.voice.isPlaying && mixer.lastInput == last)
    print("Stop OK")
  }
}

// Observe the actual SCTP messages received by the other WebRTC peer.
final class ChannelProbe: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
  private var channels = [RTCDataChannel]()
  private let lock = NSLock()
  private var registration = [Bool]()
  private var count = 0
  private var started = 0.0
  private var duration = 0.0
  func verify() {
    lock.lock(); defer { lock.unlock() }
    print("pad", registration, "neutral reports", count, "duration", duration)
    precondition(registration == [true,false] && count > 1 && duration > 0.75 && duration < 1.5)
  }
  func peerConnection(_ pc: RTCPeerConnection, didOpen channel: RTCDataChannel) {
    channels.append(channel)
    channel.delegate = self
  }
  func dataChannelDidChangeState(_ channel: RTCDataChannel) {}
  func dataChannel(_ channel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    let data = buffer.data
    if channel.label == "input" {
      if data.first == 8 { return }
      let bytes = Array(data)
      precondition(bytes.count == 38 && bytes[0] == 2 && bytes[14] == 1)
      precondition(bytes[15..<30].allSatisfy { $0 == 0 })
      precondition(Array(bytes[30...]) == [1,0,0,0,0,0,0,1])
      lock.lock(); count += 1; lock.unlock()
      return
    }
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String:Any] else { return }
    if channel.label == "message", obj["type"] as? String == "Handshake" {
      channel.sendData(RTCDataBuffer(data: HTTP.jsonBody(["type":"HandshakeAck"]), isBinary:true))
    }
    if channel.label == "control", obj["message"] as? String == "gamepadChanged",
      let added = obj["wasAdded"] as? Bool {
      lock.lock(); defer { lock.unlock() }
      registration.append(added)
      let now = ProcessInfo.processInfo.systemUptime
      if added { started = now } else { duration = now - started }
    }
  }
  func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCSignalingState) {}
  func peerConnection(_ pc: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ pc: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ pc: RTCPeerConnection) {}
  func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
  func peerConnection(_ pc: RTCPeerConnection, didChange state: RTCIceGatheringState) {}
  func peerConnection(_ pc: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
  func peerConnection(_ pc: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}
