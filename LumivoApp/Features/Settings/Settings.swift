import SwiftUI

struct SettingsPage: View {
  @Environment(Library.self) private var lib
  var body: some View {
    NavigationStack {
      Form {
        Section(tr("导入", "Import")) { Preferences() }
        Section(tr("诊断", "Diagnostics")) {
          LabeledContent(tr("相机", "Camera"), value: lib.session?.model ?? "—")
          LabeledContent(tr("固件", "Firmware"), value: lib.session?.firmware ?? "—")
          LabeledContent(tr("状态", "Status"), value: stateLabel(lib.phase))
          Text(
            tr(
              "串行模式 · 1 个请求。S9、蓝牙、并发和自动导入尚未验证。",
              "Serial · 1 request. S9, Bluetooth, parallel and automatic imports are unverified."))
          if let url = URL(string: UIApplication.openSettingsURLString) {
            Link(tr("系统权限设置", "System permissions"), destination: url)
          }
          Button(tr("忘记当前地址的设备", "Forget camera at this IP")) {
            UserDefaults.standard.removeObject(forKey: "pin." + lib.host)
          }.disabled(lib.session != nil)
        }
        Section {
          Button(tr("清理缩略图缓存", "Clear thumbnail cache")) { Task { await lib.pictures.clear() } }
          Text(
            tr(
              "文件保存在“我的 iPhone / Lumivo”。仅清理预览缓存，保留原件和未完成任务。",
              "Files are saved in On My iPhone / Lumivo. Clearing previews keeps originals and unfinished jobs."
            )
          ).font(.footnote)
        }
      }.navigationTitle(tr("设置", "Settings"))
    }
  }
}
