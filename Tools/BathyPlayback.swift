import AVFoundation

// Pass the Xbox matcher input and the independently measured EN onset in seconds.
@main struct BathyPlayback {
  static func main() throws {
    let root = URL(fileURLWithPath: "GameVoice.app/Contents/Resources/Library")
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: CommandLine.arguments[1]))
    let onset = Double(CommandLine.arguments[2])!
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    let session = Session(root, try Clip.read(root), matcher)
    let output = HAL.value(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0))!
    session.engine.mainMixerNode.outputVolume = 0
    var events = [String]()
    var error = ""
    session.onEnd = { error = $0 }
    session.onHit = { id, start in
      print(start ? "start" : "end", id, Double(file.framePosition)/8000)
      fflush(stdout)
      events.append((start ? "+" : "-") + id)
    }
    let transport = AVAudioFormat(standardFormatWithSampleRate:48000, channels:2)!
    try session.start(source:nil, test:0, output:output, remoteFormat:transport)
    var first: Double?
    session.voice.installTap(onBus:0, bufferSize:1024, format:nil) { buffer, time in
      guard let data = buffer.floatChannelData?[0], time.isHostTimeValid,
        let index = (0..<Int(buffer.frameLength)).first(where: { abs(data[$0]) > 0.012 }) else { return }
      let host = AVAudioTime.seconds(forHostTime: time.hostTime) + Double(index)/buffer.format.sampleRate
      DispatchQueue.main.async { if first == nil { first = host } }
    }
    var zero: Double?
    let start = ProcessInfo.processInfo.systemUptime
    let count = AVAudioFrameCount(file.processingFormat.sampleRate/100)
    while file.framePosition < file.length && error.isEmpty {
      let b = AVAudioPCMBuffer(pcmFormat:file.processingFormat, frameCapacity:count)!
      try file.read(into:b, frameCount:count)
      // Expand each recorded 8 kHz sample into one 48 kHz stereo integration interval.
      let pcm = AVAudioPCMBuffer(pcmFormat:transport, frameCapacity:b.frameLength * 6)!
      pcm.frameLength = b.frameLength * 6
      for i in 0..<Int(pcm.frameLength) {
        let x = b.floatChannelData![0][i/6]
        pcm.floatChannelData![0][i] = x
        pcm.floatChannelData![1][i] = x
      }
      session.enqueue(pcm)
      let deadline = start + Double(file.framePosition)/file.processingFormat.sampleRate
      RunLoop.main.run(until: Date().addingTimeInterval(max(0.0001, deadline - ProcessInfo.processInfo.systemUptime)))
      if zero == nil, let time = session.original.lastRenderTime, time.isHostTimeValid,
        let clock = session.original.playerTime(forNodeTime:time), clock.sampleTime > 0 {
        zero = AVAudioTime.seconds(forHostTime:time.hostTime) - Double(clock.sampleTime)/clock.sampleRate
      }
    }
    RunLoop.main.run(until:Date().addingTimeInterval(0.3))
    session.voice.removeTap(onBus:0)
    session.stop()
    print(session.diagnostics, error)
    guard events == ["+vo_S_1_Ry_BathySpeech","-vo_S_1_Ry_BathySpeech"],
      let first, let zero, error.isEmpty, !session.voice.isPlaying, !session.engine.isRunning else { exit(1) }
    print("delay ms", (first-zero-onset)*1000)
    guard (0...0.6).contains(first-zero-onset) else { exit(2) }
  }
}
