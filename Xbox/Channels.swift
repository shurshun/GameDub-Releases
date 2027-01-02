import Foundation
import QuartzCore
import WebRTC

/// Base wrapper for an RTCDataChannel (Greenlight channel/channel.ts).
class DataChannel: NSObject, RTCDataChannelDelegate {
  let name: String
  let channel: RTCDataChannel
  let queue: DispatchQueue
  var onOpen: (() -> Void)?
  /// Sees what the default `didReceive` gets, i.e. messages no subclass handles; probe hook.
  var onUnhandled: ((Data) -> Void)?

  struct SetupError: LocalizedError {
    let what: String
    var errorDescription: String? { "Couldn't set up the connection (\(what))." }
  }

  init(
    pc: RTCPeerConnection, name: String, protocolName: String, ordered: Bool = true,
    maxRetransmits: Int? = nil, queue: DispatchQueue
  ) throws {
    self.name = name
    self.queue = queue
    let cfg = RTCDataChannelConfiguration()
    cfg.isOrdered = ordered
    if let maxRetransmits { cfg.maxRetransmits = Int32(maxRetransmits) }
    cfg.`protocol` = protocolName
    guard let channel = pc.dataChannel(forLabel: name, configuration: cfg) else {
      throw SetupError(what: "data channel \(name)")
    }
    self.channel = channel
    super.init()
    channel.delegate = self
  }

  var isOpen: Bool { channel.readyState == .open }

  /// Greenlight sends strings as UTF-8 *binary* frames (TextEncoder); we do the same.
  func send(_ text: String) { send(Data(text.utf8)) }

  func send(_ data: Data) {
    guard isOpen else { return }
    channel.sendData(RTCDataBuffer(data: data, isBinary: true))
  }

  func sendJSON(_ obj: [String: Any]) {
    send(String(data: HTTP.jsonBody(obj), encoding: .utf8)!)
  }

  func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
    if dataChannel.readyState == .open {
      queue.async {
        self.didOpen()
        self.onOpen?()
      }
    }
  }

  func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    let d = buffer.data
    queue.async { self.didReceive(d, binary: buffer.isBinary) }
  }

  func didOpen() {}
  func didReceive(_ data: Data, binary: Bool) {
    onUnhandled?(data)
  }
  func close() { channel.close() }
}

/// `control` channel: authorization, gamepad add/remove, keyframe requests.
final class ControlChannel: DataChannel {
  init(pc: RTCPeerConnection, queue: DispatchQueue) throws {
    try super.init(pc: pc, name: "control", protocolName: "controlV1", queue: queue)
  }

  func sendAuthorization() {
    sendJSON([
      "message": "authorizationRequest", "accessKey": "4BDB3609-C1F1-4195-9B37-FEFF45DA8B8E",
    ])
  }
  func gamepadChanged(added: Bool) {
    sendJSON(["message": "gamepadChanged", "gamepadIndex": 0, "wasAdded": added])
  }

  /// Asks the server for a resolution tier: "720", "720HQ", "1080", "1080HQ" or "1440".
  func requestResolution(_ alias: String) {
    sendJSON(["message": "userRequestedResolutionUpdate", "resolutionAlias": alias])
  }

}

/// `message` channel: handshake, client config, transactions (Greenlight channel/message.ts + handler.ts).
final class MessageChannel: DataChannel {
  var onHandshake: (() -> Void)?
  var onServerDisconnect: ((String) -> Void)?
  var onDialog: ((_ id: String, _ title: String, _ text: String, _ buttons: [String]) -> Void)?
  var requestedSize: (width: Int, height: Int) = (1920, 1080)
  /// Content of the clientdevicecapabilities message (Greenlight sends `{}`); probe hook.
  var deviceCapabilities: [String: Any] = [:]
  /// Extra (target, content) messages sent after the standard configuration; probe hook.
  var extraMessages: [(String, [String: Any])] = []

  init(pc: RTCPeerConnection, queue: DispatchQueue) throws {
    try super.init(pc: pc, name: "message", protocolName: "messageV1", queue: queue)
  }

  override func didOpen() {
    sendJSON([
      "type": "Handshake", "version": "messageV1", "id": "be0bfc6d-1e83-4c8a-90ed-fa8601c5a179",
      "cv": "0",
    ])
  }

  override func didReceive(_ data: Data, binary: Bool) {
    guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
      let type = obj["type"] as? String
    else {
      return
    }
    switch type {
    case "HandshakeAck":
      onHandshake?()
      sendConfig()
    case "TransactionStart", "Message":
      handle(obj)
    default:
      break
    }
  }

  func message(_ target: String, _ content: [String: Any]) -> [String: Any] {
    [
      "type": "Message", "content": String(data: HTTP.jsonBody(content), encoding: .utf8)!,
      "id": UUID().uuidString.lowercased(), "target": target, "cv": "",
    ]
  }

  func sendConfig() {
    sendJSON(
      message("/streaming/systemUi/configuration", ["version": [0, 2, 0], "systemUis": [Int]()]))
    sendJSON(
      message(
        "/streaming/properties/clientappinstallidchanged",
        ["clientAppInstallId": "c97d7ee0-73b2-4239-bf1d-9d805a338429"]))
    sendJSON(message("/streaming/characteristics/orientationchanged", ["orientation": 0]))
    sendJSON(
      message("/streaming/characteristics/touchinputenabledchanged", ["touchInputEnabled": false]))
    sendJSON(message("/streaming/characteristics/clientdevicecapabilities", deviceCapabilities))
    sendDimensions()
    for (target, content) in extraMessages { sendJSON(message(target, content)) }
  }

  func sendDimensions() {
    let (w, h) = requestedSize
    sendJSON(
      message(
        "/streaming/characteristics/dimensionschanged",
        [
          "horizontal": w, "vertical": h, "preferredWidth": w, "preferredHeight": h,
          "safeAreaLeft": 0, "safeAreaTop": 0, "safeAreaRight": w, "safeAreaBottom": h,
          "supportsCustomResolution": true,
        ]))
  }

  static func disconnectStatus(_ content: [String: Any]) -> String {
    let prefix = "Xbox завершил Remote Play"
    for key in ["reason", "reasonCode", "disconnectReason", "code", "errorCode"] {
      guard let value = content.first(where: { $0.key.lowercased() == key.lowercased() })?.value else { continue }
      let code = (value as? String) ?? (value as? NSNumber)?.stringValue ?? ""
      if code == "KickForNoClientConnection" {
        return prefix + " · Xbox не получил сигнал клиента (KickForNoClientConnection)"
      }
      if code.range(of: #"^([A-Za-z][A-Za-z_]{1,47}|-?[0-9]{1,12}|0x[0-9a-fA-F]{1,8})$"#, options: .regularExpression) != nil {
        return prefix + " · " + code
      }
    }
    return prefix + " · причина не указана"
  }

  private func handle(_ obj: [String: Any]) {
    let target = obj["target"] as? String ?? ""
    let id = obj["id"] as? String ?? ""
    let content =
      (obj["content"] as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
      as? [String: Any] ?? [:]
    switch target {
    case "/streaming/sessionLifetimeManagement/serverInitiatedDisconnect":
      completeTransaction(id, "")
      let details = obj["content"] as? [String: Any] ?? content
      onServerDisconnect?(Self.disconnectStatus(details.isEmpty ? obj : details))
    case "/streaming/properties/titleinfo":
      break
    case "/streaming/systemUi/messages/ShowMessageDialog":
      let title = content["TitleText"] as? String ?? ""
      let text = content["ContentText"] as? String ?? ""
      var buttons: [String] = []
      for k in ["CommandLabel1", "CommandLabel2", "CommandLabel3"] {
        if let b = content[k] as? String, !b.isEmpty { buttons.append(b) }
      }
      onDialog?(id, title, text, buttons)
    default:
      break
    }
  }

  /// Greenlight sends `JSON.stringify(data)` as content (so "" becomes "\"\"").
  func completeTransaction(_ id: String, _ content: Any) {
    let c: String
    if let s = content as? String {
      c = String(data: (try? JSONEncoder().encode(s)) ?? Data("\"\"".utf8), encoding: .utf8)!
    } else {
      c = String(data: HTTP.jsonBody(content), encoding: .utf8)!
    }
    sendJSON(["type": "TransactionComplete", "content": c, "id": id, "cv": ""])
  }
}

/// `input` channel: binary input reports out; vibration + server metadata in.
final class InputChannel: DataChannel {
  let start = CACurrentMediaTime()
  init(pc: RTCPeerConnection, queue: DispatchQueue) throws {
    try super.init(pc: pc, name: "input", protocolName: "1.0", queue: queue)
  }

  private var now: Double { (CACurrentMediaTime() - start) * 1000 }
  func sendClientMetadata() {
    send(InputPacket.clientMetadata(sequence: 0, timestampMs: now, maxTouchPoints: 1))
  }
  func sendNeutral(_ sequence: UInt32) {
    send(InputPacket.neutral(sequence: sequence, timestampMs: now))
  }
}
final class ChatChannel: DataChannel {
  init(pc: RTCPeerConnection, queue: DispatchQueue) throws {
    try super.init(pc: pc, name: "chat", protocolName: "chatV1", queue: queue)
  }
}
enum ReportType: UInt16 {
  case none = 0
  case metadata = 1
  case gamepad = 2
  case pointer = 4
  case clientMetadata = 8
  case serverMetadata = 16
  case mouse = 32
  case keyboard = 64
  case vibration = 128
  case sensor = 256
}

struct ByteWriter {
  var data = Data()
  mutating func u8(_ v: UInt8) { data.append(v) }
  mutating func u16(_ v: UInt16) {
    withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
  }
  mutating func i16(_ v: Int16) {
    withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
  }
  mutating func u32(_ v: UInt32) {
    withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
  }
  mutating func u64(_ v: UInt64) {
    withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
  }
  mutating func u32be(_ v: UInt32) {
    withUnsafeBytes(of: v.bigEndian) { data.append(contentsOf: $0) }
  }
  mutating func i32(_ v: Int32) {
    withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) }
  }
  mutating func f64(_ v: Double) {
    withUnsafeBytes(of: v.bitPattern.littleEndian) { data.append(contentsOf: $0) }
  }
}

enum InputPacket {
  static func neutral(sequence: UInt32, timestampMs: Double) -> Data {
    var w = ByteWriter()
    header(&w, type: ReportType.gamepad.rawValue, sequence: sequence, timestampMs: timestampMs)
    w.u8(1)
    w.u8(0)
    w.u16(0)
    for _ in 0..<4 { w.i16(0) }
    w.u16(0)
    w.u16(0)
    w.u32(1)
    w.u32be(1)
    return w.data
  }
  private static func header(
    _ w: inout ByteWriter, type: UInt16, sequence: UInt32, timestampMs: Double
  ) {
    w.u16(type)
    w.u32(sequence)
    w.f64(timestampMs)
  }
  /// Client metadata report sent once when the input channel starts (15 bytes).
  static func clientMetadata(sequence: UInt32, timestampMs: Double, maxTouchPoints: UInt8 = 1)
    -> Data
  {
    var w = ByteWriter()
    header(
      &w, type: ReportType.clientMetadata.rawValue, sequence: sequence, timestampMs: timestampMs)
    w.u8(maxTouchPoints)
    return w.data
  }
}
