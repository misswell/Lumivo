import SwiftUI

struct Connection: View {
  @Environment(Library.self) private var lib
  @State private var ssid = ""
  @State private var password = ""
  var body: some View {
    @Bindable var model = lib
    VStack(alignment: .leading, spacing: 18) {
      Image(systemName: "camera.aperture").font(.system(size: 54)).foregroundStyle(.tint)
      Text(tr("从相机导入原件", "Import originals")).font(.title2.bold())
      Text(
        tr(
          "先在系统设置中加入相机 Wi-Fi，打开机身的手机连接页面。S9 协议尚未验证。",
          "Join the camera Wi-Fi and enable smartphone connection on the camera. S9 is experimental."
        )
      ).foregroundStyle(.secondary)
      TextField("IP", text: $model.host).keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
      DisclosureGroup(tr("通过系统加入热点（可选）", "Join hotspot (optional)")) {
        TextField("SSID", text: $ssid).textInputAutocapitalization(.never).autocorrectionDisabled()
        SecureField(tr("密码", "Password"), text: $password)
      }.textFieldStyle(.roundedBorder)
      Button {
        Task {
          let secret = password
          password = ""
          await lib.connect(mock: false, ssid: ssid, password: secret)
        }
      } label: {
        Label(tr("连接相机", "Connect camera"), systemImage: "wifi").frame(maxWidth: .infinity)
      }
      .buttonStyle(.borderedProminent).controlSize(.large)
      Button("Mock Camera") { Task { await lib.connect(mock: true) } }.accessibilityIdentifier(
        "mock"
      ).frame(maxWidth: .infinity).buttonStyle(.bordered)
      if lib.busy { ProgressView(stateLabel(lib.phase)) }
    }.disabled(lib.busy || lib.store == nil).padding()
  }
}
