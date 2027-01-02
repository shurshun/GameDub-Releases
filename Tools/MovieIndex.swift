import AVFoundation

@main struct MovieIndex {
  static func main() throws {
    let root = URL(fileURLWithPath: ".local")
    let folder = root.appendingPathComponent("movies")
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
      .filter { $0.hasSuffix(".en.wav") }.sorted().map { String($0.dropLast(7)) }
    let index = Landmarks(count: 32, width: 10000)
    precondition((1...32).contains(names.count))
    for (i, name) in names.enumerated() {
      let en = try AVAudioFile(forReading: folder.appendingPathComponent(name + ".en.wav"))
      let ru = try AVAudioFile(forReading: folder.appendingPathComponent(name + ".ru.wav"))
      let duration = Double(en.length)/en.processingFormat.sampleRate
      print(name, duration, Double(ru.length)/44100 - duration)
      guard duration < 189, abs(Double(ru.length)/44100 - duration) < 0.25 else { throw CocoaError(.fileReadCorruptFile) }
      let buffer = AVAudioPCMBuffer(pcmFormat: en.processingFormat, frameCapacity: AVAudioFrameCount(en.length))!
      try en.read(into: buffer)
      var mono = Downmix()
      index.add(mono.push(buffer), index: i)
    }
    let durations = try Clip.read(root).map { clip in
      let file = try AVAudioFile(forReading: clip.url(root, true))
      return Double(file.length)/file.processingFormat.sampleRate
    }
    try JSONEncoder().encode(durations).write(to: root.appendingPathComponent("durations.json"))
    try JSONEncoder().encode(names).write(to: root.appendingPathComponent("movies.json"))
    try index.save(root.appendingPathComponent("movies.idx"))
  }
}
