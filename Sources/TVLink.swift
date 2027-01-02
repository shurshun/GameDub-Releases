import Foundation
import CryptoKit
import Security
import Darwin

// Each Mac has its own public identifier and a private audio key.
final class TVLink {
  private static let query: [String:Any] = [
    kSecClass as String:kSecClassGenericPassword,
    kSecAttrService as String:"local.gamedub.lg.1", kSecAttrAccount as String:"speech"
  ]
  static func saved() throws -> Data {
    var q=query
    q[kSecReturnData as String]=true
    var result: CFTypeRef?
    let status=SecItemCopyMatching(q as CFDictionary,&result)
    if status==errSecItemNotFound { throw Failure("Запроси код на экране телевизора") }
    guard status==errSecSuccess, let data=result as? Data, data.count==28 else {
      throw Failure("LG · нет доступа к Связке ключей")
    }
    return data
  }
  static func save(_ data:Data) throws {
    var q=query
    q[kSecValueData as String]=data
    q[kSecAttrAccessible as String]=kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    var s=SecItemAdd(q as CFDictionary,nil)
    if s==errSecDuplicateItem {
      s=SecItemUpdate(query as CFDictionary,[kSecValueData as String:data] as CFDictionary)
    }
    guard s==errSecSuccess else { throw Failure("LG · не удалось сохранить сопряжение") }
  }
  static func randomID() -> Data {
    SymmetricKey(size:.bits128).withUnsafeBytes { Data($0) }
  }
  // The PIN authorizes one exchange. Only the device ID and audio key go to Keychain.
  final class Pairing {
    private let socket: TVLink
    private let id = TVLink.randomID()
    private let key = P256.KeyAgreement.PrivateKey()
    private var tx: SymmetricKey?
    private var rx: SymmetricKey?
    private(set) var remaining = 3
    private let deadline = ProcessInfo.processInfo.systemUptime + 60
    var seconds: Int { max(0,Int(ceil(deadline - ProcessInfo.processInfo.systemUptime))) }

    init() throws { socket = try TVLink() }

    private func exchange(_ message: Data, accept: (Data) -> Bool) async throws -> Data {
      let start = ProcessInfo.processInfo.systemUptime
      var next = start
      while seconds > 0 {
        try Task.checkCancellation()
        let now = ProcessInfo.processInfo.systemUptime
        if now - start > 4 {
          throw Failure("LG не ответил. Проверь сеть и дождись окончания предыдущего кода.")
        }
        if now >= next {
          try socket.discover(message)
          next = now + 0.6
        }
        while let packet = socket.receivePairing() {
          if accept(packet) { return packet }
          if ProcessInfo.processInfo.systemUptime - now > 0.01 { break }
        }
        try await Task.sleep(nanoseconds: 40_000_000)
      }
      throw Failure("Код истёк. Запроси новый код.")
    }

    func request() async throws {
      let hello = Data("GDP2".utf8) + id + key.publicKey.x963Representation
      let prefix = Data("GDO2".utf8) + id
      let offer = try await exchange(hello) { $0.count == 85 && $0.starts(with: prefix) }
      let peer = try P256.KeyAgreement.PublicKey(x963Representation: offer.suffix(65))
      let shared = try key.sharedSecretFromKeyAgreement(with: peer)
      let material = shared.withUnsafeBytes { SymmetricKey(data: Data($0)) }
      let keys = Data(HMAC<SHA256>.authenticationCode(for: hello + offer, using: material))
      tx = SymmetricKey(data: keys.prefix(16))
      rx = SymmetricKey(data: keys.suffix(16))
    }

    func redeem(_ pin: String) async throws -> Data {
      guard let tx, let rx, remaining > 0 else { throw Failure("Запроси новый код на LG.") }
      guard pin.utf8.count == 4, pin.utf8.allSatisfy({ (48...57).contains($0) }) else {
        throw Failure("Введи 4 цифры с телевизора")
      }
      let box = try AES.GCM.seal(Data(pin.utf8), using: tx)
      guard let ciphertext = box.combined else { throw Failure("Ошибка сопряжения LG") }
      let message = Data("GDV2".utf8) + id + ciphertext
      var result = Data()
      _ = try await exchange(message) { packet in
        guard packet.starts(with: ciphertext.prefix(12)),
              let response = try? AES.GCM.SealedBox(combined: packet.dropFirst(12)),
              let plain = try? AES.GCM.open(response, using: rx) else { return false }
        result = plain
        return true
      }
      if result.count == 2, result.first == 1, let left = result.last {
        remaining = Int(left)
        throw Failure(remaining == 0 ? "Три ошибки. Дождись нового кода." : "Неверный код. Осталось попыток: \(remaining)")
      }
      guard result.count == 29, result.first == 0 else { throw Failure("LG · неверный ответ") }
      remaining = 0
      return Data(result.dropFirst())
    }

    func confirm(_ pin: String) async throws {
      let data = try await redeem(pin)
      let link = try TVLink()
      try link.start(data)
      while link.session == nil {
        try Task.checkCancellation()
        try link.poll(ProcessInfo.processInfo.systemUptime)
        try await Task.sleep(nanoseconds: 40_000_000)
      }
      try Task.checkCancellation()
      try TVLink.save(data)
    }
  }

  private func receivePairing() -> Data? {
    var r = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
    var bytes = [UInt8](repeating: 0, count: 128)
    let n = withUnsafeMutablePointer(to: &r) { p in
      p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        recvfrom(fd, &bytes, 128, 0, $0, &len)
      }
    }
    guard n > 0, r.sin_port == Self.port.bigEndian, targetHost.isEmpty || r.sin_addr.s_addr == inet_addr(targetHost) else { return nil }
    return Data(bytes.prefix(n))
  }

  static var target:String {
    UserDefaults.standard.bool(forKey:"lgManual") ? (UserDefaults.standard.string(forKey:"lgIPv4") ?? "").trimmingCharacters(in:.whitespacesAndNewlines) : ""
  }
  static var validTarget:Bool {
    guard UserDefaults.standard.bool(forKey:"lgManual") else { return true }
    var addr = in_addr()
    guard inet_pton(AF_INET,target,&addr) == 1 else { return false }
    let ip = UInt32(bigEndian:addr.s_addr)
    return (ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8) && ip & 255 != 255 && ip & 255 != 0
  }
  private let targetHost:String
  let fd:Int32

  private var hello=Data(), auth=Data()
  private var started=0.0, retried=0.0
  private var back:SymmetricKey?
  private(set) var session:Data?
  private(set) var address=""
  private(set) var ack=0.0, losses=0, underruns=0
  private(set) var highest=0
  static let port:UInt16=47932
  init() throws {
    guard UserDefaults.standard.bool(forKey:"lgRootConfirmed"), Self.validTarget else { throw Failure("LG · проверь root и IPv4") }
    targetHost = Self.target
    fd=socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP)
    var yes:Int32=1
    guard fd>=0,fcntl(fd,F_SETFL,O_NONBLOCK)==0,
      setsockopt(fd,SOL_SOCKET,SO_BROADCAST,&yes,4)==0 else {throw Failure("LG · нет сокета")}
  }
  deinit { if fd>=0 { Darwin.close(fd) } }
  private func discover(_ bytes:Data) throws {
    var ok=false
    var hosts = Set<String>()
    if !targetHost.isEmpty { hosts.insert(targetHost) }
    var list: UnsafeMutablePointer<ifaddrs>?
    if targetHost.isEmpty, getifaddrs(&list) == 0, let first = list {
      defer { freeifaddrs(first) }
      var cursor = list
      while let entry = cursor {
        let iface = entry.pointee
        cursor = iface.ifa_next
        guard iface.ifa_flags & UInt32(IFF_UP | IFF_BROADCAST) == UInt32(IFF_UP | IFF_BROADCAST),
              let addr = iface.ifa_addr, addr.pointee.sa_family == AF_INET,
              let mask = iface.ifa_netmask else { continue }
        let ip = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        let network = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
        let local = UInt32(bigEndian: ip)
        guard local >> 24 == 10 || local >> 20 == 0xac1 || local >> 16 == 0xc0a8 else { continue }
        hosts.insert(String(cString: inet_ntoa(in_addr(s_addr: ip | ~network))))
      }
    }
    for host in hosts {
      var addr=sockaddr_in()
      addr.sin_family=sa_family_t(AF_INET);addr.sin_len=UInt8(MemoryLayout<sockaddr_in>.size)
      addr.sin_port=Self.port.bigEndian;addr.sin_addr.s_addr=inet_addr(host)
      let n=withUnsafePointer(to:&addr) { p in p.withMemoryRebound(to:sockaddr.self,capacity:1) { a in
        bytes.withUnsafeBytes { sendto(fd,$0.baseAddress,$0.count,0,a,socklen_t(MemoryLayout<sockaddr_in>.size)) }
      }}
      if n==bytes.count {ok=true}
    }
    if !ok {throw Failure("LG · разреши доступ к локальной сети")}
  }
  func start(_ data:Data) throws {
    auth=Data(data.suffix(12))
    hello=Data("GDH1".utf8)+data.prefix(16)+Self.randomID()
    started=ProcessInfo.processInfo.systemUptime;retried=started
    try discover(hello)
  }
  func poll(_ now:Double) throws {
    for _ in 0..<10 {
      var r=sockaddr_in(),len=socklen_t(MemoryLayout<sockaddr_in>.size)
      var bytes=[UInt8](repeating:0,count:128)
      let n=withUnsafeMutablePointer(to:&r){p in p.withMemoryRebound(to:sockaddr.self,capacity:1){
        recvfrom(fd,&bytes,128,0,$0,&len)
      }}
      if n<0 {break}
      guard r.sin_port==Self.port.bigEndian, targetHost.isEmpty || r.sin_addr.s_addr == inet_addr(targetHost) else {continue}
      let packet=Data(bytes.prefix(n))
      if session==nil {
        guard n==48 else {continue}
        let seed=Data(HMAC<SHA256>.authenticationCode(for:hello+packet.prefix(16),using:SymmetricKey(data:auth)))
        guard HMAC<SHA256>.isValidAuthenticationCode(packet.suffix(32),authenticating:Data("GameDub LG 1".utf8),using:SymmetricKey(data:seed)) else {continue}
        address=String(cString:inet_ntoa(r.sin_addr))
        session=Data(seed.prefix(16));back=SymmetricKey(data:seed.suffix(16));ack=now
      } else if let back, let box=try? AES.GCM.SealedBox(combined:packet),
         let plain=try? AES.GCM.open(box,using:back),let line=String(data:plain,encoding:.utf8) {
        if line=="B" {throw Failure("LG · нажми Stop на другом Mac")}
        if line=="E" {throw Failure("LG · речевой выход занят или недоступен")}
        let fields=line.split(separator:" ")
        guard fields.count==4,fields[0]=="P",let seq=Int(fields[1]),seq>highest,
          let loss=Int(fields[2]),let under=Int(fields[3]) else {continue}
        highest=seq;ack=now;losses=loss;underruns=under
      }
    }
    if session==nil {
      if now-started>4 {throw Failure("LG · проверь сеть и код. После перезагрузки запроси новый код")}
      if now-retried>0.6 {try discover(hello);retried=now}
    }
  }
}
