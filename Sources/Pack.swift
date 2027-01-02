import AVFoundation
import ImageIO
import UniformTypeIdentifiers

struct GamePack: Identifiable {
  struct Narrator: Codable,Equatable,Identifiable {
    let id,name,style:String
    let reference:Bool
    let dry:Double?
    var path:String { "narrators/"+id+".wav" }
    func validate(_ base:URL) throws {
      guard id.wholeMatch(of:#/[a-z0-9_-]{1,40}/#) != nil, !name.isEmpty,name.count<=32,
        !style.isEmpty,style.count<=400,(0...0.45).contains(dry ?? 0) else { throw Failure("Неверное описание диктора") }
      if reference {
        let file=try GamePack.open(GamePack.checked(base,path,max:4000000),maxSeconds:16)
        guard file.length>0 else { throw Failure("Пустой образец диктора") }
      }
    }
  }
  struct Manifest: Codable, Equatable {
    let author, sourceName, sourceVersion, sourceURL: String?
    let narrators:[Narrator]?
    let voiceModel:String?
    var requiresVoiceModel:Bool { !(narrators ?? []).isEmpty && (voiceModel ?? "voxcpm2-8bit")=="voxcpm2-8bit" }
    let guideDomains: [String]?
    var project: URL? {
      guard let raw = sourceURL, raw.utf8.count <= 2048,
            let url = URL(string:raw,encodingInvalidCharacters:false),
            url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
            url.user == nil, url.password == nil else { return nil }
      return url
    }
    let format, count: Int
    let originalOnlyCount: Int?
    let game, edition, version, sourceLanguage, targetLanguage: String
  }
  let folder: URL
  let icon, cover, banner: CGImage?
  let license: URL?

  private static func art(_ folder: URL, _ name: String) throws -> CGImage? {
    guard FileManager.default.fileExists(atPath:folder.appendingPathComponent(name).path) else { return nil }
    let file = try checked(folder,name,max:4*1024*1024)
    let bytes = try Data(contentsOf:file)
    guard let source = CGImageSourceCreateWithData(bytes as CFData,nil),
          CGImageSourceGetType(source) == (name == "icon.png" ? UTType.png : UTType.jpeg).identifier as CFString,
          CGImageSourceGetCount(source) == 1,
          let meta = CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
          let width = meta[kCGImagePropertyPixelWidth] as? Int,
          let height = meta[kCGImagePropertyPixelHeight] as? Int,
          (name == "icon.png" ? width == height && (32...1024).contains(width) : (32...4096).contains(width) && (32...4096).contains(height) && width*height <= 8_000_000),
          let image = CGImageSourceCreateImageAtIndex(source,0,nil),
          CGImageSourceGetStatusAtIndex(source,0) == .statusComplete else {
      throw Failure("Проверь формат и размеры изображения · " + name)
    }
    return image
  }

  let info: Manifest
  var id: String { folder.path }
  var title: String { "\(info.edition) · \(info.sourceLanguage) → \(info.targetLanguage) · v\(info.version)" }
  static func checked(_ folder: URL, _ name: String, max: Int = 512*1024*1024) throws -> URL {
    let url = folder.appendingPathComponent(name)
    guard url.resolvingSymlinksInPath().path == url.path,
          let meta = try? url.resourceValues(forKeys:[.isRegularFileKey,.fileSizeKey]),
          meta.isRegularFile == true, let n = meta.fileSize, n > 0, n <= max else {
      throw Failure("Проверь файл пакета · " + name)
    }
    return url
  }
  init(_ url: URL) throws {
    let base = url.standardizedFileURL.resolvingSymlinksInPath()
    folder = base
    icon = try Self.art(base,"icon.png")
    cover = try Self.art(base,"cover.jpg")
    banner = try Self.art(base,"banner.jpg")
    license = FileManager.default.fileExists(atPath:base.appendingPathComponent("LICENSE.md").path)
      ? try Self.checked(base,"LICENSE.md",max:256*1024) : nil
    info = try JSONDecoder().decode(Manifest.self,from:Data(contentsOf:Self.checked(base,"manifest.json",max:65536)))
    let roles=info.narrators ?? []
    guard roles.count<=16,Set(roles.map(\.id)).count==roles.count else { throw Failure("Проверь список дикторов") }
    for voice in roles { try voice.validate(base) }

    guard info.sourceURL == nil || info.project != nil, [1,2].contains(info.format), (1...(info.format == 2 ? 262144 : 32768)).contains(info.count),
          (0...(info.format == 2 ? 262144-info.count : 0)).contains(info.originalOnlyCount ?? 0),
          [info.game,info.edition,info.version,info.sourceLanguage,info.targetLanguage,info.author,info.sourceName,info.sourceVersion].compactMap({ $0 }).allSatisfy({
            !$0.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && $0.count <= 120 && $0.rangeOfCharacter(from:.controlCharacters) == nil
          }) else { throw Failure("Неверный манифест или версия формата GameDub") }
  }
  func catalog() throws -> [Clip] {
    let url = try Self.checked(folder,"catalog.json",max:32*1024*1024)
    let rows = try JSONDecoder().decode([Clip].self,from:Data(contentsOf:url))
    guard rows.count == info.count else { throw Failure("Количество записей не совпало с manifest.json") }
    var ids = Set<String>(), paths = Set<String>()
    if info.format == 2 {
      for (i,c) in rows.enumerated() {
        guard c.bank=="Voice", c.en==i, c.ru>=0, c.ru<32*1024*1024*1024,
          !c.id.isEmpty, c.id.count<=256, ids.insert(c.id).inserted,
          i==0 ? c.ru==0 : c.ru>rows[i-1].ru else { throw Failure("Повреждён каталог банка") }
      }
      return rows
    }
    for c in rows {
      guard c.bank.range(of:"^[A-Za-z0-9_-]{1,80}$",options:.regularExpression) != nil,
            c.en >= 0, c.ru >= 0, !c.id.isEmpty, c.id.count <= 256,
            ids.insert(c.id).inserted, paths.insert(relative(c,"voice").lowercased()).inserted else {
        throw Failure("Неверная или повторная запись · " + String(c.id.prefix(90)))
      }
    }
    return rows
  }
  func relative(_ c: Clip, _ kind: String) -> String {
    "\(kind)/\(c.bank)/\(kind == "voice" ? c.ru : c.en).wav"
  }
  func audio(_ c: Clip, _ kind: String) throws -> URL {
    try Self.checked(folder,relative(c,kind))
  }
  static func open(_ url: URL, maxSeconds: Double = 169) throws -> AVAudioFile {
    guard let f = try? AVAudioFile(forReading:url),
          (1...2).contains(f.processingFormat.channelCount), f.length > 0,
          (8000...96000).contains(f.processingFormat.sampleRate),
          Double(f.length)/f.processingFormat.sampleRate <= maxSeconds else {
      throw Failure("Проверь WAV · " + url.lastPathComponent)
    }
    return f
  }
  func load(playbackHome: URL? = nil) throws -> (clips:[Clip],matcher:Matcher,tracks:DialoguePack) {
    let rows = try catalog()
    if info.format == 2 {
      let voice = try Self.checked(folder,"voice.bin",max:32*1024*1024*1024)
      let size = try voice.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
      for (i,c) in rows.enumerated() {
        let end = i+1<rows.count ? rows[i+1].ru : size
        guard (44...32000000).contains(end-c.ru) else { throw Failure("Повреждён банк озвучки") }
      }
      let m = Matcher()
      m.durations = try JSONDecoder().decode([Double].self,from:Data(contentsOf:Self.checked(folder,"durations.json",max:6*1024*1024)))
      let total = rows.count + (info.originalOnlyCount ?? 0)
      guard m.durations.count==total, m.durations.allSatisfy({$0>0 && $0<330}) else { throw Failure("Проверь длительности банка") }
      m.bank = try BankIndex(Self.checked(folder,"bank.idx",max:4*1024*1024*1024),count:total,playable:rows.count)
      var pack = DialoguePack(tracks:[:])
      pack.compressed = voice
      // Keep first-launch checks for the signed decoder outside the live playback deadline.
      if let home = playbackHome, let first = rows.first {
        _ = try Self.unpack(voice, offset:first.ru, end:rows.dropFirst().first?.ru, home:home)
      }
      return (rows,m,pack)
    }
    let dir = folder.appendingPathComponent("index")
    let indexed = try Self.checked(folder,"index/catalog.json",max:32*1024*1024)
    guard try Data(contentsOf:indexed) == Data(contentsOf:folder.appendingPathComponent("catalog.json")) else {
      throw Failure("Каталог изменён. Пересобери индекс")
    }
    let idx = try Self.checked(folder,"index/voices.idx",max:211*1024*1024)
    _ = try Self.checked(folder,"index/voices.idx.starts",max:info.count*64000)
    _ = try Self.checked(folder,"index/durations.json",max:2*1024*1024)
    if FileManager.default.fileExists(atPath:dir.appendingPathComponent("movies.idx").path) {
      _ = try Self.checked(folder,"index/movies.idx",max:211*1024*1024)
      _ = try Self.checked(folder,"index/movies.json",max:4*1024*1024)
    }
    let m = Matcher()
    try m.load(idx,count:rows.count)
    guard m.durations.count == rows.count, m.durations.allSatisfy({$0 > 0 && $0 <= 169}) else {
      throw Failure("Неверные длительности в индексе")
    }
    for name in m.titles { _ = try Self.open(Self.checked(folder,"movies/"+name+".ru.wav"),maxSeconds:189) }
    var files=[String:URL]()
    for c in rows {
      let url = try audio(c,"voice")
      _ = try Self.open(url,maxSeconds:300)
      files[c.id] = url
    }
    return (rows,m,DialoguePack(tracks:files))
  }
}

extension GamePack {
  // The executable comes from the installed toolchain, never from a game pack.
  static func unpack(_ bank:URL, offset:Int, end:Int?, home:URL) throws -> AVAudioFile {
    let file = try FileHandle(forReadingFrom:bank)
    defer { try? file.close() }
    let limit = try end ?? Int(file.seekToEnd())
    guard (44...32000000).contains(limit-offset) else { throw Failure("Неверная длина WEM") }
    try file.seek(toOffset:UInt64(offset))
    guard let bytes = try file.read(upToCount:limit-offset), bytes.count == limit-offset,
          bytes.starts(with:[82,73,70,70]), bytes[8..<12].elementsEqual([87,65,86,69])
      else { throw Failure("Повреждена запись WEM") }
    let fm = FileManager.default
    let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at:temp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    defer { try? fm.removeItem(at:temp) }
    let input=temp.appendingPathComponent("line.wem"), output=temp.appendingPathComponent("line.wav")
    try bytes.write(to:input)
    let decoder=Process()
    let app = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundleURL : home.appendingPathComponent("GameDub.app")
    let helper = app.appendingPathComponent("Contents/Helpers/vgmstream-cli")
    guard fm.isExecutableFile(atPath:helper.path) else { throw Failure("Не найден декодер в GameDub.app") }
    decoder.executableURL = helper
    decoder.environment = [:]
    decoder.arguments = ["-i","-o",output.path,input.path]
    decoder.standardOutput = FileHandle.nullDevice
    decoder.standardError = FileHandle.nullDevice
    try decoder.run()
    decoder.waitUntilExit()
    guard decoder.terminationStatus==0 else { throw Failure("Не удалось декодировать WEM") }
    // AVAudioFile retains the open file descriptor after the temporary path is unlinked.
    return try Self.open(output,maxSeconds:330)
  }
}
