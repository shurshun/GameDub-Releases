import Foundation
import CryptoKit

enum VoiceRuntime {
  static let resources=Bundle.main.resourceURL ?? Bundle.main.bundleURL
  static let interpreter=resources.appending(path:"Runtime/bin/python3.12")
  static let detector=resources.appending(path:"Detector")
  static var present:Bool { FileManager.default.isExecutableFile(atPath:interpreter.path) }
}

struct VoiceCatalog:Codable,Sendable {
  struct Item:Codable,Sendable { let name:String;let size:Int64;let sha:String }
  let revision:String
  let files:[Item]
  var bytes:Int64 {files.reduce(0){$0+$1.size}}
  static func decode(_ data:Data) throws -> Self {
    let c=try JSONDecoder().decode(Self.self,from:data)
    guard c.revision.wholeMatch(of:#/[a-f0-9]{40}/#) != nil,
      c.files.map(\.name).sorted()==["config.json","model.safetensors","special_tokens_map.json","tokenizer.json","tokenizer_config.json"],
      c.files.allSatisfy({ (1...8_000_000_000).contains($0.size) && $0.sha.wholeMatch(of:#/[a-f0-9]{64}/#) != nil })
      else {throw Failure("Неверный каталог VoxCPM2")}
    return c
  }
  static func builtIn() throws -> Self {
    try decode(Data(contentsOf:VoiceRuntime.resources.appending(path:"VoxCPM2.json")))
  }
}

struct VoiceStore:Sendable {
  let root:URL
  let catalog:VoiceCatalog
  var folder:URL {root.appending(path:"vox-"+catalog.revision)}
  var staging:URL {root.appending(path:".partial-"+catalog.revision)}
  var model:URL {folder.appending(path:"model")}
  var free:Int64 { (try? root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity).map(Int64.init) ?? 0 }
  static func size(_ url:URL) -> Int64 {
    guard let v=try? url.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),v.isRegularFile==true,v.isSymbolicLink != true else {return 0}
    return Int64(v.fileSize ?? 0)
  }
  var partial:Int64 { catalog.files.reduce(0){$0+min($1.size,Self.size(staging.appending(path:"model/"+$1.name)))} }
  func valid(_ url:URL,_ file:VoiceCatalog.Item) throws -> Bool {
    guard Self.size(url)==file.size else {return false}
    let input=try FileHandle(forReadingFrom:url)
    defer {try? input.close()}
    var h=SHA256()
    while let block=try input.read(upToCount:4*1024*1024),!block.isEmpty {
      try Task.checkCancellation()
      h.update(data:block)
    }
    return h.finalize().map{String(format:"%02x",$0)}.joined()==file.sha
  }
  func verify(_ dir:URL) throws {
    for f in catalog.files {
      guard try valid(dir.appending(path:f.name),f) else {throw Failure("Проверка SHA-256 не пройдена · "+f.name)}
    }
  }
  func chunk(_ f:VoiceCatalog.Item,offset:Int64,length:Int64) async throws -> Data {
    let last=min(offset+length,f.size)-1
    var req=URLRequest(url:URL(string:"https://huggingface.co/mlx-community/VoxCPM2-8bit/resolve/"+catalog.revision+"/"+f.name)!,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:90)
    if last+1 != f.size || offset>0 {req.setValue("bytes=\(offset)-\(last)",forHTTPHeaderField:"Range")}
    req.setValue("identity",forHTTPHeaderField:"Accept-Encoding")
    let (url,response)=try await URLSession.shared.download(for:req)
    defer {try? FileManager.default.removeItem(at:url)}
    guard let http=response as? HTTPURLResponse,http.url?.scheme=="https",
      (http.statusCode==206 && http.value(forHTTPHeaderField:"Content-Range")=="bytes \(offset)-\(last)/\(f.size)" ||
        http.statusCode==200 && offset==0 && last+1==f.size),
      Self.size(url)==last-offset+1 else {throw Failure("Сервер не вернул нужную часть "+f.name+". Повтори загрузку.")}
    return try Data(contentsOf:url)
  }
  func install(from local:URL?=nil,progress:@Sendable (Int64)->Void) async throws {
    let fm=FileManager.default
    let dir=staging.appending(path:"model")
    try fm.createDirectory(at:dir,withIntermediateDirectories:true)
    guard dir.resolvingSymlinksInPath().path==dir.standardizedFileURL.path else {throw Failure("Проверь папку моделей")}
    if local==nil && free<catalog.bytes-partial+128*1024*1024 {throw Failure("Недостаточно места для VoxCPM2")}
    var done:Int64=0
    for f in catalog.files {
      try Task.checkCancellation()
      let url=dir.appending(path:f.name)
      if let local {
        let source=local.appending(path:f.name)
        guard Self.size(source)==f.size else {throw Failure("В папке отсутствует "+f.name)}
        if fm.fileExists(atPath:url.path) {try fm.removeItem(at:url)}
        if clonefile(source.path,url.path,UInt32(CLONE_NOFOLLOW)) != 0 {try fm.copyItem(at:source,to:url)}
      } else {
        if !fm.fileExists(atPath:url.path) {try Data().write(to:url,options:.withoutOverwriting)}
        guard url.resolvingSymlinksInPath().path==url.path else {throw Failure("Неверный путь загрузки")}
        let handle=try FileHandle(forWritingTo:url)
        defer {try? handle.close()}
        var offset=Int64(try handle.seekToEnd())
        if offset>f.size {try handle.truncate(atOffset:0);offset=0}
        progress(done+offset)
        while offset<f.size {
          try Task.checkCancellation()
          let data=try await chunk(f,offset:offset,length:8*1024*1024)
          try Task.checkCancellation()
          try handle.write(contentsOf:data)
          offset+=Int64(data.count)
          progress(done+offset)
        }
      }
      guard try valid(url,f) else {
        try fm.removeItem(at:url)
        throw Failure("Неверная контрольная сумма · "+f.name+". Повтори установку.")
      }
      done+=f.size
      progress(done)
    }
    try Task.checkCancellation()
    if fm.fileExists(atPath:folder.path) {
      if renamex_np(staging.path,folder.path,UInt32(RENAME_SWAP)) != 0 {throw Failure("Не удалось заменить модель")}
      try? fm.removeItem(at:staging)
    } else {try fm.moveItem(at:staging,to:folder)}
  }
}

struct VoiceRelease:Codable {
  let payload,signature:Data
  func verified(key:Data) throws -> VoiceCatalog {
    let signer=try Curve25519.Signing.PublicKey(rawRepresentation:key)
    guard signer.isValidSignature(signature,for:payload) else {throw Failure("Недействительная подпись каталога моделей")}
    return try VoiceCatalog.decode(payload)
  }
  static func read(_ data:Data) throws -> VoiceCatalog {
    guard data.count<65536,let raw=Bundle.main.object(forInfoDictionaryKey:"SUPublicEDKey") as? String,
          let key=Data(base64Encoded:raw) else {throw Failure("Не удалось проверить каталог")}
    return try JSONDecoder().decode(Self.self,from:data).verified(key:key)
  }
}
