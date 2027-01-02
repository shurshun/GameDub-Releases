import AVFoundation
import Accelerate

@main enum Run {
  static func main() throws {
    var failed = 0
    for bg in [false, true] {
      let root = URL(
        fileURLWithPath: CommandLine.arguments[1] + "/" + (bg ? "BG3-NeuroDub" : "BioShock-Classic")
      )
      let (clips, m, pack) = try GamePack(root).load(
        playbackHome: URL(fileURLWithPath: CommandLine.arguments[2]))
      func get(_ id: Int) throws -> (Int, [Float]) {
        let bank = bg ? "Voice" : "1"
        let ix = clips.firstIndex { $0.bank == bank && $0.en == id }!
        let f = try AVAudioFile(forReading: root.appendingPathComponent("source/\(bank)/\(id).wav"))
        let b = AVAudioPCMBuffer(
          pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length))!
        try f.read(into: b)
        var mix = Downmix()
        let x = mix.push(b)
        return (ix, x.map { $0 * 0.45 / vDSP.maximumMagnitude(x) })
      }
      for (a, b)
        in (bg ? [(0, 1000), (2000, 3000), (6000, 7000)] : [(90, 89), (109, 121), (137, 90)])
      {
        let (i, x) = try get(a)
        let (j, y) = try get(b)
        for delay in [0, 250, 500, 1000] {
          let d = delay * 8
          var signal = [Float](repeating: 0, count: min(48000, max(x.count, d + y.count)))
          for k in signal.indices {
            signal[k] = (k < x.count ? x[k] : 0) + (k >= d && k - d < y.count ? y[k - d] : 0)
          }
          // A second catalog ID resolving to the same recording.
          let alias = Clip(bank:clips[i].bank,id:"test.alias",en:clips[i].en,ru:clips[i].ru)
          let session = Session(root, clips + [alias,clips[i+1]], m)
          session.dialoguePack = pack
          if !bg {
            var tracks = pack.tracks
            tracks[alias.id] = tracks[clips[i].id]
            session.dialoguePack = DialoguePack(tracks:tracks)
          }
          session.playbackHome = URL(fileURLWithPath: CommandLine.arguments[2])
          let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
          let engine = session.engine
          try engine.enableManualRenderingMode(.offline, format: fmt, maximumFrameCount: 2048)
          engine.attach(session.voice)
          engine.connect(session.voice, to: engine.mainMixerNode, format: fmt)
          engine.attach(session.assistant)
          engine.connect(session.assistant, to: engine.mainMixerNode, format: TranslationPCM.format)
          engine.attach(session.original)
          engine.connect(session.original, to: engine.mainMixerNode, format: fmt)
          session.connectLines()
          session.voiceLevel = 1
          try engine.start()
          let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 2048)!
          var hits = [Int: Int]()
          var fullCount = 0
          var tracker = MovieTracker()
          var starts = [String: Int]()
          var ends = [String: Int]()
          var active = 0
          var maximum = 0
          var duplicates = 0
          var peak: Float = 0
          session.onEnd = { print("FAIL", $0) }
          session.onHit = { id, on in
            let t = Int(engine.manualRenderingSampleTime) * 1000 / 44100
            if on {
              if starts[id] != nil { duplicates += 1 }
              starts[id] = t
              active += 1
              maximum = max(active, maximum)
            } else {
              ends[id] = t
              active -= 1
              precondition(session.speaking == (active > 0))
            }
          }
          func render() throws {
            session.updateBalance()
            let result = try engine.renderOffline(1764, to: buf)
            if result == .success {
              peak = max(
                peak,
                vDSP.maximumMagnitude(
                  UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
              )
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.001))
          }

          for t in stride(from: 320, through: signal.count, by: 320) {
            try render()
            fullCount += 320
            guard t >= (bg ? 1920 : 1280) else { continue }
            let full = fullCount >= 960 && t >= 4800
            if full { fullCount %= 960 }
            let window = Array(signal[max(0, t - 9600)..<t])
            guard case .dialogue = tracker.update(m, window, end: t, full: full) else { continue }
            let found = m.dialogues(window, full: full)
            for h in found {
              session.play(h, Double(t) / 8000, window.count, independent: bg && found.count > 1)
            }
            let deadline = Date().addingTimeInterval(1)
            while !session.decoding.isEmpty && Date() < deadline {
              RunLoop.main.run(until: Date().addingTimeInterval(0.002))
            }
            for h in found where hits[h.index] == nil { hits[h.index] = t / 8 }
          }
          RunLoop.main.run(until: Date().addingTimeInterval(0.12))
          for _ in 0..<2500 where active > 0 { try render() }
          let expected = [clips[i].id, clips[j].id]
          let ok =
            Set(starts.keys) == Set(expected) && Set(ends.keys) == Set(expected) && duplicates == 0
            && maximum == 2 && peak > 0
          print(
            bg ? "BG" : "BS", a, b, delay, hits[i] ?? -1, hits[j].map { $0 - delay } ?? -1,
            hits.keys.filter { $0 != i && $0 != j }, ok ? "PASS" : "FAIL", starts.count, ends.count,
            maximum, duplicates, peak, expected.map { starts[$0] ?? -1 },
            expected.map { ends[$0] ?? -1 })
          if !ok || hits.keys.contains(where: { $0 != i && $0 != j }) { failed += 1 }
          if delay == 0 && ok {
            var sequence = [String]()
            session.onHit = { id, on in if on { sequence.append(id) } }
            // The initial pair is finished. Start A after B, or B after A.
            let last = starts[clips[i].id]! > starts[clips[j].id]! ? i : j
            func fire(_ index:Int,_ time:Double) throws {
              session.play(Hit(index:index,votes:100,offset:0),time,320,independent:true)
              let deadline = Date().addingTimeInterval(2)
              while !session.decoding.isEmpty && Date() < deadline {
                RunLoop.main.run(until:Date().addingTimeInterval(0.002))
              }
            }
            func drain() throws {
              for _ in 0..<2500 where session.speaking { try render() }
              precondition(!session.speaking)
            }
            try fire(last,400)
            if last == i { try fire(j,800); try drain() }
            try fire(i,1200)
            try fire(i,1201)
            try fire(clips.count,1202)
            try drain()
            try fire(i,1600)
            try fire(clips.count,2000)
            try fire(j,2400)
            try drain()
            try fire(i,2800)
            try drain()
            let wanted = (last == i ? [clips[j].id] : []) + [clips[i].id,clips[j].id,clips[i].id]
            print("repeat",bg ? "BG" : "BS",a,b,sequence == wanted ? "PASS" : "FAIL")
            if sequence != wanted { failed += 1 }
          }
          session.stop()

        }
      }
      if bg && CommandLine.arguments.count > 3 {
        var count = 0
        var wrong = 0
        let dir = URL(fileURLWithPath: CommandLine.arguments[3])
        for url in try FileManager.default.contentsOfDirectory(
          at: dir, includingPropertiesForKeys: nil) where url.pathExtension == "wav"
        {
          let file = try AVAudioFile(forReading: url)
          let buf = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
          try file.read(into: buf)
          var down = Downmix()
          let x = down.push(buf)
          count += 1
          for t in stride(from: 4800, through: x.count, by: 960) {
            if !m.dialogues(Array(x[max(0, t - 9600)..<t]), full: true).isEmpty {
              wrong += 1
              break
            }
          }
        }
        print("original-only", count, "false", wrong)
        failed += wrong
      }
    }
    if failed > 0 { exit(1) }
  }
}
