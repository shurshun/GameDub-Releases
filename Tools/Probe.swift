import AVFoundation

@main struct Probe {
  static func main() throws {
    let root = URL(fileURLWithPath: ".local")
    let clips = try Clip.read(root)
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    let live = CommandLine.arguments.contains("--stream")
    for name in ["89", "90", "109", "121", "137", "ocean"] {
      let file = try AVAudioFile(forReading: root.appendingPathComponent(name + ".wav"))
      let buf = AVAudioPCMBuffer(
        pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
      try file.read(into: buf)
      var mono = Downmix()
      let samples = mono.push(buf)
      var results = [String: Int]()
      for n in stride(from: live ? 1920 : 4800, through: samples.count, by: live ? 320 : 960) {
        if let h = matcher.find(Array(samples[max(0, n - 9600)..<n]), full: !live || n % 960 == 0) {
          let id = clips[h.index].id
          if results[id] == nil { results[id] = n / 8 - 1200 }
        }
      }
      print(name, results)
    }
  }
}
