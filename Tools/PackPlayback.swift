import AVFoundation
import Accelerate
import Darwin

// Same signal path as the app. Compare timestamps at the two player nodes.
@main struct PackPlayback {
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
    let home = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
    let folder = home.appendingPathComponent(CommandLine.arguments[1])
    let (clips,matcher,pack) = try GamePack(folder).load()
    guard let out = HAL.outputs().first(where: { $0.name == "MacBook Pro Speakers" }) else { throw Failure("No speakers") }
    let paced = CommandLine.arguments.contains("--paced")
    var failures = 0
    for noisy in [false,true] {
      for id in [90,89,109,121,137] {
        let clean = folder.appendingPathComponent("source/1/\(id).wav")
        let file = noisy ? folder.appendingPathComponent("tests/1/\(id).wav") : clean
        let onset = try startOfLine(clean)+(noisy ? 1.2 : 0)
        let s = Session(folder,clips,matcher)
        s.dialoguePack = pack
        let marks = Onsets()
        let name = (noisy ? "sea-" : "clean-") + String(id)
        let expected = clips.first { $0.bank=="1" && $0.en==id }!.id
        var end="", hits=[String](), finished=[String]()
        s.onEnd = { end = $0 }
        s.onHit = { title, playing in
          if playing { hits.append(title) } else { finished.append(title) }
        }
        s.originalLevel = 0.48
        s.duckLevel = 0.10
        s.voice.volume = 0.90
        s.engine.mainMixerNode.outputVolume = 0
        let input = try AVAudioFile(forReading:file)
        try s.start(source:nil,test:id,output:out.id,remoteFormat:paced ? input.processingFormat : nil,testURL:file)
        s.original.installTap(onBus:0,bufferSize:512,format:nil) { b,t in marks.mark(b,t,original:true) }
        s.dialogueBus.installTap(onBus:0,bufferSize:512,format:nil) { b,t in marks.mark(b,t,original:false) }
        // A live source cannot deliver samples in advance like the local file player.
        var sent = 0, accepted = 0
        let epoch = AVAudioTime.seconds(forHostTime:mach_absolute_time())
        if paced {
          let hz = input.processingFormat.sampleRate
          let frames = AVAudioFrameCount(hz * 0.01)
          while end.isEmpty && Double(input.framePosition)/hz < onset + 1.5 && input.framePosition < input.length {
            let block = AVAudioPCMBuffer(pcmFormat:input.processingFormat,frameCapacity:frames)!
            try input.read(into:block)
            let due = epoch + Double(input.framePosition)/hz
            let wait = due - AVAudioTime.seconds(forHostTime:mach_absolute_time())
            if wait > 0 { RunLoop.main.run(until:Date().addingTimeInterval(wait)) }
            sent += 1
            s.enqueue(block) { accepted += 1 }
          }
          RunLoop.main.run(until:Date().addingTimeInterval(0.15))
        } else {
          while end.isEmpty && ProcessInfo.processInfo.systemUptime-s.startTime < 55 {
            RunLoop.main.run(until:Date().addingTimeInterval(0.02))
          }
        }
        s.original.removeTap(onBus:0)
        s.dialogueBus.removeTap(onBus:0)
        s.stop()
        marks.lock.lock()
        let delay = (marks.voiceTime ?? 0)-(paced ? epoch : (marks.originalTime ?? 0))-onset
        let audible = marks.voiceTime != nil && marks.originalTime != nil
        marks.lock.unlock()
        let ok = audible && hits == [expected] && (paced ? sent == accepted : finished == hits) && s.lastDialogueURL == pack.tracks[expected] && s.lastDialogueURL != nil && (paced ? end.isEmpty : end == "Тест завершён") && !s.engine.isRunning && !s.voice.isPlaying
        print(name,delay,onset,hits.count,ok,hits.joined(separator:","),end)
        fflush(stdout)
        if !ok { failures += 1 }
        RunLoop.main.run(until:Date().addingTimeInterval(0.3))
      }
    }
    if failures != 0 { exit(1) }
  }
}
