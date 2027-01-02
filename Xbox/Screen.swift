import Foundation
import WebRTC

// Only retain the newest decoder buffer. Conversion happens on demand.
final class XboxScreen: NSObject, RTCVideoRenderer, @unchecked Sendable {
  private let lock = NSLock()
  private var last: RTCVideoFrame?
  private var received = Date.distantPast
  func setSize(_ size: CGSize) {}
  func renderFrame(_ frame: RTCVideoFrame?) {
    lock.withLock { last = frame; received = Date() }
  }
  func image() -> [String:Any]? {
    guard let frame = lock.withLock({ Date().timeIntervalSince(received) < 2 ? last : nil }) else { return nil }
    let b = frame.buffer.toI420()
    let w = Int(b.width), h = Int(b.height)
    guard w > 0, h > 0, w <= 3840, h <= 2160, w%2 == 0, h%2 == 0 else { return nil }
    var data = Data(capacity:w*h*3/2)
    func plane(_ ptr: UnsafePointer<UInt8>, _ stride: Int32, _ scale: Int) {
      for y in 0..<(h/scale) { data.append(ptr.advanced(by:y*Int(stride)),count:w/scale) }
    }
    plane(b.dataY,b.strideY,1)
    plane(b.dataU,b.strideU,2)
    plane(b.dataV,b.strideV,2)
    return ["image":data.base64EncodedString(),"w":w,"h":h]
  }
}
