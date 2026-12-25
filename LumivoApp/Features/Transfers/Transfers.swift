import CameraCore
import SwiftUI

struct Transfers: View {
  @Environment(Library.self) private var lib
  private var resumable: [Item] {
    lib.items.filter {
      $0.device == lib.session?.id
        && [.paused, .queued, .readyToImport, .resolving, .downloading, .verifying].contains(
          $0.state)
    }
  }
  var body: some View {
    NavigationStack {
      List {
        Section {
          summary
          if lib.running {
            Button(tr("暂停", "Pause")) { lib.pause() }.accessibilityIdentifier("pause")
          } else if !resumable.isEmpty {
            Button(tr("继续", "Resume")) { lib.start(resumable) }.accessibilityIdentifier("resume")
          }
        }
        Section(tr("历史记录", "History")) {
          ForEach(lib.items.reversed()) { x in row(x) }
        }
      }.navigationTitle(tr("传输", "Transfers"))
        .overlay {
          if lib.items.isEmpty && !lib.running {
            ContentUnavailableView(tr("尚无传输", "No transfers yet"), systemImage: "tray")
          }
        }
    }
  }
  private var summary: some View {
    let group = lib.items.filter { lib.current.isEmpty || lib.current.contains($0.id) }
    let total = group.compactMap(\.expected).reduce(Int64(0), +)
    let known = group.allSatisfy { $0.expected != nil }
    let done = group.reduce(Int64(0)) { $0 + progress($1) }
    let saved = group.filter { $0.state == .completed }.count
    let eta = lib.rates?.eta(remaining: known ? total - done : nil)
    return VStack(alignment: .leading, spacing: 10) {
      Text("\(saved) / \(group.count) " + tr("已保存", "saved")).font(.title2.bold())
        .accessibilityIdentifier("saved")
      ProgressView(value: Double(min(done, total)), total: Double(max(1, total)))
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
      Text(x.filename + " · " + x.variant.ext.uppercased()).font(.headline)
      Text(
        stateLabel(x.state.rawValue) + " · " + sizeText(progress(x)) + " · "
          + stateLabel(x.destination.rawValue)
      ).font(.subheadline)
      if x.state == .completed && x.expected == nil {
        Text(tr("大小未知，仅完成格式与本地哈希检查", "Unknown length. Format and local hash checked.")).font(
          .caption)
      }
      if let reason = x.error { Text(stateLabel(reason)).foregroundStyle(.red) }
      if !lib.running {
        if x.state == .importUnknown {
          Text(
            tr(
              "请先在相册或文件中核实，重试可能重复保存。",
              "Check Photos or Files first. Retrying may duplicate the original."))
          Button(tr("确认已保存", "Confirm saved")) { Task { await lib.change(x, .completed) } }
          Button(tr("允许重试", "Allow retry")) { Task { await lib.change(x, .paused) } }
        } else if ![Stage.completed, .cancelled].contains(x.state) {
          HStack {
            Button(tr("重试", "Retry")) { lib.start([x]) }.disabled(x.device != lib.session?.id)
            Button(tr("取消并保留文件", "Cancel and keep file"), role: .destructive) {
              Task { await lib.change(x, .cancelled) }
            }
          }
        }
      }
    }.buttonStyle(.borderless).accessibilityIdentifier("history-" + x.state.rawValue)
  }
}
