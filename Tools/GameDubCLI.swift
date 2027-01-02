import AVFoundation
import Accelerate

@main struct GameDubCLI {
  static func samples(_ url: URL) throws -> [Float] {
    let file = try GamePack.open(url)
    guard let buf = AVAudioPCMBuffer(pcmFormat:file.processingFormat,frameCapacity:16384) else { throw Failure("Нет памяти для WAV") }
    var down = Downmix(), output = [Float]()
    while file.framePosition < file.length {
      try file.read(into:buf,frameCount:buf.frameCapacity)
      guard buf.frameLength > 0 else { throw Failure("Неполный WAV") }
      output += down.push(buf)
    }
    guard output.count >= 1920, output.allSatisfy({$0.isFinite && abs($0)<=16}),
          vDSP.maximumMagnitude(output) > 0.001 else { throw Failure("Пустой или слишком короткий WAV · "+url.path) }
    return output
  }
  static func build(_ pack:GamePack) throws {
    let rows = try pack.catalog()
    let fm = FileManager.default
    let index = pack.folder.appendingPathComponent("index")
    guard !fm.fileExists(atPath:index.path) else { throw Failure("index уже существует. Для новой сборки перенеси старую папку index в резервную копию") }
    let temp = pack.folder.appendingPathComponent(".build-"+UUID().uuidString)
    try fm.createDirectory(at:temp,withIntermediateDirectories:false)
    defer { if fm.fileExists(atPath:temp.path) { try? fm.removeItem(at:temp) } }
    let matcher = Matcher()
    var durations = [Double]()
    for (i,c) in rows.enumerated() {
      let pcm = try samples(pack.audio(c,"source"))
      _ = try samples(pack.audio(c,"voice"))
      matcher.add(pcm,index:i)
      durations.append(Double(pcm.count)/8000)
    }
    try matcher.save(temp.appendingPathComponent("voices.idx"))
    try JSONEncoder().encode(durations).write(to:temp.appendingPathComponent("durations.json"))
    try fm.copyItem(at:pack.folder.appendingPathComponent("catalog.json"),to:temp.appendingPathComponent("catalog.json"))
    try fm.moveItem(at:temp,to:index)
  }
  static func run() throws {
    let args = CommandLine.arguments
    guard args.count==3, ["build","validate","test"].contains(args[1]) else {
      throw Failure("gamedub build|validate|test <папка>")
    }
    let pack = try GamePack(URL(fileURLWithPath:args[2],isDirectory:true))
    if args[1]=="build" {
      guard pack.info.format==1 else { throw Failure("Для сжатого банка нужен BankBuild") }
      try build(pack)
    }
    let p = try pack.load()
    print(pack.info.game,pack.title,p.clips.count,"OK")
    if args[1]=="test" {
      var failed=0, tested=0
      let demos = pack.info.format==2 ? Set(try FileManager.default.contentsOfDirectory(atPath:pack.folder.appendingPathComponent("source/Voice").path)) : Set<String>()
      for (i,c) in p.clips.enumerated() {
        if pack.info.format==2 && !demos.contains("\(i).wav") { continue }
        tested+=1
        let x = try samples(pack.audio(c,"source"))
        var first: Hit?
        for n in stride(from:1920,through:x.count,by:320) {
          let w=Array(x[max(0,n-9600)..<n])
          if let hit=p.matcher.find(w,full:n>=4800 && n%960==0) { first=hit; break }
        }
        if first?.index != i { failed += 1; print("MISS",c.id,first.map {p.clips[$0.index].id} ?? "—") }
      }
      guard tested>0 else { throw Failure("Нет тестовых записей") }
      print("Распознано",tested-failed,"из",tested)
      if failed>0 { throw Failure("Проверь неоднозначные записи") }
    }
  }
  static func main() {
    do { try run() } catch { FileHandle.standardError.write(Data((error.localizedDescription+"\n").utf8)); exit(1) }
  }
}
