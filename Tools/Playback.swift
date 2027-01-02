import AVFoundation
import Accelerate

@main struct Playback {
  static func main() throws {
    let root = URL(fileURLWithPath: "GameVoice.app/Contents/Resources/Library")
    let clips = try Clip.read(root)
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    guard let out = HAL.value(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0)), out != 0
    else { throw Failure("No output") }
    for i in [90, 121, 109, 89, 137] {
      let s = Session(root, clips, matcher)
      var hits = [String]()
      var result = ""
      var peak: Float = 0
      var first = 0.0
      s.engine.mainMixerNode.outputVolume = 0
      s.onEnd = { result = $0 }
      s.onHit = { id, start in if start { hits.append(id) } }
      try s.start(source: nil, test: i, output: out)
      s.dialogueBus.installTap(onBus: 0, bufferSize: 512, format: nil) { buf, _ in
        if let channel = buf.floatChannelData?[0] {
          let p = vDSP.maximumMagnitude(
            UnsafeBufferPointer(start: channel, count: Int(buf.frameLength)))
          DispatchQueue.main.async {
            if p > 0.012 && first == 0 {
              first = ProcessInfo.processInfo.systemUptime - s.startTime - 1.2
            }
            peak = max(peak, p)
          }
        }
      }
      var low: Float = 1
      while result.isEmpty && ProcessInfo.processInfo.systemUptime - s.startTime < 35 {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        low = min(low, s.original.volume)
        if i == 109 && peak > 0.03 && low < 0.24 { break }
      }
      let last = s.original.volume
      s.dialogueBus.removeTap(onBus: 0)
      s.stop()
      print(i, hits, result, peak, low, last, first, s.engine.isRunning, s.voice.isPlaying)
      guard i == 109 || (result == "Тест завершён" && last > 0.68),
        hits == [clips.first(where: { $0.bank == "1" && $0.en == i })!.id], low < 0.24, peak > 0.03,
        !s.engine.isRunning, !s.voice.isPlaying
      else { exit(1) }
    }
  }
}
