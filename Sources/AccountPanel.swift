import SwiftUI
import Security

@MainActor final class Billing:ObservableObject {
  static let shared=Billing()
  @Published var report=""
  @Published var busy=false
  @Published var checked=""
  private let session=URLSession(configuration:.ephemeral,delegate:NoRedirect(),delegateQueue:nil)
  func fetch(_ url:URL,admin:Bool) async throws -> Data {
    var req=URLRequest(url:url,timeoutInterval:15)
    req.setValue("Bearer "+(try TranslationKey.read(admin)),forHTTPHeaderField:"Authorization")
    let (data,res)=try await session.data(for:req)
    switch (res as? HTTPURLResponse)?.statusCode {
    case 200:return data
    case 401:throw Failure("Ключ отклонён. Замени ключ.")
    case 403:throw Failure("Нет прав на этот запрос")
    case 429:throw Failure("Достигнут лимит запросов или квоты")
    default:throw Failure("OpenAI временно недоступен")
    }
  }
  func verify() async {
    guard !busy else {return}
    busy=true; defer{busy=false}
    do {
      _=try await fetch(URL(string:"https://api.openai.com/v1/models")!,admin:false)
      checked="Ключ принят · список моделей доступен"
    } catch { checked=error.localizedDescription }
  }
  struct Page:Decodable {
    struct Bucket:Decodable {
      struct Item:Decodable {
        struct Amount:Decodable {let value:Double;let currency:String}
        let amount:Amount
        let api_key_id:String?
      }
      let start_time:Int
      let results:[Item]
    }
    let data:[Bucket]
    let next_page:String?
  }
  func refreshLoop() async {
    while !Task.isCancelled {
      await sync()
      try? await Task.sleep(for:.seconds(900))
    }
  }
  func sync() async {
    let id=UserDefaults.standard.string(forKey:"usage.keyID") ?? ""
    guard !id.isEmpty,!busy else {return}
    busy=true;defer{busy=false}
    var cal=Calendar(identifier:.gregorian)
    cal.timeZone=TimeZone(secondsFromGMT:0)!
    let now=Date(),start=Int(cal.dateInterval(of:.month,for:now)!.start.timeIntervalSince1970)
    var month=0.0,today=0.0,cursor:String?,seen=Set<String>()
    do {
      repeat {
        try Task.checkCancellation()
        var u=URLComponents(string:"https://api.openai.com/v1/organization/costs")!
        var fields=["start_time":String(start),"limit":"31","group_by":"api_key_id","api_key_ids":id]
        if let cursor {fields["page"]=cursor}
        u.queryItems=fields.map{URLQueryItem(name:$0.key,value:$0.value)}
        let data=try await fetch(u.url!,admin:true)
        let page=try JSONDecoder().decode(Page.self,from:data)
        for bucket in page.data {
          for row in bucket.results {
            guard row.api_key_id==id,row.amount.currency.lowercased()=="usd" else {throw Failure("Нет разбивки по выбранному ключу")}
            month+=row.amount.value
            if bucket.start_time>=Int(cal.startOfDay(for:now).timeIntervalSince1970){today+=row.amount.value}
          }
        }
        cursor=page.next_page
        if let cursor,!seen.insert(cursor).inserted || seen.count > 100 {throw Failure("Повтор страницы отчёта")}
      } while cursor != nil
      report=String(format:"OpenAI · UTC · сегодня $%.5f · месяц $%.5f · ",today,month)+now.formatted(date:.omitted,time:.shortened)
    } catch {report="Статистика · "+error.localizedDescription}
  }
}
struct AccountPanel:View {
  @ObservedObject var plan:ChatPlan
  @ObservedObject var api=Billing.shared
  @AppStorage("usage.keyID") var keyID=""
  @State private var message=""
  @State private var status=TranslationKey.status()
  @State private var entry=false; @State private var admin=false; @State private var confirm=false
  @State private var value=""; @State private var identifier=""
  private var exists:Bool { status != errSecItemNotFound }
  private func edit(_ mode:Bool) {
    value="";identifier=keyID;admin=mode;message="";entry=true
  }
  private func save() {
    do {
      if admin {
        guard identifier.wholeMatch(of:#/(?:key|keyproj|keysvcacct)_[a-zA-Z0-9_-]{3,128}/#) != nil else {throw Failure("Нужен ID ключа из панели OpenAI, не секрет sk-…")}
      }
      try TranslationKey.save(value,admin:admin)
      if admin {keyID=identifier;api.report="";Task{await api.sync()}}
      else {status=TranslationKey.status();api.checked="";Task{await api.verify()}}
      entry=false;value=""
    } catch {message=error.localizedDescription}
  }
  var body:some View {
    VStack(alignment:.leading,spacing:12) {
      Label(plan.connected ? "ChatGPT · выполнен вход" : "ChatGPT · вход в разделе Чуви",systemImage:"person.crop.circle")
      Text("Подписка используется для ответов. Аудио API оплачивается отдельно.").font(.callout).foregroundStyle(.secondary)
      Divider()
      HStack {
        Label(status==errSecSuccess ? "Ключ сохранён" : exists ? "Связка ключей недоступна" : "Ключ не задан",systemImage:"key")
        Spacer()
        if exists {Button("Проверить"){Task{await api.verify()}}.help("Проверить доступ к списку моделей без генерации")}
        Button(exists ? "Заменить" : "Добавить ключ"){edit(false)}
        if exists { Button("Удалить"){admin=false;confirm=true} }
      }
      if !api.checked.isEmpty {Text(api.checked).font(.callout)}
      TimelineView(.periodic(from:.now,by:5)){context in
        let day=Spending.key(context.date)
        let today=Spending.totals(day),month=Spending.totals(String(day.prefix(7)))
        VStack(alignment:.leading,spacing:6){
          Text("GameDub на этом Mac · оценка по всем ключам").bold()
          Text(String(format:"Сегодня ≈ $%.5f     За месяц ≈ $%.5f",today.values.reduce(0,+),month.values.reduce(0,+))).monospacedDigit()
          Text(["Распознавание","Синтез","Live","Перевод"].map{$0+String(format:" $%.5f",month[$0] ?? 0)}.joined(separator:" · ")).font(.caption)
        }
      }
      Divider()
      if !api.report.isEmpty {Text(api.report).font(.callout).lineLimit(2)}
      HStack {
        Button(keyID.isEmpty ? "Подключить статистику OpenAI…" : "Настройки статистики…"){edit(true)}
        if !keyID.isEmpty { Button("Обновить"){Task{await api.sync()}};Button("Отключить"){admin=true;confirm=true} }
        if api.busy {ProgressView().controlSize(.small)}
      }
      if !keyID.isEmpty {Text("Отдельный отчёт · "+keyID+" · каждые 15 мин").font(.caption)}
      if !entry && !message.isEmpty {Text(message)}
    }.controlSize(.regular).disabled(api.busy)
    .onAppear{if !plan.connected && !plan.busy {plan.perform("load")}}
    .sheet(isPresented:$entry){
      VStack(alignment:.leading,spacing:14){
        Text(admin ? "Статистика по ключу" : "Ключ API для Live и Чуви").font(.title2)
        if admin {
          Text("Необязательно. Admin API key даёт широкие права организации. Укажи ID рабочего ключа для отчёта. При его замене обнови ID отдельно.")
          TextField("ID рабочего ключа · key_…",text:$identifier)
        }
        SecureField(admin ? "Admin API key" : "API-ключ",text:$value)
        Text("Секрет хранится в Связке ключей этого Mac.").foregroundStyle(.secondary)
        Text(message).foregroundStyle(.orange)
        HStack{Spacer();Button("Отмена"){entry=false};Button("Сохранить и проверить"){save()}.disabled(value.isEmpty)}
      }.padding(24).frame(width:460).onDisappear{value=""}
    }
    .confirmationDialog(admin ? "Удалить ключ статистики?" : "Удалить ключ API?",isPresented:$confirm){
      Button("Удалить из Связки ключей",role:.destructive){
        do {
          try TranslationKey.remove(admin)
          if admin {keyID="";api.report=""} else {status=TranslationKey.status();api.checked=""}
        }catch{message=error.localizedDescription}
      }
    }
  }
}
