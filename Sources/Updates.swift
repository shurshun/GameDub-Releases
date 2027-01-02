import Sparkle
import SwiftUI

@MainActor final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate {
  private weak var model: Model?
  private var resumeInstall: (() -> Void)?
  private var started = false
  private lazy var controller = SPUStandardUpdaterController(
    startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
  @Published private(set) var canCheck = false
  @Published private(set) var pending = false

  func start(_ model: Model) {
    self.model = model
    guard !started else { return }
    started = true
    controller.startUpdater()
    let updater = controller.updater
    updater.publisher(for: \.canCheckForUpdates)
      .receive(on: RunLoop.main).assign(to: &$canCheck)
    if updater.automaticallyChecksForUpdates && !sessionActive {
      updater.checkForUpdatesInBackground()
    }
  }

  private var sessionActive: Bool { model?.running == true || model?.busy == true || model?.transfer != nil }
  func check() {
    guard canCheck, !sessionActive else { return }
    controller.checkForUpdates(nil)
  }

  func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
    if sessionActive { throw Failure("Останови сеанс перед проверкой обновлений.") }
  }

  func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
               untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
    guard sessionActive else { return false }
    resumeInstall = installHandler
    pending = true
    return true
  }

  func resumeIfIdle() {
    guard !sessionActive, let install = resumeInstall else { return }
    resumeInstall = nil
    pending = false
    install()
  }
}
