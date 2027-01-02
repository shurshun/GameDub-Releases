import Foundation
import WebRTC

// A short, bounded history stays in RAM. Only convert frames for a question.
final class XboxScreen: NSObject, RTCVideoRenderer, @unchecked Sendable {
  private let lock = NSLock()
  private var history = [(Date,RTCVideoFrame)]()
  private var last: RTCVideoFrame?
  private var received = Date.distantPast
  func setSize(_ size: CGSize) {}
  func renderFrame(_ frame: RTCVideoFrame?) {
    lock.withLock {
      received = Date()
      last = frame
      guard let frame else { history.removeAll(); return }
      history.removeAll { received.timeIntervalSince($0.0) > 3 }
      if received.timeIntervalSince(history.last?.0 ?? .distantPast) >= 0.5 {
        history.append((received,frame))
        if history.count > 6 { history.removeFirst() }
      }
    }
  }
  func image(earlier:Bool = false) -> [String:Any]? {
    let candidate:RTCVideoFrame? = lock.withLock {
      let now = Date()
      guard now.timeIntervalSince(received) < 2 else { return nil }
      if earlier {
        return history.first { (0.6...3).contains(now.timeIntervalSince($0.0)) }?.1
      }
      return last
    }
    guard let frame = candidate else { return nil }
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
