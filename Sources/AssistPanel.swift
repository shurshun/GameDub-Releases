import SwiftUI
import AVFoundation

enum AssistSound {
  // A short rising earcon, rendered on the same route as the assistant.
  static let cue: Data = {
    let samples = (0..<3840).map { i -> Int16 in
      let t = Double(i)/24000
      let envelope = pow(sin(Double.pi*t/0.16),2)
      return Int16(4200 * envelope * sin(2 * Double.pi * (580*t + 960*t*t)))
    }
    return samples.withUnsafeBytes { Data($0) }
  }()
  static func amplify(_ buffer:AVAudioPCMBuffer, by gain:Float) -> Float {
    guard let samples = buffer.floatChannelData?[0] else { return 0 }
    var peak:Float = 0
    for i in 0..<Int(buffer.frameLength) {
      let v = samples[i] * max(1,gain)
      let a = abs(v)
      let limited = a <= 0.85 ? a : 0.85 + 0.15*tanh((a-0.85)/0.15)
      samples[i] = v < 0 ? -limited : limited
      peak = max(peak,limited)
    }
    return peak*min(gain,1)
  }
}

struct AssistPanel:View {
  @ObservedObject var ai:Chewie
  private var label:String {
    if ai.training { return "Обучение" }
    if ai.listening { return "Слушаю тебя" }
    if ai.talking { return "Отвечаю" }
    if ai.pendingConsent { return "Жду разрешения" }
    if ai.busy { return "Думаю…" }
    if ai.mic { return ai.meterTicks > 0 ? "Жду «Чуви»" : "Проверяю вход…" }
    if ai.starting { return "Включаю…" }
    return "Выключен"
  }
  var body:some View {
    if ai.pendingConsent {
      VStack(spacing:8) {
        Text("Отправить вопрос в OpenAI? \(ai.localSpeech || !ai.audio.speak ? "Распознавание платное." : "Распознавание и озвучка платные.") ChatGPT получит текст и контекст игры. \(ai.hasQuestionFrame ? "Кадр Xbox приложен." : "Без кадра.")")
          .fixedSize(horizontal:false,vertical:true)
        HStack {
          Button("Только этот вопрос") { ai.consent(.once) }.help("Разрешить обработку только текущего вопроса")
          Button("До выхода") { ai.consent(.session) }.help("Разрешить обработку вопросов до закрытия приложения")
          Button("Всегда разрешать") { ai.consent(.always) }.help("До ручного отзыва в настройках Чуви")
          Button("Отмена") { ai.consent(.none) }.help("Отменить вопрос без отправки")
        }
      }.padding(12)
    }
    HStack(spacing:14) {
      Toggle("Game Assist",isOn:Binding(get:{ ai.mic || ai.starting || ai.active },set:{ on in
        if on { ai.activate("reset") } else { ai.stop() }
      })).toggleStyle(.switch).tint(.cyan).font(.headline)
        .help(ai.mic ? "Выключить микрофон и остановить Чуви" : "Включить микрофон и ждать обращения «Чуви»")
      if ai.talking || (ai.mic && !ai.busy) {
        HStack(spacing:3) {
          ForEach(0..<7,id:\.self) { i in
            Capsule().fill(LinearGradient(colors:[.cyan,.purple,.pink],startPoint:.top,endPoint:.bottom))
              .frame(width:3,height:4+CGFloat(ai.power)*CGFloat([9,16,12,25,16,20,10][i]))
          }
        }.animation(.easeOut(duration:0.1),value:ai.power).frame(height:30)
      } else if ai.busy { ProgressView().controlSize(.small) }
      else {
        Circle().fill(ai.mic ? Color.cyan : Color.secondary).frame(width:9,height:9)
          .shadow(color:ai.mic ? .cyan : .clear,radius:5)
      }
      Text(label).font(.system(size:14,weight:.medium)).lineLimit(1)
      Spacer(minLength:0)

      Button {
        if ai.active { ai.stop() }

        else { ai.activate() }
      } label: {
        Label(ai.active ? "Отменить" : "Спросить",systemImage:ai.active ? "stop.circle.fill" : "mic.fill")
          .font(.system(size:15,weight:.semibold)).foregroundStyle(ai.active ? .orange : .cyan)
          .padding(.horizontal,12).frame(height:36).background(.white.opacity(0.07),in:Capsule())
      }.disabled(ai.starting).buttonStyle(.plain).keyboardShortcut(" ",modifiers:.option)
        .accessibilityLabel(ai.active ? "Остановить Чуви" : "Спросить Чуви")
        .help(ai.active ? "Остановить ответ и выключить микрофон" : "Задать один вопрос без слова «Чуви» · ⌥Пробел")
    }.padding(.horizontal,18).frame(height:56)
  }
}
