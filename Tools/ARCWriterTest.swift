import Foundation
import Darwin

@main struct ARCWriterTest {
  static func main() throws {
    var pair: [Int32] = [-1,-1]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    defer { for fd in pair { close(fd) } }
    for fd in pair { precondition(fcntl(fd, F_SETFL, O_NONBLOCK) == 0) }
    var yes: Int32 = 1
    precondition(setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0)
    var writer = ARCWriter()
    var sent = Data()
    var received = Data()
    func drain() {
      var bytes = [UInt8](repeating:0,count:3001)
      while true {
        let n = recv(pair[1], &bytes, bytes.count, 0)
        if n <= 0 { return }
        received.append(contentsOf:bytes.prefix(n))
      }
    }
    func push(_ i:Int, _ size:Int) throws {
      let block = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 + i) })
      try block.withUnsafeBytes { try writer.push($0,to:pair[0]) }
      sent.append(block)
    }
    func finish() throws {
      for _ in 0..<20 {
        drain()
        if writer.queued == 0 { return }
        try writer.flush(to:pair[0])
      }
      fatalError("queue did not drain")
    }
    for i in 0..<12 { try push(i,1920) }
    print("short stall",writer.bytesSent,"pending",writer.queued,"retries",writer.retries)
    precondition(writer.retries > 0 && writer.queued > 0)
    try finish()
    precondition(received == sent && writer.skippedFrames == 0)
    try push(12,16384)
    precondition(writer.bytesSent > received.count && writer.queued > 0)
    try finish()
    precondition(received == sent)
    for i in 13..<60 { try push(i,1920) }
    precondition(writer.queued <= 23040 && writer.skippedFrames > 0)
    try finish()
    precondition(received.count == sent.count-writer.skippedFrames*4 && received.suffix(1920)==sent.suffix(1920))
    print("long stall: dropped frames",writer.skippedFrames,"tail OK")
    close(pair[1]); pair[1] = -1
    do { try push(60,1920); fatalError("peer closed") }
    catch { print("closed:",error.localizedDescription) }
  }
}
