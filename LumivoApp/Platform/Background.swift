@preconcurrency import BackgroundTasks
import UIKit

@MainActor final class Background {
  private var short: UIBackgroundTaskIdentifier = .invalid
  private var active: BGTask?
  private var wanted = false
  private let identifier = (Bundle.main.bundleIdentifier ?? "local.Lumivo") + ".import"
  var expired: (() -> Void)?
  func register() {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) {
          [weak self] task in
          MainActor.assumeIsolated {
            guard let self, self.wanted, let job = task as? BGContinuedProcessingTask else {
              task.setTaskCompleted(success: false)
              return
            }
            self.active = job
            job.expirationHandler = { [weak self] in Task { @MainActor in self?.expired?() } }
          }
        }
      }
    #endif
  }
  func begin() {
    wanted = true
    #if compiler(>=6.2)
      if #available(iOS 26.0, *) {
        let request = BGContinuedProcessingTaskRequest(
          identifier: identifier, title: "Lumivo", subtitle: tr("正在保存原件", "Saving originals"))
        request.strategy = .fail
        try? BGTaskScheduler.shared.submit(request)
      }
    #endif
  }
  func update(_ done: Int, _ total: Int) {
    #if compiler(>=6.2)
      if #available(iOS 26.0, *), let job = active as? BGContinuedProcessingTask {
        job.progress.totalUnitCount = Int64(max(1, total))
        job.progress.completedUnitCount = Int64(done)
      }
    #endif
  }
  func background() {
    guard wanted, active == nil, short == .invalid else { return }
    short = UIApplication.shared.beginBackgroundTask(withName: "Lumivo checkpoint") { [weak self] in
      Task { @MainActor in self?.endShort() }
    }
    expired?()
  }
  private func endShort() {
    if short != .invalid {
      UIApplication.shared.endBackgroundTask(short)
      short = .invalid
    }
  }
  func end(_ ok: Bool) {
    wanted = false
    active?.setTaskCompleted(success: ok)
    active = nil
    endShort()
  }
}
