import SwiftUI

let ink = Color(red:0.055, green:0.086, blue:0.16)
let amber = Color(red:1,green:0.55,blue:0.14)
let porcelain = Color(red:1,green:0.94,blue:0.86)

extension GamePack {
  var countLabel: String {
    let n = info.count
    let word: String
    switch (n % 100, n % 10) {
    case (11...14,_): word = "реплик"
    case (_,1): word = "реплика"
    case (_,2...4): word = "реплики"
    default: word = "реплик"
    }
    return n.formatted(.number.locale(Locale(identifier:"ru_RU"))) + " " + word
  }
}

struct Cover: View {

  let pack: GamePack
  let width: CGFloat
  var body: some View {
    ZStack {
      if let image = pack.cover ?? pack.icon {
        Image(decorative:image,scale:1).resizable().scaledToFill()
      } else {
        Text(String(pack.info.game.prefix(2))).font(.title.bold())
      }
    }.frame(width:width,height:width*1.5).background(.white.opacity(0.1))
      .clipShape(RoundedRectangle(cornerRadius:9)).accessibilityLabel(pack.info.game)
  }
}

struct Credits: View {
  @State private var guides = false
  let pack: GamePack
  @Environment(\.dismiss) var dismiss
  var body: some View {
    VStack(alignment:.leading,spacing:18) {
      HStack {
        Text("Об озвучке").font(.title.bold())
        Spacer()
        Button { dismiss() } label: { Image(systemName:"xmark.circle.fill") }
          .keyboardShortcut(.cancelAction).buttonStyle(.plain).accessibilityLabel("Закрыть").help("Закрыть карточку · Esc")
      }
      HStack(spacing:20) {
        Cover(pack:pack,width:88)
        VStack(alignment:.leading,spacing:8) {
          Text(pack.info.game).font(.title2.bold())
          Text(pack.info.edition)
          Text("\(pack.info.sourceLanguage.uppercased()) → \(pack.info.targetLanguage.uppercased())   ·   \(pack.countLabel)").foregroundStyle(.secondary)
        }
      }
      Divider()
      LabeledContent("Автор проекта",value:pack.info.author ?? "Не указан")
      LabeledContent("Исходная озвучка",value:[pack.info.sourceName,pack.info.sourceVersion].compactMap{$0}.joined(separator:" · ").nonEmpty ?? "Не указана")
      LabeledContent("Версия пакета GameDub",value:pack.info.version)
      Button { guides = true } label: { Label("Справочники игры",systemImage:"books.vertical") }.popover(isPresented:$guides) { GuideEditor(pack:pack) }.help("Настроить сайты для поиска подсказок Чуви")
      if let license = pack.license {
        DisclosureGroup("Лицензия") {
          ScrollView { Text(verbatim:(try? String(contentsOf:license,encoding:.utf8)) ?? "Не удалось прочитать текст").textSelection(.enabled) }.frame(height:90)
        }
      }
      if let url = pack.info.project {
        Link(destination:url) {
          Label("Открыть страницу проекта",systemImage:"arrow.up.right.square").actionStyle()
        }.help(url.absoluteString)
        Text(url.host ?? "").foregroundStyle(.secondary).font(.caption)
      }
    }.padding(28).frame(width:536).background(ink).preferredColorScheme(.dark)
  }
}
private extension String {
  var nonEmpty: String? { isEmpty ? nil : self }
}
extension View {
  func actionStyle() -> some View {
    font(.system(size:16,weight:.semibold)).foregroundStyle(ink)
      .padding(.horizontal,22).frame(height:46).background(amber.gradient,in:RoundedRectangle(cornerRadius:13))
  }
}
struct LevelHistory: View {
  let meter, dub: Float
  @Environment(\.accessibilityReduceMotion) var reduced
  @State private var history = Array(repeating:SIMD2<Float>.zero,count:72)
  var body: some View {
    Canvas { context,size in
      let step = size.width / CGFloat(history.count)
      for (i,value) in history.enumerated() {
        for channel in 0...1 {
          let h = max(1.5,size.height * 0.42 * CGFloat(min(1,max(0,value[channel]))))
          let bar = CGRect(x:CGFloat(i)*step,y:size.height*(channel == 0 ? 0.25 : 0.75)-h/2,width:step*0.62,height:h)
          context.fill(Path(roundedRect:bar,cornerRadius:1.5),with:.color(channel == 0 ? .cyan : amber))
        }
      }
    }.frame(height:42).onReceive(Timer.publish(every:reduced ? 0.2 : 1/30,on:.main,in:.common).autoconnect()) { _ in
      let target = SIMD2(meter,dub)
      let previous = history.last ?? .zero
      history.removeFirst()
      history.append(previous + (target-previous) * (reduced ? 1 : 0.38))
    }.accessibilityLabel("Сигнал игры и озвучки").help("Голубой — игра, оранжевый — озвучка")
  }
}
struct Mixer: View {
  @ObservedObject var model: Model
  func channel(_ name:String, _ level:Binding<Float>, limit:Float = 1) -> some View {
    HStack(spacing:14) {
      Text(name).font(.system(size:15,weight:.medium)).frame(width:148,alignment:.leading)
      Slider(value:level,in:0...limit).controlSize(.large).accessibilityLabel(name).help(mixHelp(name))
      Text("\(Int((level.wrappedValue*100).rounded()))%").monospacedDigit().frame(width:50,alignment:.trailing)
    }
  }
  var body: some View {
    let hdmi = model.output == ARCOutput.speechID
    VStack {
      VStack(spacing:14) {
        channel("Игра",$model.original).disabled(hdmi).opacity(hdmi ? 0.4 : 1)
        channel("Озвучка",$model.voice)
        channel("Игра при речи",$model.duck).disabled(hdmi).opacity(hdmi ? 0.4 : 1)
        channel("Game Assist",$model.assistLevel,limit:2)
      }
      if hdmi { Text("Оригинал идёт по HDMI. Громкость регулируется на телевизоре.").font(.caption) }
    }.padding(16).frame(width:510).background(ink)
  }
}

func mixHelp(_ name:String)->String {
  switch name {
  case "Игра": return "Громкость оригинального звука в GameDub"
  case "Озвучка": return "Громкость русских игровых реплик"
  case "Game Assist": return "Голос и сигнал Чуви. Выше 100% включается усиление"
  default: return "До какого уровня приглушать игру во время речи"
  }
}
