import AVFoundation
@main enum Probe {
 static func main() throws {
  let p=try GamePack(URL(fileURLWithPath:CommandLine.arguments[1])).load()
  let urls=try FileManager.default.contentsOfDirectory(at:URL(fileURLWithPath:CommandLine.arguments[2]),includingPropertiesForKeys:nil).filter{$0.pathExtension=="wav"}
  var n=0
  for url in urls {
   let f=try AVAudioFile(forReading:url)
   let b=AVAudioPCMBuffer(pcmFormat:f.processingFormat,frameCapacity:AVAudioFrameCount(f.length))!
   try f.read(into:b)
   var dm=Downmix()
   let x=[Float](repeating:0,count:880)+dm.push(b)+[Float](repeating:0,count:2400)
   for t in stride(from:4800,through:x.count,by:960) {
    if let hit=p.matcher.find(Array(x[max(0,t-9600)..<t])) {
     print(url.lastPathComponent,hit.index,hit.votes)
     n+=1;break
    }
   }
  }
  print("total",urls.count,"hits",n)
 }
}
