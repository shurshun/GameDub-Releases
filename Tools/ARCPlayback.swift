import AVFoundation

@main struct ARCPlayback {
  static func main() throws {
    let root = URL(fileURLWithPath:"GameVoice.app/Contents/Resources/Library")
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    let clips = try Clip.read(root)
    for mode in CommandLine.arguments.dropFirst() {
      let s = Session(root,clips,matcher)
      var events = [String]()
      var end = ""
      s.onHit = { id, active in events.append((active ? "+" : "-") + id) }
      s.onEnd = { end = $0 }
      s.originalLevel = 0.45
      s.voice.volume = 0.5
      s.duckLevel = 0.1
      try s.start(source:nil,test:90,output:ARCOutput.id)
      var low:Float = 1
      var broken = false
      var next = 0
      while end.isEmpty {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let t = ProcessInfo.processInfo.systemUptime-s.startTime
        if Int(t) >= next {
          print(mode, next, s.arcStatus ?? "-", s.original.volume,events)
          fflush(stdout)
          next += 1
        }
        low = min(low,s.original.volume)
        if t > 3 && mode == "stop" { break }
        if t > 3 && mode == "loss" && !broken {
          broken = true
          // Leave SSH open while deliberately starving the receiver.
          Thread.sleep(forTimeInterval:2.0)
        }
        if t > 13 { break }
      }
      print(mode, end, events, low, s.original.volume)
      let restored = s.original.volume > 0.35
      s.stop()
      s.stop()
      guard !s.engine.isRunning, !s.voice.isPlaying, s.arcStatus == nil,
        low < 0.15, events.first == "+vo_R_1_At_FitIn" else {exit(1)}
      switch mode {
      case "loss": guard broken, end.hasPrefix("LG") else {exit(2)}
      case "stop": guard end.isEmpty else {exit(3)}
      case "demo": guard end == "Тест завершён",restored,events == ["+vo_R_1_At_FitIn","-vo_R_1_At_FitIn"] else {exit(4)}
      default: exit(5)
      }
    }
  }
}
