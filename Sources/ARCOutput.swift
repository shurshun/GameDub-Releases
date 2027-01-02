import AVFoundation
import Darwin
import CryptoKit

// Owned by the session's main queue. A short write can end inside a PCM
// frame, so retry the exact byte suffix before sending the next block.
struct ARCWriter {
  private static let frameBytes = 4
  private static let maxQueued = 48000 * frameBytes * 120 / 1000
  private var pending = Data()
  private(set) var bytesSent = 0
  private(set) var retries = 0
  private(set) var skippedFrames = 0
  var queued: Int { pending.count }

  private mutating func write(_ bytes: UnsafeRawBufferPointer, to fd: Int32) throws -> Int {
    var sent = 0
    while sent < bytes.count {
      let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
      if n > 0 {
        sent += n
        bytesSent += n
        continue
      }
      let code = n == 0 ? EPIPE : errno
      if code == EINTR { continue }
      if code == EAGAIN || code == EWOULDBLOCK || code == ENOBUFS {
        retries += 1
        break
      }
      throw Failure("LG · ошибка передачи SSH (errno \(code))")
    }
    return sent
  }

  mutating func flush(to fd: Int32) throws {
    guard !pending.isEmpty else { return }
    let data = pending
    let n = try data.withUnsafeBytes { try write($0, to: fd) }
    pending.removeFirst(n)
    if pending.isEmpty { pending = Data() }
  }

  mutating func push(_ bytes: UnsafeRawBufferPointer, to fd: Int32) throws {
    try flush(to: fd)
    let n = pending.isEmpty ? try write(bytes, to: fd) : 0
    guard n < bytes.count else { return }
    pending.append(bytes.baseAddress!.advanced(by:n).assumingMemoryBound(to:UInt8.self), count:bytes.count-n)
    // Under sustained pressure preserve the partially written frame and only
    // the latest complete frames. Never replay seconds of stale dialogue.
    if pending.count > Self.maxQueued {
      let prefix = pending.count % Self.frameBytes
      let skip = (pending.count - Self.maxQueued + Self.frameBytes - 1) / Self.frameBytes
      let start = pending.startIndex + prefix
      pending.removeSubrange(start..<(start + skip * Self.frameBytes))
      skippedFrames += skip
    }
  }
}

// One 5 ms stereo block per packet, below the LAN MTU even with the GCM tag.
// Each SSH session supplies a fresh key. Sequence numbers never wrap under it.
private final class TVDatagrams {
  private var fd: Int32 = -1
  private var key: SymmetricKey?
  private var sequence: UInt32 = 0
  private var partial = Data()
  private(set) var sent = 0
  private(set) var dropped = 0

  func connect(shared:Int32? = nil, host:String = ARCOutput.host, port: UInt16, secret: Data) throws {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr(host)
    fd = shared.map { dup($0) } ?? socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure("LG · нет сокета UDP") }
    let rc = withUnsafePointer(to:&addr) { p in
      p.withMemoryRebound(to:sockaddr.self,capacity:1) {
        Darwin.connect(fd,$0,socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard rc == 0 else { throw Failure("LG · нет маршрута UDP") }
    key = SymmetricKey(data:secret)
  }

  func push(_ input: UnsafeRawBufferPointer) throws {
    guard let key else { throw Failure("LG · UDP не готов") }
    partial.append(contentsOf:input)
    while partial.count >= 960 {
      guard sequence < UInt32.max else { throw Failure("LG · обнови сеанс UDP") }
      var nonce = Data(repeating:0,count:8)
      withUnsafeBytes(of:sequence.bigEndian) { nonce.append(contentsOf:$0) }
      sequence += 1
      let sealed = try AES.GCM.seal(partial.prefix(960),using:key,nonce:AES.GCM.Nonce(data:nonce))
      guard let packet = sealed.combined else { throw Failure("LG · ошибка упаковки UDP") }
      let n = packet.withUnsafeBytes { Darwin.send(fd,$0.baseAddress!,$0.count,0) }
      if n == packet.count { sent += 1 }
      else {
        let code = errno
        guard code == EAGAIN || code == ENOBUFS || code == EINTR else {
          throw Failure("LG · ошибка UDP (errno \(code))")
        }
        dropped += 1
      }
      partial.removeFirst(960)
    }
  }

  func finish() {
    guard let key,fd>=0,let nonce=try? AES.GCM.Nonce(data:Data(repeating:255,count:12)),
      let packet=try? AES.GCM.seal(Data([83]),using:key,nonce:nonce).combined else {return}
    packet.withUnsafeBytes { b in
      for _ in 0..<3 { _ = Darwin.send(fd,b.baseAddress,b.count,0) }
    }
  }
  deinit { if fd >= 0 { Darwin.close(fd) } }
}

// One connection per session. The TV process exists only while it receives PCM.
final class ARCOutput {
  static let id = UInt32.max - 1
  static var knownHosts: URL {
    Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("LG.known_hosts")
  }
  static var host: String {
    let configured = UserDefaults.standard.string(forKey: "lgIPv4")?.trimmingCharacters(in: .whitespaces) ?? ""
    let legacy = (try? String(contentsOf: knownHosts, encoding: .utf8))?.split(separator: " ").first.map(String.init)
    let value = configured.isEmpty ? (legacy ?? "") : configured
    var ip = in_addr()
    return inet_pton(AF_INET, value, &ip) == 1 ? value : ""
  }
  static let name = "LG TV → Sony ARC · UDP"
  static let sshID = UInt32.max - 2
  static let sshName = "LG TV → Sony ARC · SSH"
  static let alsaID = UInt32.max - 3
  static let alsaName = "LG TV → Sony ARC · ALSA"
  static let speechID = UInt32.max - 4
  static let speechName = "LG webOS · Только озвучка"
  static func handles(_ id: UInt32) -> Bool {
    [Self.id, sshID, alsaID, speechID].contains(id)
  }
  let speechOnly: Bool
  private let direct: Bool
  private var udp: TVDatagrams?
  private var service:TVLink?
  var connectedTV:String { service?.address ?? "" }
  var confirmedAudio:Bool { (service?.highest ?? 0)>0 }
  private var header = Data()
  private var missing = 0
  private var gapCount: Int?
  private var lastAudioAck = 0.0
  init(output: UInt32) {
    speechOnly = output == Self.speechID
    direct = output == Self.alsaID || speechOnly
    udp = output == Self.sshID ? nil : TVDatagrams()
  }
  static let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
  private let process = Process()
  private var playbackActivity: NSObjectProtocol?
  private var underruns = 0
  private var fd: Int32 = -1
  private(set) var ready = false
  private var firstSound = false
  private var lastReply = 0.0
  private var lastWrite = 0.0
  private var writer = ARCWriter()
  private var longestGap = 0
  private var words = [Int16](repeating: 0, count: 8192)
  var status: String {
    if !ready { return speechOnly ? "LG · ищу приёмник…" : "LG · подключение по SSH…" }
    if !firstSound { return speechOnly ? "LG · жду реплику · игра по HDMI" : "LG · жду звук" }
    if let udp {
      let mode = speechOnly ? "Только реплики · UDP" : (direct ? "UDP → ALSA" : "UDP")
      return "LG webOS · \(mode) · 48 кГц · \(udp.sent / 200) с · срывов \(underruns)\nПотери пакетов \(missing) · пропусков на Mac \(udp.dropped) · пауза до \(longestGap) мс"
    }
    return "LG webOS · SSH · 48 кГц · \(writer.bytesSent / 192000) с · срывов \(underruns) · пауза до \(longestGap) мс"
      + (writer.retries > 0 ? "\nSSH · повторов записи \(writer.retries) · пропущено \(writer.skippedFrames / 48) мс" : "")
  }

  // ES5 for the Node runtime shipped with this TV. A silent SSH connection must
  // never keep the PulseAudio sink open after a network failure.
  private static let udpReceiver = """
  // Only the authenticated SSH peer can obtain the per-session key and port.
  var crypto = require("crypto"), key = crypto.randomBytes(16);
  var route = process.env.SSH_CONNECTION.split(" ");
  var udp = require("dgram").createSocket("udp4");
  var next = 0, highest = -1, queue = Object.create(null);
  var silence = new Buffer(960);
  silence.fill(0);
  udp.on("error", stop);
  udp.on("message", function(packet, peer) {
    if (peer.address !== route[0] || packet.length !== 988) return;
    var seq = packet.readUInt32BE(8);
    if (seq < next || queue[seq]) return;
    var pcm;
    try {
      var decrypt = crypto.createDecipheriv("aes-128-gcm",key,packet.slice(0,12));
      decrypt.setAuthTag(packet.slice(972));
      pcm = Buffer.concat([decrypt.update(packet.slice(12,972)),decrypt.final()]);
    } catch (e) { return; }
    if (pcm.length !== 960) return;
    if (seq-next > 24) {
      queue = Object.create(null);
      process.stdout.write("G"+(seq-next)+";");
      next = seq;
    }
    highest = Math.max(seq,highest);
    queue[seq] = pcm;
    // Wait up to three more packets for reordering before concealing a gap.
    while (queue[next] || highest-next >= 3) {
      if (queue[next]) {
        play(queue[next]);
        delete queue[next];
      } else {
        play(silence);
        process.stdout.write("G1;");
      }
      next++;
    }
  });
  udp.bind(0,route[2],function(){
    var header = new Buffer(19);
    header[0] = 71;
    header.writeUInt16BE(udp.address().port,1);
    key.copy(header,3);
    process.stdout.write(header);
    heartbeat();
  });
  """
  private var receiver: String {
    let player = direct ? """
      "/usr/bin/aplay", ["-D","\(speechOnly ? "hw:0,7" : "hw:0,6")","-t","raw","-f","S16_LE","-c","2","-r","48000",
        "--period-size=512","--buffer-size=2048"]
      """ : """
      "/usr/bin/pacat", ["--verbose","--playback","--raw","--format=s16le","--rate=48000","--channels=2",
        "--device=pcm_output","--latency-msec=150","--process-time-msec=10"]
      """
    let transport = udp != nil ? Self.udpReceiver :
      "process.stdin.on(\"data\",play); process.stdout.write(\"R\"); heartbeat();"
    return """
  exec /usr/bin/node -e '
  var player, last = Date.now(), started = false;
  function stop() {
    if (player) player.kill("SIGTERM");
    process.exit(0);
  }
  process.on("SIGHUP", stop);
  process.on("SIGTERM", stop);
  process.stdout.on("error", stop);
  process.stdin.on("end", stop);
  process.stdin.on("error", stop);
  process.stdin.resume();
  function play(chunk) {
    last = Date.now();
    if (!player) {
      process.env.LC_ALL = "C";
      player = require("child_process").spawn(\(player),
        {stdio:["pipe","ignore","pipe"], env:process.env});
      var tail = "";
      player.stderr.on("data", function(bytes) {
        var lines = (tail + bytes.toString()).split(/[\\r\\n]/);
        tail = lines.pop().slice(-128);
        lines.forEach(function(line) {
          if (/underrun/i.test(line)) process.stdout.write("U");
        });
      });
      player.on("exit", stop);
      player.on("error", stop);
      player.stdin.on("error", stop);
      player.stdin.on("drain", function(){ process.stdin.resume(); });
    }
    if (typeof udp !== "undefined" && player.stdin.bufferSize > 23040) return stop();
    if (!player.stdin.write(chunk) && typeof udp === "undefined") process.stdin.pause();
    started = true;
  }
  function heartbeat() {
    setInterval(function() {
      if (Date.now()-last > (started ? 1000 : 90000)) stop();
      process.stdout.write(started ? "P" : "A");
    }, 250);
  }
  \(transport)'
  """
  }

  func open(_ root: URL) throws {
    if speechOnly {
      let link=try TVLink()
      try link.start(TVLink.saved())
      service=link
      playbackActivity=ProcessInfo.processInfo.beginActivity(options:[.userInitiatedAllowingIdleSystemSleep,.latencyCritical],reason:"GameDub LG")
      return
    }
    var pair = [Int32](repeating: -1, count: 2)
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else { throw Failure("LG · нет канала связи") }
    fd = pair[0]
    let child = FileHandle(fileDescriptor: pair[1], closeOnDealloc: true)
    defer { try? child.close() }
    var yes: Int32 = 1
    guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0,
          fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure("LG · ошибка сокета") }
    let key = Self.knownHosts
    guard !Self.host.isEmpty else { throw Failure("Укажи IPv4 телевизора LG для SSH.") }
    guard FileManager.default.fileExists(atPath: key.path) else {
      throw Failure("Для SSH нужен проверенный LG.known_hosts рядом с приложением.")
    }
    process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    process.arguments = ["-T","-o","BatchMode=yes","-o","ConnectTimeout=5","-o","ServerAliveInterval=2",
      "-o","ServerAliveCountMax=2","-o","Compression=no","-o","ClearAllForwardings=yes",
      "-o","ForwardAgent=no","-o","ControlPath=none","-o","StrictHostKeyChecking=yes",
      "-o","UserKnownHostsFile=\"\(key.path)\"","root@"+Self.host,receiver]
    process.standardInput = child
    process.standardOutput = child
    process.standardError = FileHandle.nullDevice
    try process.run()
    // Manual rendering has no active Mac audio output to keep App Nap away.
    playbackActivity = ProcessInfo.processInfo.beginActivity(
      options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
      reason: "GameDub: real-time audio to LG ARC")
    lastReply = ProcessInfo.processInfo.systemUptime
  }

  func check(_ now: Double) throws {
    if let service {
      try service.poll(now)
      if !ready, let secret=service.session {
        try udp?.connect(shared:service.fd,host:service.address,port:TVLink.port,secret:secret)
        ready=true
      }
      missing=service.losses;underruns=service.underruns
      if firstSound && (now-max(service.ack,lastAudioAck)>1.6 || now-lastWrite>0.8) {
        throw Failure("LG · нет подтверждения звука")
      }
      return
    }
    var replies = [UInt8](repeating:0,count:128)
    let n = Darwin.recv(fd, &replies, replies.count, 0)
    if n < 0 {
      let code = errno
      if code != EAGAIN && code != EWOULDBLOCK && code != EINTR {
        throw Failure("LG · ошибка ответа SSH (errno \(code))")
      }
    }
    if n > 0 {
      for byte in replies.prefix(n) {
        if !ready {
          if let udp {
            header.append(byte)
            guard header[0] == 71 else { throw Failure("LG · ошибка запуска UDP") }
            if header.count == 19 {
              try udp.connect(port: UInt16(header[1]) << 8 | UInt16(header[2]), secret:header.suffix(16))
              header.resetBytes(in:0..<header.count)
              ready = true
            }
          } else { ready = byte == 82 }
        } else if byte == 85 { underruns += 1 }
        else if byte == 80 { lastAudioAck = now }
        else if byte == 71 { gapCount = 0 }
        else if let count = gapCount {
          if byte == 59 { missing += count; gapCount = nil }
          else if (48...57).contains(byte) && count < 1000000000 { gapCount = count * 10 + Int(byte - 48) }
          else { gapCount = nil }
        }
      }
      lastReply = now
    }
    guard process.isRunning, n != 0, now - lastReply < (ready ? 2 : 8) else {
      throw Failure(ready ? "LG · соединение потеряно" : "LG · проверь сеть и SSH на \(Self.host)")
    }
    if udp != nil && firstSound && now - lastAudioAck > 1.6 {
      throw Failure("LG · нет подтверждения UDP. Проверь сеть или выбери SSH.")
    }
    if firstSound && now - lastWrite > 0.8 { throw Failure("LG · игровой поток остановился") }
    if writer.queued > 0 {
      let before = writer.bytesSent
      try writer.flush(to: fd)
      if writer.bytesSent > before { noteWrite(now) }
    }
  }

  func send(_ buffer: AVAudioPCMBuffer) throws {
    guard ready, let data = buffer.floatChannelData else { return }
    let count = Int(buffer.frameLength) * 2
    guard count > 0, count <= words.count else { throw Failure("LG · ошибка размера блока") }
    var audible = false
    for i in 0..<count {
      let x = data[i % 2][i / 2]
      if abs(x) > 0.0002 { audible = true }
      words[i] = Int16(clamping: Int(max(-1.26,min(1.26,x)) * 26000))
    }
    // Keep the watchdog and playback clock alive even before the first match.
    guard speechOnly || firstSound || audible else { return }
    if let udp {
      let now = ProcessInfo.processInfo.systemUptime
      if !firstSound { lastAudioAck = now }
      try words.withUnsafeBytes { try udp.push(UnsafeRawBufferPointer(rebasing:$0.prefix(count*2))) }
      noteWrite(now)
      firstSound = true
      return
    }
    let before = writer.bytesSent
    try words.withUnsafeBytes { try writer.push(UnsafeRawBufferPointer(rebasing: $0.prefix(count * 2)), to:fd) }
    if !firstSound || writer.bytesSent > before { noteWrite(ProcessInfo.processInfo.systemUptime) }
    firstSound = true
  }

  private func noteWrite(_ now: Double) {
    if lastWrite > 0 { longestGap = max(longestGap, Int((now-lastWrite)*1000)) }
    lastWrite = now
  }

  func stop() {
    if let playbackActivity {
      ProcessInfo.processInfo.endActivity(playbackActivity)
      self.playbackActivity = nil
    }
    if service != nil { udp?.finish();udp=nil;service=nil;ready=false }
    guard fd >= 0 else { return }
    udp = nil
    writer = ARCWriter()
    shutdown(fd, SHUT_RDWR)
    Darwin.close(fd)
    fd = -1
    if process.isRunning { process.terminate() }
  }
  deinit { stop() }
}
