import AVFoundation

// Replay the same 40 ms scan grid used in Session, including movie suppression.
@main enum BioCheck {
  static func read(_ url: URL) throws -> [Float] {
    let f = try AVAudioFile(forReading: url)
    guard f.length > 0 else { throw Failure("Empty input") }
    let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
    try f.read(into: b)
    var mix = Downmix()
    return mix.push(b)
  }
  static func main() throws {
    let args = CommandLine.arguments
    let root = URL(fileURLWithPath: args[1])
    let (clips, matcher, _) = try GamePack(root).load()
    var times = [Double]()
    func scan(_ name: String, _ x: [Float], _ expected: Int? = nil, limit: Bool = false) {
      var movies = MovieTracker(), seen = [Int: Int]()
      for t in stride(from: 1280, through: x.count, by: 320) {
        let a = max(0, t-9600), w = Array(x[a..<t]), full = t >= 4800 && t % 960 == 0
        let start = ProcessInfo.processInfo.systemUptime
        guard case .dialogue = movies.update(matcher, w, end:t, full:full) else { continue }
        let h = matcher.find(w,full:full)
        times.append((ProcessInfo.processInfo.systemUptime-start)*1000)
        guard let h else { continue }
        let onset = a - h.offset*160
        if abs((seen[h.index] ?? -999999) - onset) > 5200 {
          print(name, t/8, clips[h.index].id, h.votes, onset/8, expected.map { $0 == h.index ? "correct":"wrong" } ?? "candidate")
          seen[h.index] = onset
          if limit { return }
        }
      }
      if seen.isEmpty { print(name, "none") }
    }
    for kind in ["source","tests"] {
      for id in [90,89,109,121,137] {
        let i = clips.firstIndex { $0.bank == "1" && $0.en == id }!
        scan("\(kind)-\(id)",try read(root.appendingPathComponent("\(kind)/1/\(id).wav")),i)
      }
    }
    scan("xbox",try read(URL(fileURLWithPath:args[2])))
    scan("ocean",try read(URL(fileURLWithPath:args[3])))
    var seed:UInt64 = 457
    scan("noise",(0..<240000).map { _ in
      seed = seed &* 6364136223846793005 &+ 1
      return Float(seed>>40)/83886080-0.1
    })
    times.sort()
    print("windows",times.count,"p95ms",times[times.count*95/100])
    for i in clips.indices where i % 16 == 0 {
      let c = clips[i]
      let x = try read(root.appendingPathComponent("source/\(c.bank)/\(c.en).wav"))
      scan("sample-\(i)",Array(x.prefix(16000)),i,limit:true)
    }
  }
}
