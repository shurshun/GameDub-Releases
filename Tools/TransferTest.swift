import Foundation

@main struct TransferTest {
  static func main() throws {
    let fm = FileManager.default
    precondition(CommandLine.arguments.count > 1)
    for input in CommandLine.arguments.dropFirst() {
      let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try fm.createDirectory(at:root,withIntermediateDirectories:false)
      defer { try? fm.removeItem(at:root) }
      let src = URL(fileURLWithPath:input)
      let dst = root.appendingPathComponent("Test.gamedubpack")
      let tmp = root.appendingPathComponent("installed")
      _ = try PackTransfer.copy(from:src,to:dst,installing:false)
      let pack = try PackTransfer.copy(from:dst,to:tmp,installing:true)
      let clips = try pack.load().clips.count
      let original = try GamePack(src)
      precondition(pack.info == original.info)
      precondition(pack.cover?.width == original.cover?.width && pack.banner?.width == original.banner?.width)
      precondition((pack.license == nil) == (original.license == nil))
      precondition(clips == original.info.count)
      precondition(pack.icon?.width == original.icon?.width)
      do {
        _ = try PackTransfer.copy(from:dst,to:tmp,installing:true)
        fatalError("overwrote existing pack")
      } catch is Failure {}
      try Data("bad".utf8).write(to:tmp.appendingPathComponent("catalog.json"))
      let bad = root.appendingPathComponent("bad")
      do {
        _ = try PackTransfer.copy(from:tmp,to:bad,installing:true)
        fatalError("accepted damaged pack")
      } catch is Failure {}
      precondition(!fm.fileExists(atPath:bad.path))
      print(pack.info.game,clips,"OK")
    }
  }
}
