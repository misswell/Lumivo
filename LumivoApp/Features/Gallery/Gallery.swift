import CameraCore
import SwiftUI

struct Gallery: View {
  @Environment(Library.self) private var lib
  @State private var showSettings = false
  @State private var showBrowser = false

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 18) {
          if let session = lib.session {
            VStack(alignment: .leading, spacing: 16) {
              HStack(spacing: 14) {
                Image(systemName: "externaldrive.fill.badge.checkmark")
                  .font(.system(size: 27, weight: .medium)).foregroundStyle(.green)
                  .frame(width: 58, height: 58)
                  .background(.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                VStack(alignment: .leading, spacing: 4) {
                  Text(session.model).font(.headline)
                  Text("当前设备已连接，可直接浏览文件").font(.subheadline).foregroundStyle(.secondary)
                }
              }
              Button { showBrowser = true } label: {
                Label("浏览设备文件", systemImage: "folder").fontWeight(.semibold)
                  .frame(maxWidth: .infinity).padding(.vertical, 12)
              }.buttonStyle(.borderedProminent).accessibilityIdentifier("browser.open")
              Button(tr("断开", "Disconnect")) { lib.disconnect() }
                .disabled(lib.running || lib.busy).font(.subheadline).frame(maxWidth: .infinity)
            }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 20))
              .padding(.horizontal)
          } else { Connection() }
          if !lib.busy { CameraHistory { showBrowser = true } }
        }.padding(.vertical)
      }
      .background(Color(uiColor: .systemGroupedBackground))
      .navigationTitle("Lumivo")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button(tr("设置", "Settings"), systemImage: "gearshape") {
            lib.setConfiguringConnection(true)
            showSettings = true
          }.disabled(lib.busy && lib.session == nil)
        }
      }
      .onChange(of: lib.session?.scope) { _, scope in
        showBrowser = scope != nil && !showSettings
      }
      .sheet(isPresented: $showBrowser, onDismiss: { lib.cancelDownloadIndex() }) {
        NavigationStack {
          DeviceBrowserView()
            .toolbar {
              ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { showBrowser = false }
                  .disabled(lib.running).accessibilityIdentifier("browser.close")
              }
            }
            .alert("Lumivo", isPresented: Binding(
              get: { lib.completionMessage != nil }, set: { if !$0 { lib.completionMessage = nil } })
            ) {
              Button("好") { lib.completionMessage = nil }.accessibilityIdentifier("transfer.dismiss")
            } message: { Text(lib.completionMessage ?? "") }
            .alert("出现问题", isPresented: Binding(
              get: { lib.notice != nil }, set: { if !$0 { lib.notice = nil } })
            ) {
              Button("好") { lib.notice = nil }
            } message: { Text(lib.notice ?? "") }
        }
        .presentationDetents([.large]).presentationDragIndicator(.visible)
        .interactiveDismissDisabled(lib.running)
      }
      .sheet(isPresented: $showSettings, onDismiss: { lib.setConfiguringConnection(false) }) {
        SettingsPage().presentationDragIndicator(.visible)
      }
    }
  }
}

struct GalleryPaging: View {
  @Environment(Library.self) private var lib
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Label(stateLabel(lib.phase), systemImage: "wifi").font(.subheadline)
        Spacer()
        if let total = lib.galleryTotal {
          Text(verbatim: "\(lib.assets.count) / \(total)").monospacedDigit()
            .accessibilityIdentifier("gallery.count")
        }
      }
      if let issue = lib.galleryIssue {
        Label(issue, systemImage: "exclamationmark.circle").accessibilityIdentifier("gallery.issue")
      }
      if lib.next != nil || lib.galleryIssue != nil {
        Button { Task { await lib.more() } } label: {
          HStack {
            if lib.busy { ProgressView() }
            Text(lib.galleryIssue == nil ? tr("加载更多", "Load more") : tr("重新读取图库", "Retry gallery"))
          }.frame(maxWidth: .infinity)
        }.buttonStyle(.bordered).disabled(lib.busy || lib.running)
          .accessibilityIdentifier(lib.galleryIssue == nil ? "gallery.more" : "gallery.retry")
      }
      if lib.settings.destination != nil {
        Text("\(lib.hasCompleteDownloadIndex ? "当前目录" : "已加载内容")有 \(lib.newItemCount) 个新增 · \(lib.settings.destination?.displayName ?? "")")
          .font(.caption).foregroundStyle(.secondary)
      }
    }.padding(.horizontal).padding(.top, 8)
  }
}

private struct CameraHistory: View {
  @Environment(Library.self) private var lib
  @State private var removing: CameraProfile?
  let browse: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Label(tr("历史设备", "Previous cameras"), systemImage: "clock.arrow.circlepath").font(.headline)
      if lib.profiles.isEmpty {
        Text("连接过的设备会显示在这里").font(.subheadline).foregroundStyle(.secondary)
      }
      ForEach(lib.profiles) { profile in
        let active = profile.id == lib.session?.id
        Button {
          if active { browse() }
          else if lib.session == nil && profile.id == UserDefaults.standard.string(forKey: "camera.identity") {
            lib.scanAgain()
          } else { lib.notice = "该设备当前不可用，请连接对应相机后再试。" }
        } label: {
          HStack(spacing: 12) {
            Image(systemName: active ? "externaldrive.fill.badge.checkmark" : "externaldrive")
              .font(.title3).foregroundStyle(active ? Color.green : Color.secondary).frame(width: 32)
            VStack(alignment: .leading, spacing: 3) {
              Text(profile.model).foregroundStyle(.primary).lineLimit(1)
              Text(profile.lastConnectedAt.formatted(date: .abbreviated, time: .shortened))
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(active ? "当前设备 · 可用" : "未连接").font(.caption)
              .foregroundStyle(active ? Color.green : Color.secondary)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
          }.padding(.vertical, 11).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
          Button(role: .destructive) { removing = profile } label: {
            Label(tr("删除历史设备", "Remove history"), systemImage: "trash")
          }.disabled(lib.running || lib.busy)
        }
        if profile.id != lib.profiles.last?.id { Divider().padding(.leading, 44) }
      }
    }.padding(16).background(.background, in: RoundedRectangle(cornerRadius: 20)).padding(.horizontal)
      .confirmationDialog(tr("删除历史设备？", "Remove camera history?"), isPresented: Binding(
        get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
      ) { profile in
        Button(tr("删除记录和偏好", "Remove history and preferences"), role: .destructive) {
          Task { await lib.removeProfile(profile) }
        }
      } message: { profile in
        Text(tr("清除 \(profile.model) 的同步记录和偏好，保留配对、照片和文件。",
                "Remove sync history and preferences for \(profile.model). Keep pairing, photos and files."))
      }
  }
}
