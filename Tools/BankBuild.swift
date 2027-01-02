import Foundation
import Compression

// Input table: ordinal, offset in source archive, stored bytes, unpacked bytes.
// Only a batch of WEM files per worker is expanded at a time.
@main enum BankBuild {
  static let dir = URL(fileURLWithPath:FileManager.default.currentDirectoryPath)
  static let batch = 48
  static func run(_ jobs:[[Int]], _ base:Int, _ bank:URL, _ tmp:URL, _ fft:Spectrum) throws {
    let shard = dir.appendingPathComponent("frames/\(base)")
    if FileManager.default.fileExists(atPath:shard.path) { return }
    let source = try FileHandle(forReadingFrom:bank)
    defer { try? source.close() }
    var names = [String]()
    for i in base..<min(jobs.count,base+batch) {
      let j = jobs[i]
      guard j[0]==i, j[2]>0, j[2]<64000000, j[3]<64000000 else { throw Failure("bad job \(i)") }
      try source.seek(toOffset:UInt64(j[1]))
      var d = try source.read(upToCount:j[2]) ?? Data()
      if j[3]>0 {
        var bytes = [UInt8](repeating:0,count:j[3])
        let n = d.withUnsafeBytes { compression_decode_buffer(&bytes,j[3],$0.bindMemory(to:UInt8.self).baseAddress!,d.count,nil,COMPRESSION_LZ4_RAW) }
        guard n==j[3] else { throw Failure("LZ4 \(i)") }
        d = Data(bytes)
      }
      guard d.starts(with:[82,73,70,70]) else { throw Failure("no RIFF \(i)") }
      let url = tmp.appendingPathComponent("\(i-base).wem")
      try d.write(to:url)
      names.append(url.path)
    }
    let task = Process(), pipe = Pipe()
    task.executableURL = dir.deletingLastPathComponent().appendingPathComponent("vgmstream-cli")
    task.arguments = ["-D","2","-i","-p"]+names
    task.environment = ["DYLD_LIBRARY_PATH":dir.deletingLastPathComponent().appendingPathComponent("lib").path]
    task.standardOutput = pipe
    try task.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    guard task.terminationStatus==0 else { throw Failure("decoder \(base)") }
    var output = [UInt32]()
    try data.withUnsafeBytes { raw in
      var at = 0
      for i in base..<(base+names.count) {
        guard at+44<=raw.count, raw[at]==82 else { throw Failure("bad WAV \(i)") }
        let hz = Int(raw.loadUnaligned(fromByteOffset:at+24,as:UInt32.self))
        let channels = Int(raw.loadUnaligned(fromByteOffset:at+22,as:UInt16.self))
        let bytes = Int(raw.loadUnaligned(fromByteOffset:at+40,as:UInt32.self))
        guard raw[at+36]==100, raw[at+34]==16, (1...2).contains(channels), hz>=8000, at+44+bytes<=raw.count else { throw Failure("format \(i)") }
        if i%1000==0 || i<10 {
          try data.subdata(in:at..<(at+44+bytes)).write(to:dir.appendingPathComponent("samples/\(i).wav"))
        }
        at+=44
        let pcm = UnsafeRawBufferPointer(rebasing:raw[at..<(at+bytes)]).bindMemory(to:Int16.self)
        var x = [Float](), phase=0, total=0, count=0
        x.reserveCapacity(bytes/4)
        for t in stride(from:0,to:pcm.count,by:channels) {
          total += Int(pcm[t])
          if channels==2 { total += Int(pcm[t+1]) }
          count+=channels
          phase+=8000
          if phase>=hz {
            x.append(Float(total)/Float(count*32768))
            phase-=hz; total=0; count=0
          }
        }
        at+=bytes
        let frames = BankIndex.frames(x,fft)
        guard frames.count<=16384 else { throw Failure("long clip \(i)") }
        output.append(UInt32(x.count)); output.append(UInt32(frames.count)); output+=frames
      }
      guard at==raw.count else { throw Failure("trailing bytes") }
    }
    try output.withUnsafeBytes { try Data($0).write(to:shard,options:.atomic) }
  }
  static func main() throws {
    let args = CommandLine.arguments
    let jobs = try String(contentsOfFile:args[1],encoding:.utf8).split(separator:"\n").map { $0.split(separator:" ").map { Int($0)! } }
    let bank = URL(fileURLWithPath:args[2]), out = URL(fileURLWithPath:args[3])
    for name in ["frames","samples"] { try FileManager.default.createDirectory(atPath:name,withIntermediateDirectories:true) }
    let workers = 7
    DispatchQueue.concurrentPerform(iterations:workers) { worker in
      let fft = Spectrum()
      let tmp = dir.appendingPathComponent("temp-\(worker)")
      do {
        try FileManager.default.createDirectory(at:tmp,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:tmp)}
        for base in stride(from:worker*batch,to:jobs.count,by:workers*batch) {
          try autoreleasepool { try run(jobs,base,bank,tmp,fft) }
        }
      } catch { fputs("\(error)\n",stderr); exit(1) }
    }
    var frames = [UInt32](), starts:[UInt32]=[0], durations = [Double]()
    for base in stride(from:0,to:jobs.count,by:batch) {
      let data = try Data(contentsOf:dir.appendingPathComponent("frames/\(base)"))
      data.withUnsafeBytes { raw in
        let w = raw.bindMemory(to:UInt32.self)
        var i = 0
        while i<w.count {
          durations.append(Double(w[i])/8000)
          let end = i+2+Int(w[i+1])
          frames+=w[i+2..<end]; starts.append(UInt32(frames.count)); i=end
        }
      }
    }
    precondition(durations.count==jobs.count)
    var counts = [UInt32](repeating:0,count:BankIndex.bins+1)
    for id in jobs.indices {
      BankIndex.triples(frames[Int(starts[id])..<Int(starts[id+1])],query:false){ key,_ in counts[key]+=1 }
    }
    var sum:UInt32=0
    for i in counts.indices {
      let n=counts[i]
      counts[i]=sum
      if n<=BankIndex.limit { sum+=n }
    }
    var offsets=counts
    var values=[UInt32](repeating:0,count:Int(sum))
    for id in jobs.indices {
      BankIndex.triples(frames[Int(starts[id])..<Int(starts[id+1])],query:false){ key,j in
        if offsets[key]<counts[key+1] {
          values[Int(offsets[key])]=UInt32((id<<14)|j)
          offsets[key]+=1
        }
      }
    }
    let file = out.appendingPathComponent("bank.idx")
    try Data().write(to:file)
    let handle=try FileHandle(forWritingTo:file)
    for words in [[UInt32(0x32424447),UInt32(jobs.count)],starts,counts,frames,values] {
      try words.withUnsafeBytes { try handle.write(contentsOf:Data($0)) }
    }
    try handle.close()
    try JSONEncoder().encode(durations).write(to:out.appendingPathComponent("durations.json"))
    print("clips",jobs.count,"seconds",durations.reduce(0,+),"frames",frames.count,"triples",sum)
  }
}
