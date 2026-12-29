import CameraCore
import SwiftUI

struct Transfers: View {
  @Environment(Library.self) private var lib
  @State private var confirmClear = false
  private var history: [Item] {
    guard let session = lib.session else { return lib.items }
    return lib.items.filter { $0.device == session.id }
  }
  var body: some View {
    let history = self.history
    NavigationStack {
      List {
        Section("当前设备") {
          if let device = lib.session {
            LabeledContent("名称", value: device.model)
            LabeledContent("上次连接", value: lib.settings.lastConnectedAt.formatted(date: .abbreviated, time: .shortened))
          } else {
            ContentUnavailableView("尚未连接设备", systemImage: "externaldrive")
          }
        }
        Section("同步账本") {
          Label {
            LabeledContent("已成功同步", value: "\(SyncHistory.savedCount(history))")
          } icon: {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
          }
          Label {
            LabeledContent("失败或中断尝试", value: "\(lib.session == nil ? 0 : lib.interruptions)")
          } icon: {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
          }
        }
        Section {
          Button("清除当前设备的同步历史", role: .destructive) { confirmClear = true }
            .disabled(lib.session == nil || lib.running || lib.busy || lib.updatingHistory)
            .popover(
              isPresented: $confirmClear,
              attachmentAnchor: .rect(.bounds),
              arrowEdge: .bottom
            ) {
              VStack(alignment: .leading, spacing: 14) {
                Label("清除同步历史？", systemImage: "trash")
                  .font(.headline)
                  .foregroundStyle(.red)
                Text("清除后，这些照片和视频会重新被视为未同步，但不会删除已经复制到手机的文件。")
                  .font(.subheadline)
                  .foregroundStyle(.secondary)
                HStack {
                  Button("取消", role: .cancel) { confirmClear = false }
                  Spacer()
                  Button("确认清除", role: .destructive) {
                    confirmClear = false
                    Task { await lib.clearHistory() }
                  }
                  .buttonStyle(.borderedProminent)
                  .tint(.red)
                }
              }
              .padding(18)
              .frame(minWidth: 300, idealWidth: 330, maxWidth: 360)
              .presentationCompactAdaptation(.popover)
            }
        } footer: {
          Text("清除后已保存的项目重新计入新增。保留照片、文件、未完成任务和待核对项。")
        }
        Section("可靠性") {
          Label("相机请求串行，原件传输与保存分阶段执行", systemImage: "arrow.triangle.branch")
          Label("失败与中断不会标记成功", systemImage: "checkmark.shield")
          Label("按设备和保存位置分别记录成功项目", systemImage: "externaldrive.connected.to.line.below")
          Label("中断后可继续未完成的传输", systemImage: "arrow.clockwise")
        }
        if !history.isEmpty {
          Section {
            summary(history)
            if lib.running {
              Button(tr("暂停", "Pause")) { lib.pause() }.accessibilityIdentifier("pause")
            } else if lib.pendingTransferCount > 0 {
              Button(tr("继续", "Resume")) { Task { await lib.resumePendingTransfer() } }.accessibilityIdentifier("resume")
            }
          }
        }
        Section(tr("历史记录", "History")) {
          ForEach(history.reversed()) { x in row(x) }
        }
      }.navigationTitle(tr("同步记录", "Sync history"))
        .task { await lib.refreshHistory() }
        .refreshable { await lib.refreshHistory() }
    }
  }
  private func summary(_ history: [Item]) -> some View {
    let current = lib.current
    var total: Int64 = 0, done: Int64 = 0, known = true, saved = 0, count = 0
    for item in history where current.isEmpty || current.contains(item.id) {
      count += 1
      if let bytes = item.expected { total += bytes } else { known = false }
      done += progress(item)
      if item.state == .completed { saved += 1 }
    }
    let eta = lib.rates?.eta(remaining: known ? total - done : nil)
    return VStack(alignment: .leading, spacing: 10) {
      Text("\(saved) / \(count) " + tr("已保存", "saved")).font(.title2.bold())
        .accessibilityIdentifier("saved")
      if !known && lib.running {
        ProgressView(tr("正在传输，部分文件大小未知", "Transferring items of unknown size"))
      } else if count > 0 {
        ProgressView(value: Double(min(done, total)), total: Double(max(1, total)))
      }
      Text(sizeText(done) + " / " + (known ? sizeText(total) : "?"))
      if lib.running, let r = lib.rates {
        Text(
          String(
            format: tr("当前 %.2f · 平均 %.2f MB/s", "Now %.2f · Avg %.2f MB/s"), r.instant, r.average))
        Text("ETA " + (eta.map { String(format: "%.0f s", $0) } ?? "—"))
      }
    }.monospacedDigit()
  }
  private func progress(_ x: Item) -> Int64 {
    if lib.running, lib.rates?.active == x.id, x.state == .downloading {
      return lib.rates?.offset ?? x.done
    }
    return x.done
  }
  private func row(_ x: Item) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(x.outputName).font(.headline)
      Text(
        stateLabel(x.state.rawValue) + " · " + sizeText(progress(x)) + " · "
          + (x.targetName ?? stateLabel(x.destination.rawValue))
      ).font(.subheadline)
      if let path = x.fileReceipt { Text(path).font(.caption).foregroundStyle(.secondary) }
      if x.state == .completed && x.expected == nil {
        Text(tr("大小未知，仅完成格式与本地哈希检查", "Unknown length. Format and local hash checked.")).font(
          .caption)
      }
      if let reason = x.error { Text(stateLabel(reason)).foregroundStyle(.red) }
      if !lib.running {
        if x.state == .importing {
          Text(tr("保存结果尚未写入记录，请重开应用后核对。", "Reopen the app to check the save result."))
        } else if x.state == .importUnknown {
          Text(
            tr(
              "请先在相册或文件中核实，重试可能重复保存。",
              "Check Photos or Files first. Retrying may duplicate the original."))
          if x.destination == .photos {
            Button(tr("核对相册回执", "Check Photos receipt")) { Task { await lib.inspectReceipt(x) } }
          }
          Button(tr("确认已保存", "Confirm saved")) { Task { await lib.change(x, .completed) } }
          Button(tr("允许重试", "Allow retry")) { Task { await lib.change(x, .paused) } }
        } else if ![Stage.completed, .cancelled].contains(x.state) {
          HStack {
            Button(tr("重试", "Retry")) { Task { await lib.resume([x]) } }.disabled(x.device != lib.session?.id)
            Button(tr("取消并保留文件", "Cancel and keep file"), role: .destructive) {
              Task { await lib.change(x, .cancelled) }
            }
          }
        }
      }
    }.buttonStyle(.borderless).accessibilityIdentifier("history-" + x.state.rawValue)
  }
}
