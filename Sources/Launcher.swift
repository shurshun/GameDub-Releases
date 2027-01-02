import SwiftUI
import AppKit
import Darwin

@main enum Launcher {
  static let reopen = Notification.Name("local.gamevoice.bioshock.showWindow")

  @MainActor static func main() {
    do {
      let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                           appropriateFor: nil, create: true).appendingPathComponent("GameDub")
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      // Keep the descriptor alive until process exit, including Sparkle shutdown.
      let fd = open(dir.appendingPathComponent("instance.lock").path,
                    O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw POSIXError(.EACCES) }
      let id = Bundle.main.bundleIdentifier!
      func others() -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
          !$0.isTerminated && $0.processIdentifier != getpid()
        }
      }
      for attempt in 0...20 {
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
          // Existing releases before build 39 never acquired the lock.
          if let legacy = others().first(where: { app in
            guard let url = app.bundleURL, let bundle = Bundle(url: url),
                  let version = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  let build = Int(version) else { return false }
            return build < 39
          }) {
            legacy.activate(options: [.activateAllWindows])
            return
          }
          GameDub.main()
          return
        }
        guard errno == EWOULDBLOCK || errno == EINTR else { throw POSIXError(.EIO) }
        if attempt < 20 { usleep(50000) }
      }
      DistributedNotificationCenter.default().postNotificationName(reopen, object:nil, userInfo:nil, deliverImmediately:true)
      others().first?.activate(options:[.activateAllWindows])
    } catch {
      _ = NSApplication.shared
      NSAlert(error:error).runModal()
    }
  }
}

extension Launcher {
  @MainActor private static var observer: NSObjectProtocol?

  @MainActor static func observeReopen(_ openWindow: OpenWindowAction) {
    guard observer == nil else { return }
    observer = DistributedNotificationCenter.default().addObserver(
      forName: reopen, object: nil, queue: .main
    ) { _ in
      Task { @MainActor in
        NSApp.activate()
        openWindow(id: "main")
        NSApp.windows.first { $0.canBecomeMain }?.deminiaturize(nil)
      }
    }
  }
}
