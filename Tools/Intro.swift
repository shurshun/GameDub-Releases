import AVFoundation
import Accelerate

@main struct Intro {
  // Replace several seconds of the film with unrelated game ambience.
  // A brief gap must preserve the timeline, a real cut must release it.
  static func checkContinuity(_ matcher: Matcher, _ root: URL) throws {
    func read(_ name: String) throws -> [Float] {
      let f = try AVAudioFile(forReading:root.appendingPathComponent(name))
      let b = AVAudioPCMBuffer(pcmFormat:f.processingFormat, frameCapacity:AVAudioFrameCount(f.length))!
      try f.read(into:b)
      var downmix = Downmix()
      return downmix.push(b)
    }
    let film = try read("502.wav")
    let ocean = try read("ocean.wav")
    let cut = 36 * 8000
    for mode in ["gap", "skip", "silence"] {
      var input = film
      let n = mode == "gap" ? 3 * 8000 : input.count - cut
      if mode == "silence" {
        input.replaceSubrange(cut..<cut+n, with:repeatElement(Float(0), count:n))
      } else {
        input.replaceSubrange(cut..<cut+n, with:ocean.prefix(n))
      }
      var tracker = MovieTracker()
      var starts = [String]()
      var releases = [Int]()
      for end in stride(from:4800, through:input.count, by:960) {
        let window = Array(input[max(0,end-9600)..<end])
        switch tracker.update(matcher,window,end:end,full:true) {
        case .begin(let id,_): starts.append(id)
        case .release: releases.append((end-cut)/8)
        default: break
        }
      }
      print(mode, starts, "release ms", releases)
      guard starts == ["planesequence"] else { exit(6) }
      if mode == "gap" {
        guard releases.isEmpty else { exit(7) }
      } else {
        guard releases.count == 1, releases[0] > 0,
          releases[0] <= (mode == "silence" ? 3350 : 5350) else { exit(8) }
      }
    }
  }
  static func main() throws {
    let root = URL(fileURLWithPath: ".local")
    let clips = try Clip.read(root)
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    if !CommandLine.arguments.contains("--baseline") { try checkContinuity(matcher, root) }
    guard let out = HAL.value(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0)), out != 0
    else { throw Failure("No output") }
    for i in [501,502] {
      let s = Session(root, clips, matcher)
      var result = ""
      var events = [String]()
      let reference = try AVAudioFile(forReading: root.appendingPathComponent("movies/planesequence.ru.wav"))
      let audio = AVAudioPCMBuffer(pcmFormat: reference.processingFormat, frameCapacity: AVAudioFrameCount(reference.length))!
      try reference.read(into: audio)
      var clockZero: Double?
      var captured = [(Double, [Float])]()
      s.engine.mainMixerNode.outputVolume = 0
      s.onEnd = { result = $0 }
      s.onHit = { [weak s] id, start in
        guard let s, let f = s.demo else { return }
        if start { events.append(id) }
        print(i, start ? "PLAY" : "END", id, Double(f.framePosition)/48000, ProcessInfo.processInfo.systemUptime - s.startTime)
        fflush(stdout)
      }
      try s.start(source: nil, test: i, output: out)
      s.voice.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, when in
        guard when.isHostTimeValid, let data = buffer.floatChannelData?[0] else { return }
        let stamp = AVAudioTime.seconds(forHostTime: when.hostTime)
        let samples = Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
        DispatchQueue.main.async {
          guard let zero = clockZero else { return }
          if (12.6...13.6).contains(stamp - zero) || (24...25).contains(stamp - zero) {
            captured.append((stamp - zero, samples))
          }
        }
      }
      while result.isEmpty && ProcessInfo.processInfo.systemUptime - s.startTime < 65 {
        if clockZero == nil, let time = s.original.lastRenderTime, time.isHostTimeValid,
           let played = s.original.playerTime(forNodeTime: time), played.sampleTime > 0 {
          clockZero = AVAudioTime.seconds(forHostTime: time.hostTime) - Double(played.sampleTime)/played.sampleRate
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
      }
      print(i, result, s.demo!.framePosition, s.demo!.length)
      guard result == "Тест завершён", s.demo!.framePosition == s.demo!.length else { exit(1) }
      s.voice.removeTap(onBus: 0)
      s.stop()
      if events.first == "planesequence" {
        guard events.count == 1 else { exit(2) }
        for start in [12.6, 24.0] {
          guard let (t, x) = captured.first(where: { $0.0 >= start && $0.0 < start + 1 }) else { exit(3) }
          let n = min(x.count, 2048)
          let ref = audio.floatChannelData![0] + Int((t * 44100).rounded())
          var best: Float = 0
          var shift = 0
          for delta in -8820...8820 {
            let y = UnsafeBufferPointer(start: ref + delta, count: n)
            let score = vDSP.dot(x.prefix(n), y) / sqrt(vDSP.sumOfSquares(x.prefix(n)) * vDSP.sumOfSquares(y))
            if score > best { best = score; shift = delta }
          }
          print(i, "time", t, "lag ms", -Double(shift)/44.1, "correlation", best)
          guard best > 0.95, abs(shift) < 2205 else { exit(4) }
        }
      } else if !CommandLine.arguments.contains("--baseline") { exit(5) }
      guard !s.engine.isRunning, !s.voice.isPlaying else { exit(1) }
    }
  }
}
