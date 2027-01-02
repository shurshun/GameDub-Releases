import Foundation

@main struct DialogueContextTest {
  static func main() throws {
    var context = DialogueContext(game:"BioShock Remastered")
    let schema = DialogueContext.format
    precondition(JSONSerialization.isValidJSONObject(schema))
    func message(_ ru:String,_ event:String,_ who:String,_ term:String) throws -> String {
      let fields:[String:Any] = ["translation":ru,"event":event,
        "characters":[["en":who,"ru":"Атлас · союзник"]],"terms":[["en":term,"ru":"лом"]]]
      return String(decoding:try JSONSerialization.data(withJSONObject:fields),as:UTF8.self)
    }
    let spoken = try context.accept(message("Найди лом.","Герою нужен инструмент.","Atlas","crowbar"),for:"Find a crowbar.")
    precondition(spoken == "Найди лом.")
    for i in 0..<10 {
      _ = try context.accept(message("Реплика \(i)","","",""),for:"Line \(i)")
    }
    let next = try context.payload("What did he ask for?")
    let data = String(decoding:next,as:UTF8.self)
    precondition(data.contains("BioShock Remastered") && data.contains("Герою нужен инструмент.") && data.contains("crowbar") && data.contains("Atlas"))
    precondition(!data.contains("Find a crowbar.") && context.recent.count == 8 && context.recent.first?.en == "Line 2")
    let skip = try context.accept(message("[SKIP]","discard","discard","discard"),for:"noise")
    precondition(skip.isEmpty)
    do {
      _ = try context.accept("not-json",for:"bad")
      fatalError("bad response accepted")
    } catch is Failure {}
    let unchanged = try context.payload("What did he ask for?")
    precondition(unchanged == next)
    _ = try context.accept(message("Лом.","Герою нужен инструмент.","ATLAS","Crowbar"),for:"Crowbar.")
    precondition(context.terms.count == 1 && context.characters.count == 1 && context.events.count == 1)
    for i in 0..<1000 {
      _ = try context.accept(message("Строка","Цель \(i)","Hero \(i)","Term \(i)"),for:"Source \(i)")
    }
    precondition(context.characters.count == 12 && context.events.count == 12 && context.terms.count == 32 && context.recent.count == 8)
    let session = TextTranslation("", game:"Test")
    session.stop()
    precondition(session.context.game.isEmpty && session.context.recent.isEmpty)
    do {
      try session.translate("After stop") { _ in fatalError() }
      fatalError("request after stop")
    } catch is Failure {}
    print("PASS · 1000 turns, bounds, deduplication, prior facts, skip, bad JSON, voice isolation, Stop")
  }
}
