import AppKit
import CryptoKit

enum PackTransfer {
  static let suffix = "gamedubpack"
  private static let receipt = "GameDub-SHA256.json"
  private static let invalid = Failure("Пакет повреждён или не полностью скопирован")
  private static let fixed: Set<String> = [
    "cover.jpg","banner.jpg","LICENSE.md","icon.png","manifest.json","catalog.json","bank.idx","durations.json","voice.bin",
    "index/catalog.json","index/durations.json","index/voices.idx","index/voices.idx.starts",
    "index/movies.json","index/movies.idx"
  ]

  // Build a list from the catalog. Never archive arbitrary files next to a game.
  private static func paths(_ pack: GamePack) throws -> Set<String> {
    var result: Set<String> = ["manifest.json","catalog.json"]
    let fm = FileManager.default
    for role in pack.info.narrators ?? [] where role.reference { result.insert(role.path) }
    if pack.cover != nil { result.insert("cover.jpg") }
    if pack.banner != nil { result.insert("banner.jpg") }
    if pack.license != nil { result.insert("LICENSE.md") }
    if pack.icon != nil { result.insert("icon.png") }
    if pack.info.format == 2 {
      result.formUnion(["bank.idx","durations.json","voice.bin"])
      let dir = pack.folder.appendingPathComponent("source/Voice")
      if fm.fileExists(atPath:dir.path) {
        for name in try fm.contentsOfDirectory(atPath:dir.path) where name.hasSuffix(".wav") {
          guard let id = Int(name.dropLast(4)), (0..<pack.info.count).contains(id) else { continue }
          result.insert("source/Voice/\(id).wav")
        }
      }
    } else {
      result.formUnion(["index/catalog.json","index/durations.json","index/voices.idx","index/voices.idx.starts"])
      for c in try pack.catalog() {
        result.insert(pack.relative(c,"voice"))
        for kind in ["tests","source"] {
          let name = pack.relative(c,kind)
          if fm.fileExists(atPath:pack.folder.appendingPathComponent(name).path) { result.insert(name) }
        }
      }
      if fm.fileExists(atPath:pack.folder.appendingPathComponent("index/movies.idx").path) {
        result.formUnion(["index/movies.idx","index/movies.json"])
        let data = try Data(contentsOf:GamePack.checked(pack.folder,"index/movies.json",max:4194304))
        let movies = try JSONDecoder().decode([String].self,from:data)
        guard movies.count <= 32768 else { throw invalid }
        for movie in movies { result.insert("movies/\(movie).ru.wav") }
      }
    }
    return result
  }

  private static func digest(_ file: URL) throws -> Data {
    let handle = try FileHandle(forReadingFrom:file)
    defer { try? handle.close() }
    var hash = SHA256()
    while let chunk = try handle.read(upToCount:1048576), !chunk.isEmpty {
      try Task.checkCancellation()
      hash.update(data:chunk)
    }
    return Data(hash.finalize())
  }

  static func copy(from url: URL, to destination: URL, installing: Bool,
                   progress: (Int) -> Void = { _ in }) throws -> GamePack {
    let fm = FileManager.default
    let source = url.standardizedFileURL.resolvingSymlinksInPath()
    let parent = destination.deletingLastPathComponent()
    let stage = parent.appendingPathComponent(".gamedub-\(UUID().uuidString)")
    guard !fm.fileExists(atPath:destination.path) else { throw Failure("Пакет уже существует. Выбери другое имя.") }
    var expected = [String:Data]()
    let names: Set<String>
    if installing {
      let file = try GamePack.checked(source,receipt,max:48*1024*1024)
      expected = try JSONDecoder().decode([String:Data].self,from:Data(contentsOf:file))
      names = Set(expected.keys)
    } else {
      names = try paths(GamePack(source))
    }
    guard names.count <= 300000, names.contains("manifest.json") else { throw invalid }
    try fm.createDirectory(at:stage,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    defer { try? fm.removeItem(at:stage) }
    var total = 0
    var files = [(String,URL,Int)]()
    for name in names.sorted() {
      guard fixed.contains(name) || name.wholeMatch(of:#/narrators\/[a-z0-9_-]{1,40}\.wav/#) != nil || (name.utf8.count < 200 &&
        name.wholeMatch(of: #/(?:voice|source|tests)\/[a-zA-Z0-9_-]{1,80}\/[0-9]+\.wav|movies\/[a-zA-Z0-9_-]+\.ru\.wav/#) != nil) else { throw invalid }
      let src = try GamePack.checked(source,name,max:32*1024*1024*1024)
      guard let n = try src.resourceValues(forKeys:[.fileSizeKey]).fileSize else { throw invalid }
      total += n
      guard total <= 128*1024*1024*1024 else { throw invalid }
      files.append((name,src,n))
    }
    var done = 0, last = -1
    for (name,src,n) in files {
      try Task.checkCancellation()
      let dst = stage.appendingPathComponent(name)
      try fm.createDirectory(at:dst.deletingLastPathComponent(),withIntermediateDirectories:true)
      // APFS clones on the same volume, ordinary copies on external disks.
      if clonefile(src.path,dst.path,UInt32(CLONE_NOFOLLOW)) != 0 {
        try fm.copyItem(at:src,to:dst)
      }
      let checked = try GamePack.checked(stage,name,max:n)
      let hash = try digest(checked)
      if installing && expected[name] != hash { throw invalid }
      expected[name] = hash
      done += n
      let percent = done*99/total
      if last != percent { progress(percent); last = percent }
    }
    let pack = try GamePack(stage)
    guard try paths(pack) == names else { throw invalid }
    _ = try pack.load()
    // Finder metadata can disappear on non-Mac volumes. Recreate it from the verified PNG.
    if let icon = pack.icon {
      let image = NSImage(cgImage:icon,size:NSSize(width:icon.width,height:icon.height))
      _ = NSWorkspace.shared.setIcon(image,forFile:stage.path,options:[])
    }

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(expected).write(to:stage.appendingPathComponent(receipt),options:.withoutOverwriting)
    try Task.checkCancellation()
    if renamex_np(stage.path,destination.path,UInt32(RENAME_EXCL)) != 0 {
      throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
    }
    return try GamePack(destination)
  }
}
