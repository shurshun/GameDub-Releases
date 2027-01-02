import AVFoundation
import Accelerate
import Darwin

// Same signal path as the app. Compare timestamps at the two player nodes.
@main struct LivePlayback {
  final class Onsets: @unchecked Sendable {
    let lock = NSLock()
    var voiceTime: Double?
    var originalTime: Double?
    func mark(_ b: AVAudioPCMBuffer, _ t: AVAudioTime, original: Bool) {
      guard t.isHostTimeValid, let x = b.floatChannelData?[0] else { return }
      var index = 0
      if original {
        guard let i = (0..<Int(b.frameLength)).first(where: { abs(x[$0]) > 0.00001 }) else { return }
        index = i
      }
      if !original {
        guard let i = (0..<Int(b.frameLength)).first(where: { abs(x[$0]) > 0.012 }) else { return }
        index = i
      }
      let stamp = AVAudioTime.seconds(forHostTime:t.hostTime)+Double(index)/b.format.sampleRate
      lock.lock()
      defer { lock.unlock() }
      if original && originalTime == nil { originalTime = stamp }
      if !original && voiceTime == nil { voiceTime = stamp }
    }
  }
  static func startOfLine(_ url:URL) throws -> Double {
    let file = try AVAudioFile(forReading:url)
    let rate = file.processingFormat.sampleRate
    let b = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(rate*0.02))!
    var hits = 0
    while file.framePosition < file.length {
      try file.read(into:b,frameCount:b.frameCapacity)
      let rms = vDSP.rootMeanSquare(UnsafeBufferPointer(start:b.floatChannelData![0], count:Int(b.frameLength)))
      hits = rms > 0.135 ? hits+1 : 0
      if hits >= 2 { return max(0,Double(file.framePosition)/rate-0.04) }
    }
    throw Failure("No speech")
  }
  static func main() throws {
    let apiKey = try TranslationKey.read()
    let home = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
    let root = home.appendingPathComponent(".local")
    let matcher = Matcher()
    try matcher.load(root.appendingPathComponent("voices.idx"))
    let clips = try Clip.read(root)
    guard let out = HAL.outputs().first(where: { $0.name == "MacBook Pro Speakers" }) else { throw Failure("No speakers") }
    let output = home.appendingPathComponent("Live-080")
    for noisy in [false,true] {
      for id in [90,89,109,121,137] {
        let clean = root.appendingPathComponent("en-wav/1/\(id).wav")
        let file = noisy ? root.appendingPathComponent("\(id).wav") : clean
        let onset = try startOfLine(clean)+(noisy ? 1.2 : 0)
        let s = Session(root,clips,matcher)
        let marks = Onsets()
        let name = (noisy ? "sea-" : "clean-") + String(id)
        if CommandLine.arguments.count > 1 && !CommandLine.arguments.contains(name) { continue }
        var pcm = Data()
        s.onBlock = { bytes,stages,speaker in
          if !stages.isEmpty {
            print("STAGES",name,speaker,stages)
            if !pcm.isEmpty { pcm.append(Data(repeating:0,count:9600)) }
          }
          pcm.append(bytes)
        }
        var end = "", count = 0
        s.onEnd = { end = $0 }
        s.onPhrase = { en,ru in print("PAIR",en,"|",ru); count += 1; fflush(stdout) }
        s.originalLevel = 0.48
        s.duckLevel = 0.10
        s.voice.volume = 0.90
        s.engine.mainMixerNode.outputVolume = 0
        print("BEGIN",noisy ? "sea":"clean",id,onset); fflush(stdout)
        let launch = ProcessInfo.processInfo.systemUptime
        try s.start(source:nil,test:id,output:out.id,translationKey:apiKey,testURL:file,localHome:home,liveAI:true)
        s.original.installTap(onBus:0,bufferSize:512,format:nil) { b,t in marks.mark(b,t,original:true) }
        s.voice.installTap(onBus:0,bufferSize:512,format:nil) { b,t in marks.mark(b,t,original:false) }
        var load = 0.0
        while end.isEmpty && ProcessInfo.processInfo.systemUptime-launch < 75 {
          RunLoop.main.run(until:Date().addingTimeInterval(0.02))
          if load == 0 && s.translatorReady { load = ProcessInfo.processInfo.systemUptime-launch }
        }
        s.original.removeTap(onBus:0)
        s.voice.removeTap(onBus:0)
        if let u = s.textUsage { print("USAGE",name,u.calls,u.input,u.cached,u.output,u.cost) }
        s.stop()
        marks.lock.lock()
        let latency = (marks.voiceTime ?? 0)-(marks.originalTime ?? 0)-onset
        print("RESULT",noisy ? "sea":"clean",id,"load",load,"delay",latency,"chunks",count,end); fflush(stdout)
        marks.lock.unlock()
        try pcm.write(to:output.appendingPathComponent(name+".pcm"))
        if end != "Тест завершён" { return }
        RunLoop.main.run(until:Date().addingTimeInterval(0.7))
      }
    }
  }
}
