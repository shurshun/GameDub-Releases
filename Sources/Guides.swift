import SwiftUI

enum Guides {
  static func domain(_ input: String) -> String? {
    let name = input.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    guard name.utf8.count <= 253,
      name.range(
        of: #"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$"#,
        options: .regularExpression) != nil,
      !name.hasSuffix(".local"), !name.hasSuffix(".localhost"), !name.hasSuffix(".internal")
    else { return nil }
    return name
  }
  static func sites(_ game: String, _ pack: [String]) -> [String] {
    let key = "guideSites." + game
    let defaults: [String]
    if game.lowercased().hasPrefix("bioshock") {
      defaults = [
        "bioshock.fandom.com", "strategywiki.org", "gamepressure.com", "bioshock.neoseeker.com",
      ]
    } else if game.lowercased().contains("baldur") && game.contains("3") {
      defaults = ["bg3.wiki", "baldursgate3.wiki.fextralife.com", "mapgenie.io"]
    } else {
      defaults = []
    }
    let list = UserDefaults.standard.stringArray(forKey: key) ?? (pack + defaults)
    var seen = Set<String>()
    return Array(list.compactMap(domain).filter { seen.insert($0).inserted }.prefix(20))
  }
  static func link(_ raw: String, sites: [String]) -> URL? {
    guard let url = URL(string: raw), url.scheme == "https", url.user == nil, url.password == nil,
      let host = url.host.flatMap(domain), url.port == nil,
      sites.isEmpty || sites.contains(where: { host == $0 || host.hasSuffix("." + $0) })
    else { return nil }
    return url
  }
}
struct GuideEditor: View {
  let pack: GamePack
  @State private var sites = [String]()
  @State private var entry = ""
  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Справочники · " + pack.info.game).font(.title2.bold())
      Text("Чуви ищет на этих сайтах, если поиск включён. Пустой список разрешает общий поиск.")
        .fixedSize(horizontal: false, vertical: true)
      List(sites, id: \.self) { site in
        HStack {
          if let url = URL(string: "https://" + site) { Link(site, destination: url) }
          Spacer()
          Button {
            sites.removeAll { $0 == site }
            save()
          } label: {
            Image(systemName: "minus.circle").help("Удалить сайт из списка поиска для этой игры")
          }.buttonStyle(.plain).accessibilityLabel("Убрать " + site)
        }
      }.frame(height: 165)
      HStack {
        TextField("Домен, например bg3.wiki", text: $entry).onSubmit { add() }
        Button("Добавить") { add() }.disabled(!canAdd).help("Добавить сайт в список поиска")
        Button("Сбросить") {
          UserDefaults.standard.removeObject(forKey: key)
          reload()
        }.help("Вернуть исходные справочники игры")
      }
    }.padding().frame(width: 435).onAppear { reload() }
  }
  var key: String { "guideSites." + pack.info.game }
  var canAdd: Bool { sites.count < 20 && Guides.domain(entry).map { !sites.contains($0) } == true }
  func add() {
    if canAdd, let site = Guides.domain(entry) {
      sites.append(site)
      save()
      entry = ""
    }
  }
  func save() { UserDefaults.standard.set(sites, forKey: key) }
  func reload() { sites = Guides.sites(pack.info.game, pack.info.guideDomains ?? []) }
}
