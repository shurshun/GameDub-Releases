import AVFoundation
import Accelerate

@main enum BankCheck {
  static func main() throws {
    let base = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
    let home = URL(fileURLWithPath:FileManager.default.currentDirectoryPath,isDirectory:true)
    let pack = try GamePack(base)
    let p = try pack.load()
    let files = try FileManager.default.contentsOfDirectory(at:URL(fileURLWithPath:CommandLine.arguments[2]),includingPropertiesForKeys:nil)
      .filter{$0.pathExtension=="wav"}.sorted{$0.path<$1.path}
    var seed:UInt64=457, times=[Double](), decoded=0
    func random() -> Float {
      seed=seed &* 6364136223846793005 &+ 1
      return Float(seed>>40)/8388608-1
    }
    func read(_ url:URL) throws -> [Float] {
      let file = try AVAudioFile(forReading:url)
      let buf = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:AVAudioFrameCount(file.length))!
      try file.read(into:buf)
      var dm=Downmix()
      return dm.push(buf)
    }
    let background = CommandLine.arguments.count>3 ? try read(URL(fileURLWithPath:CommandLine.arguments[3])) : []
    for mode in 0...(background.isEmpty ? 2 : 3) {
      var results=[Double](), wrong=0
      for url in files {
        let id = Int(url.deletingPathExtension().lastPathComponent)!
        let a = try read(url)
        let gain = vDSP.rootMeanSquare(a)
        let lead = 801+(id*17)%319
        var x=[Float](repeating:0,count:lead)+a.prefix(32000)+[Float](repeating:0,count:2400)
        if mode==1 || mode==2 {
          for j in x.indices { x[j] = (mode==1 ? x[j] : 0)+random()*gain*0.55 }
        }
        if mode==3 {
          let scale = gain/max(0.00001,vDSP.rootMeanSquare(background))
          for j in x.indices { x[j]+=background[(j+id*19)%background.count]*scale }
        }
        for t in stride(from:4800,through:x.count,by:960) {
          let before=ProcessInfo.processInfo.systemUptime
          let hit=p.matcher.find(Array(x[max(0,t-9600)..<t]))
          times.append((ProcessInfo.processInfo.systemUptime-before)*1000)
          if let hit {
            if mode != 2 && hit.index==id { results.append(Double(t-lead)/8000) }
            else { wrong+=1; if wrong<=4 { print("false",mode,id,hit.index,hit.votes) } }
            break
          }
        }
        if mode==0 && decoded<12, let bank=p.tracks.compressed {
          let f=try GamePack.unpack(bank,offset:p.clips[id].ru,end:id+1<p.clips.count ? p.clips[id+1].ru : nil,home:home)
          let b=AVAudioPCMBuffer(pcmFormat:f.processingFormat,frameCapacity:AVAudioFrameCount(f.length))!
          try f.read(into:b)
          guard b.frameLength>0 else { throw Failure("empty output") }
          decoded+=1
        }
      }
      results.sort()
      print("mode",mode,"correct",results.count,"of",files.count,"false",wrong,"median",results.isEmpty ? 0:results[results.count/2])
    }
    times.sort()
    print("decoded",decoded,"windows",times.count,"p95ms",times[95*times.count/100])
  }
}
