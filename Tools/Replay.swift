import AVFoundation
import Accelerate

@main struct Replay {
  static func main() throws {
    let m = Matcher()
    let root = URL(fileURLWithPath: ".local")
    try m.load(root.appendingPathComponent("voices.idx"))
    let clips = try Clip.read(root)
    for path in CommandLine.arguments.dropFirst() {
      let f = try AVAudioFile(forReading: URL(fileURLWithPath:path))
      guard f.length > 0 else { print("Empty or unfinished recording"); continue }
      let b = AVAudioPCMBuffer(pcmFormat:f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
      try f.read(into:b)
      var d = Downmix()
      let a = d.push(b)
      var previous = -1
      var tracker = MovieTracker()
      var line = ""
      var starts = 0
      for n in stride(from:1920,through:a.count,by:320) {
        let w = Array(a[max(0,n-9600)..<n])
        let full = n >= 4800 && n % 960 == 0
        let result = tracker.update(m, w, end:n, full:full)
        if full, let h = tracker.latest, previous != n/8000 {
          print("match ms",n/8,m.titles[h.index],h.votes,"origin ms",(n-w.count)/8-h.offset*20)
          previous = n/8000
        }
        switch result {
        case .dialogue:
          if let h = m.find(w,full:full), line != clips[h.index].id {
            line = clips[h.index].id
            print("line", n/8,line,h.votes)
          }
        case .begin(let name, let position):
          print("start", n/8,name,position)
          starts += 1
        case .release: print("release",n/8)
        case .hold: break
        }
      }
      print("duration",a.count/8,"starts",starts,"peak",vDSP.maximumMagnitude(a))
    }
  }
}
