import Foundation
import WebRTC

/// RTCPeerConnection wrapper (Greenlight player.ts + sdp.ts + ice.ts).
final class WebRTCClient: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
  static let ssl: Void = { RTCInitializeSSL() }()
  let factory: RTCPeerConnectionFactory
  let pc: RTCPeerConnection
  let queue = DispatchQueue(label: "local.gamevoice.webrtc")
  let control: ControlChannel
  let input: InputChannel
  let message: MessageChannel
  let chat: ChatChannel

  var onVideoTrack: ((RTCVideoTrack) -> Void)?
  var onAudioTrack: ((RTCAudioTrack) -> Void)?
  var onIceState: ((RTCIceConnectionState) -> Void)?
  var onConnectionState: ((RTCPeerConnectionState) -> Void)?

  private var localCandidates: [RTCIceCandidate] = []
  private var gatheringComplete = false
  /// When the first public (STUN) candidate of ours came in.
  private var firstReflexive: Date?
  private let lock = NSLock()

  init(stunServers: [String], device: GameAudioDevice) throws {
    _ = Self.ssl
    factory = RTCPeerConnectionFactory(
      encoderFactory: RTCDefaultVideoEncoderFactory(),
      decoderFactory: RTCDefaultVideoDecoderFactory(), audioDevice: device)
    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    config.iceServers = stunServers.isEmpty ? [] : [RTCIceServer(urlStrings: stunServers)]
    config.continualGatheringPolicy = .gatherOnce
    config.bundlePolicy = .maxBundle
    config.rtcpMuxPolicy = .require
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
    // The delegate is set right after super.init().
    guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: nil)
    else {
      throw DataChannel.SetupError(what: "peer connection")
    }
    self.pc = pc

    let audioInit = RTCRtpTransceiverInit()
    audioInit.direction = .recvOnly
    pc.addTransceiver(of: .audio, init: audioInit)
    let videoInit = RTCRtpTransceiverInit()
    videoInit.direction = .recvOnly
    pc.addTransceiver(of: .video, init: videoInit)
    // Channels must exist before the offer so they're in the SDP.
    control = try ControlChannel(pc: pc, queue: queue)
    input = try InputChannel(pc: pc, queue: queue)
    message = try MessageChannel(pc: pc, queue: queue)
    chat = try ChatChannel(pc: pc, queue: queue)
    super.init()
    pc.delegate = self
  }

  func createOffer() async throws -> String {
    let constraints = RTCMediaConstraints(
      mandatoryConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "true"],
      optionalConstraints: nil)
    let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
      pc.offer(for: constraints) { sdp, err in
        if let sdp {
          cont.resume(returning: sdp)
        } else {
          cont.resume(throwing: err ?? URLError(.unknown))
        }
      }
    }
    // Greenlight sdp.ts: ask for stereo Opus.
    let munged = offer.sdp.replacingOccurrences(
      of: "useinbandfec=1", with: "useinbandfec=1;stereo=1")
    let local = RTCSessionDescription(type: .offer, sdp: munged)
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      pc.setLocalDescription(local) { err in
        if let err { cont.resume(throwing: err) } else { cont.resume() }
      }
    }
    return munged
  }

  func setRemoteAnswer(_ sdp: String) async throws {
    let desc = RTCSessionDescription(type: .answer, sdp: sdp)
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      pc.setRemoteDescription(desc) { err in
        if let err { cont.resume(throwing: err) } else { cont.resume() }
      }
    }
    // Unified plan: tracks may already be available on the transceivers.
    for t in pc.transceivers {
      if let v = t.receiver.track as? RTCVideoTrack { onVideoTrack?(v) }
      if let a = t.receiver.track as? RTCAudioTrack { onAudioTrack?(a) }
    }
  }

  /// Waits for the candidates worth sending, then returns what there is. That is the end of gathering, or, with STUN
  /// servers, shortly after our first public address: gathering itself rarely ends before the timeout then, because
  /// some interface (IPv6, link-local) never gets a STUN answer, and the connection should not wait on those.
  func gatheredCandidates(timeout: TimeInterval = 3) async -> [RTCIceCandidate] {
    let deadline = Date().addingTimeInterval(timeout)
    // Not on after a cancel: the sleep would return at once every time round.
    while !gatheringSettled(), Date() < deadline, !Task.isCancelled {
      try? await Task.sleep(nanoseconds: 50_000_000)
    }
    return candidatesSoFar()
  }

  private func gatheringSettled() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return gatheringComplete || firstReflexive.map { Date().timeIntervalSince($0) >= 0.5 } ?? false
  }

  private func candidatesSoFar() -> [RTCIceCandidate] {
    lock.lock()
    defer { lock.unlock() }
    return localCandidates
  }

  /// The gathered local candidates in the shape the gssv `/ice` endpoint takes, closed with end-of-candidates.
  func localCandidatePayload() async -> [[String: Any]] {
    var payload: [[String: Any]] = await gatheredCandidates().map {
      ICEHelper.localCandidate(sdp: $0.sdp, mid: $0.sdpMid, index: $0.sdpMLineIndex)
    }
    payload.append(["candidate": "a=end-of-candidates", "sdpMid": "0", "sdpMLineIndex": 0])
    return payload
  }

  private func finishGathering() {
    lock.lock()
    gatheringComplete = true
    lock.unlock()
  }

  func addRemoteCandidate(_ sdp: String, mid: String?, index: Int32) async {
    let cand = RTCIceCandidate(sdp: sdp, sdpMLineIndex: index, sdpMid: mid)
    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
      pc.add(cand) { _ in
        c.resume()
      }
    }
  }
  func audioPackets() async -> Int {
    await withCheckedContinuation { result in
      pc.statistics { report in
        let packets = report.statistics.values.filter {
          $0.type == "inbound-rtp" && ($0.values["kind"] as? String) == "audio"
        }.reduce(0) { $0 + (($1.values["packetsReceived"] as? NSNumber)?.intValue ?? 0) }
        result.resume(returning: packets)
      }
    }
  }
  // A passive client still needs a first controller report. All state here
  // belongs to the data-channel queue, including the one-second timer.
  private var handshakeReady = false
  private var registered = false
  private var hello: DispatchSourceTimer?
  func configurePassiveInput() {
    control.onOpen = { [weak self] in self?.beginIfReady() }
    input.onOpen = { [weak self] in self?.beginIfReady() }
    message.onHandshake = { [weak self] in
      self?.handshakeReady = true
      self?.beginIfReady()
    }
  }
  private func beginIfReady() {
    guard handshakeReady, !registered, control.isOpen, input.isOpen else { return }
    registered = true
    control.sendAuthorization()
    input.sendClientMetadata()
    control.requestResolution("720")
    control.gamepadChanged(added: true)
    input.sendNeutral(1)
    let deadline = DispatchTime.now() + .seconds(1)
    var sequence: UInt32 = 1
    let timer = DispatchSource.makeTimerSource(queue: queue)
    hello = timer
    timer.schedule(deadline: .now() + .milliseconds(16), repeating: .milliseconds(16))
    timer.setEventHandler { [weak self] in
      guard let self, hello != nil else { return }
      sequence &+= 1
      input.sendNeutral(sequence)
      if DispatchTime.now() >= deadline { finishHello() }
    }
    timer.resume()
  }
  private func finishHello() {
    guard let hello else { return }
    hello.cancel()
    self.hello = nil
    control.gamepadChanged(added: false)
  }

  func close() {
    queue.sync {
      registered = true
      finishHello()
    }
    for ch in [control, input, message, chat] { ch.close() }
    pc.close()
  }

  // MARK: RTCPeerConnectionDelegate
  func peerConnection(
    _ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState
  ) {
  }
  func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
  func peerConnection(
    _ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState
  ) {
    onIceState?(newState)
  }
  func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState)
  {
    if newState == .complete { finishGathering() }
  }
  func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
    lock.lock()
    localCandidates.append(candidate)
    if firstReflexive == nil, candidate.sdp.contains(" typ srflx") { firstReflexive = Date() }
    lock.unlock()
  }
  func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate])
  {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
  }
  func peerConnection(
    _ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState
  ) {
    onConnectionState?(newState)
  }
  func peerConnection(
    _ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver,
    streams mediaStreams: [RTCMediaStream]
  ) {
    if let v = rtpReceiver.track as? RTCVideoTrack { onVideoTrack?(v) }
    if let a = rtpReceiver.track as? RTCAudioTrack { onAudioTrack?(a) }
  }
  func peerConnection(
    _ peerConnection: RTCPeerConnection, didChangeLocalCandidate local: RTCIceCandidate,
    remoteCandidate remote: RTCIceCandidate, lastReceivedMs: Int32, changeReason reason: String
  ) {
  }
}
