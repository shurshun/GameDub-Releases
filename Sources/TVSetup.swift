import SwiftUI
import AVFoundation

enum LGService {
  static func ssh(_ host:String,password:Bool,install:Bool) async throws -> Bool {
    guard !host.isEmpty,TVLink.validTarget,host==TVLink.target,
      let dir=Bundle.main.resourceURL?.appending(path:"LG") else {throw Failure("Для установки нужен локальный IPv4")}
    let p=Process(),input=Pipe()
    p.executableURL=URL(fileURLWithPath:"/usr/bin/ssh")
    p.environment=ProcessInfo.processInfo.environment.merging(["SSH_ASKPASS_REQUIRE":"force","SSH_ASKPASS":dir.appending(path:"askpass").path,"DISPLAY":":0","LC_ALL":"C"]){_,v in v}
    p.arguments=["-T","-F","/dev/null","-o","StrictHostKeyChecking=ask","-o","ConnectTimeout=7","-o","ServerAliveInterval=5","-o","ServerAliveCountMax=2","-o","NumberOfPasswordPrompts=1","-o","PreferredAuthentications="+(password ? "password":"publickey"),"root@"+host,"sh -s"]
    p.standardInput=input
    p.standardOutput=FileHandle.nullDevice
    p.standardError=FileHandle.nullDevice
    var script="""
    set -eu
    test "$(id -u)" = 0 || exit 11
    cd /var/lib/webosbrew || exit 12
    test -d init.d && test -w init.d || exit 12
    for bin in node aplay luna-send flock; do test -x /usr/bin/$bin || exit 13; done
    command -v keyctl >/dev/null || exit 13
    test -c /dev/snd/pcmC0D7p && grep -q '^00-07:.*playback' /proc/asound/pcm || exit 14
    test "$(stat -c %g /dev/snd/pcmC0D7p)" = 29 || exit 14
    /usr/bin/node -e "var c=require('crypto');if(!c.createECDH||c.getCiphers().indexOf('aes-256-gcm')<0)process.exit(1)" || exit 13
    if test -f gamedub/start && test -x init.d/gamedub; then exit 20; fi
    for path in gamedub init.d/gamedub; do if test -e "$path" || test -L "$path"; then exit 15; fi; done

    """
    if install {
      script+="mkdir -m 755 gamedub || exit 15\ncd gamedub\n"
      for file in ["start","broker.js","receiver.js","pair.js"] {
        let data=try String(contentsOf:dir.appending(path:file),encoding:.utf8)
        script+="cat > "+file+" <<'GAMEDUB_END'\n"+data+"\nGAMEDUB_END\n"
      }
      script+="chmod 644 *.js\nchmod 755 start\nln -s /var/lib/webosbrew/gamedub/start ../init.d/gamedub\n./start\n"
    }
    try p.run()
    try? input.fileHandleForWriting.write(contentsOf:Data(script.utf8))
    try? input.fileHandleForWriting.close()
    defer { if p.isRunning {p.terminate()} }
    let limit=Date().addingTimeInterval(100)
    while p.isRunning && Date()<limit {try await Task.sleep(for:.milliseconds(100))}
    guard !p.isRunning else {throw Failure("Время ожидания SSH истекло")}
    switch p.terminationStatus {
    case 0:return install
    case 20:return true
    case 11:throw Failure("Нужен доступ root")
    case 12:throw Failure("Не найден автозапуск webOS Brew")
    case 13:throw Failure("Проверь Node.js, crypto, aplay, keyctl, flock и luna-send")
    case 14:throw Failure("Не подтверждён звуковой выход hw:0,7 или группа 29")
    case 15:throw Failure("Уже есть файлы GameDub. Не перезаписываю их.")
    default:throw Failure("Проверь SSH, адрес, отпечаток и вход root. Пароль вводится в отдельном окне.")
    }
  }
  static func test(sound:Bool) async throws -> String {
    let output=ARCOutput(output:ARCOutput.speechID)
    try output.open(FileManager.default.temporaryDirectory)
    defer { output.stop() }
    let clock=ContinuousClock()
    while !output.ready {
      try Task.checkCancellation()
      try output.check(ProcessInfo.processInfo.systemUptime)
      try await Task.sleep(for:.milliseconds(25))
    }
    if sound {
      guard let b=AVAudioPCMBuffer(pcmFormat:ARCOutput.format,frameCapacity:480),let samples=b.floatChannelData else {throw Failure("Невозможно подготовить сигнал")}
      b.frameLength=480
      let start=clock.now
      for i in 0..<145 {
        try await clock.sleep(until:start.advanced(by:.milliseconds(i*10)))
        try output.check(ProcessInfo.processInfo.systemUptime)
        for j in 0..<480 {
          let t=Double(480*i+j)/48000
          let x=t.truncatingRemainder(dividingBy:0.45)
          let amp=max(0,min(1,x*40,(0.34-x)*12))
          let value=t<0.9 ? Float(0.11*amp*sin(2 * Double.pi * (t<0.45 ? 440:660)*x)) : 0
          samples[0][j]=value;samples[1][j]=value
        }
        try output.send(b)
      }
      guard output.confirmedAudio else {throw Failure("LG не подтвердил получение аудио")}
    }
    return output.connectedTV
  }
}

struct TVSetup:View {
  @ObservedObject var model:Model
  @Environment(\.dismiss) private var close
  @AppStorage("lgIPv4") private var ip=""
  @AppStorage("lgManual") private var manual=false
  @AppStorage("lgPasswordLogin") private var password=false
  @AppStorage("lgVerifiedAddress") private var last=""
  @State private var step=0
  @State private var note=""
  @State private var pairing:TVLink.Pairing?
  @State private var pin=""
  @State private var busy=false
  @State private var heard=false
  @State private var compatible=false
  @State private var address=""
  @State private var work:Task<Void,Never>?
  private let titles=["Телевизор и сеть","Приёмник GameDub","Проверка SSH","Установка","Сопряжение","Проверка звука","Готово"]
  private func run(_ action:@escaping @MainActor () async throws -> Void) {
    busy=true;note=""
    work=Task { @MainActor in
      defer {busy=false}
      do {try await action()} catch {note=error.localizedDescription}
    }
  }
  private func change(_ n:Int) {
    note="";pin="";pairing=nil;heard=false;compatible=false;step=n
  }
  private func connect() {
    run {
      do { address=try await LGService.test(sound:false) } catch { change(1); throw error }
      change(5)
    }
  }
  @ViewBuilder private var page:some View {
    switch step {
    case 0:
      Text("Игра останется на HDMI. На LG по домашней сети пойдут только реплики. Mac и ТВ должны быть в одной подсети.")
      Toggle("На LG webOS уже настроен root и webOS Brew",isOn:$model.rooted)
      Picker("Адрес",selection:$manual){Text("Автопоиск").tag(false);Text("Вручную").tag(true)}.pickerStyle(.segmented)
      if manual {TextField("Локальный IPv4 телевизора",text:$ip)}
      if !TVLink.validTarget {Text("Проверь IPv4 телевизора").foregroundStyle(.orange)}
      if !last.isEmpty {Text("Последнее подтверждение звука · "+last).foregroundStyle(.secondary)}
      Button("Далее · проверить связь"){connect()}.disabled(!model.rooted || !TVLink.validTarget)
    case 1:
      Text("Если сервис уже установлен, запроси код на экране LG. Для первой установки понадобится SSH и точный адрес телевизора.")
      Button("Приёмник установлен · связать"){change(4)}
      Button("Первая установка по SSH"){manual=true;change(2)}
      Button("Повторить проверку"){connect()}
    case 2:
      Text("Вход root по SSH · порт 22. Сверь отпечаток при первом входе. Пароль вводится отдельно и не сохраняется.")
      TextField("IPv4 телевизора",text:$ip)
      Picker("Вход",selection:$password){Text("Ключ SSH").tag(false);Text("Пароль").tag(true)}.pickerStyle(.segmented)
      Button("Проверить доступ и совместимость"){
        run {let exists=try await LGService.ssh(TVLink.target,password:password,install:false);change(exists ? 4:3)}
      }.disabled(!TVLink.validTarget)
    case 3:
      Text("SSH, root, автозапуск, системные утилиты и выход ALSA проверены. Установим приёмник и автозапуск в /var/lib/webosbrew. UDP 47932 нужен только в домашней сети.")
      Toggle("Подтверждаю, что hw:0,7 на этой модели — речевой канал",isOn:$compatible)
      Button("Установить на "+TVLink.target){
        run {
          _=try await LGService.ssh(TVLink.target,password:password,install:true)
          try await Task.sleep(for:.seconds(1))
          change(4)
        }
      }.disabled(!compatible)
    case 4:
      Text("На экране LG появятся четыре цифры. Введи их здесь в течение минуты. Код в настройках не сохраняется.")
      TimelineView(.periodic(from:.now,by:1)){_ in
        if let request=pairing,request.seconds>0,request.remaining>0 {
          HStack {
            SecureField("Код с LG",text:$pin).frame(width:140).onChange(of:pin){_,v in pin=String(v.filter{$0.isASCII && $0.isNumber}.prefix(4))}
            Text("\(request.seconds) с · попыток \(request.remaining)")
            Button("Подтвердить"){run {
              defer {pin=""}
              try await request.confirm(pin)
              change(5)
            }}.disabled(pin.count != 4)
          }
        } else {
          Button("Показать код на LG"){run {let p=try TVLink.Pairing();try await p.request();pairing=p}}
        }
      }
    case 5:
      Text("Приёмник подключён · "+address)
      Text("Оставь вход HDMI Xbox. Проверь, что на фоне игры слышны два сигнала. Если игра замолкает, отключи на Xbox автоматическое заглушение динамиков при подключении гарнитуры.")
      Button("Проверить звук на LG"){heard=false;run {
        address=try await LGService.test(sound:true)
        heard=true
      }}
      if heard {
        Text("LG подтвердил получение аудио. Оба сигнала слышны?")
        Button("Да, выбрать LG"){last=address;model.output=ARCOutput.speechID;change(6)}
      }
    default:
      Text("LG · "+last+" · только озвучка. Громкость игры регулируется на ТВ или ресивере.")
      Button("Готово"){close()}
    }
  }
  var body:some View {
    VStack(alignment:.leading,spacing:16){
      HStack{Text("LG webOS").foregroundStyle(.secondary);Spacer();Text("Этап \(step+1) из 7")}
      ProgressView(value:Double(step+1),total:7)
      Text(titles[step]).font(.title2.bold())
      page.disabled(busy)
      if busy {ProgressView().controlSize(.small)}
      if !note.isEmpty {Text(note).foregroundStyle(.orange).lineLimit(3)}
      Spacer()
      HStack{
        if step>0 && step<6 {Button("Назад"){change(step==5 || step==4 ? 1:step-1)}.disabled(busy)}
        Spacer()
        Button("Закрыть"){close()}.disabled(busy)
      }
    }.padding(26).frame(width:552,height:462).interactiveDismissDisabled(busy)
      .onDisappear{work?.cancel()}
  }
}
