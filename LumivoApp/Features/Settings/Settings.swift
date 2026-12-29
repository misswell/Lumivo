import SwiftUI
import UIKit

struct SettingsPage: View {
  @Environment(Library.self) private var lib
  @Environment(\.dismiss) private var dismiss
  @State private var confirmingForget = false
  @State private var confirmingRemoval = false

  var body: some View {
    NavigationStack {
      Form {
        Section {
          if let name = lib.savedName {
            LabeledContent(tr("已记住的相机", "Saved camera"), value: name)
          }
          Toggle(tr("自动重连相机", "Reconnect automatically"), isOn: Binding(
            get: { lib.autoReconnect }, set: { lib.setAutoReconnect($0) }))
            .disabled(!lib.canChangeConnection)
            .accessibilityIdentifier("camera.autoReconnect")
          if lib.accessory.enabled {
            LabeledContent(tr("系统配件授权", "Accessory setup"),
              value: !lib.accessory.hasAuthorization ? tr("待授权", "Not set up") : tr("已授权", "Authorized"))
          }
          if !lib.accessory.enabled || lib.usingSystemWiFi || CameraNetwork.hasRememberedNetworks {
            if lib.usingSystemWiFi {
              LabeledContent(tr("连接方式", "Connection method"), value: tr("系统 Wi-Fi", "Wi-Fi"))
            }
            Toggle(tr("记住相机 Wi-Fi", "Remember camera Wi-Fi"), isOn: Binding(
              get: { lib.rememberHotspot }, set: { enabled in
                if !enabled && lib.usingCameraHotspot { confirmingRemoval = true }
                else { lib.setRememberHotspot(enabled) }
              }))
              .disabled(!lib.canChangeConnection)
              .accessibilityIdentifier("camera.rememberHotspot")
          }
          if lib.savedName != nil {
            Button(tr("忘记此相机", "Forget this camera"), role: .destructive) {
              confirmingForget = true
            }.disabled(!lib.canChangeConnection)
              .accessibilityIdentifier("camera.forget")
          }
        } header: {
          Text(tr("相机连接", "Camera connection"))
        } footer: {
          VStack(alignment: .leading, spacing: 6) {
            Text(lib.autoReconnect
              ? tr("打开同步页时，自动连接上次验证的相机。", "Opening Sync reconnects to the last verified camera.")
              : tr("打开同步页时只搜索，点选相机后才连接。", "Sync searches for nearby cameras. Select one to connect."))
            if lib.accessory.enabled && !lib.usingSystemWiFi {
              Text(tr("iOS 记住已授权的相机。每次传输时临时连接相机 Wi-Fi，离开应用后可能断开。", "iOS remembers authorized cameras. Camera Wi-Fi joins are temporary and may end when you leave Lumivo."))
              if CameraNetwork.hasRememberedNetworks {
                Text(tr("关闭「记住相机 Wi-Fi」可移除先前保存的热点，保留配件授权。", "Turn off Remember camera Wi-Fi to remove earlier saved networks and keep accessory access."))
              }
            } else {
              if lib.usingSystemWiFi && lib.rememberHotspot && lib.autoReconnect && lib.accessory.enabled {
                Text(tr("若 iPhone 没有自动连接，点「授权自动加入」完成一次配件设置。也可选中相机后点「使用配件授权」。",
                  "If iPhone does not reconnect, tap Allow Auto-Join to set up the accessory once. You can also select the camera and tap Use accessory setup."))
              }
              Text(lib.rememberHotspot
                ? tr("iOS 可自动加入已保存的 S9 热点。相机网络可能无法上网，系统仍可能询问是否加入。",
                  "iOS can rejoin saved S9 networks. They may have no internet access, and iOS may ask you to confirm.")
                : tr("仅临时加入相机 Wi-Fi，离开应用后连接可能中断。", "Temporary Wi-Fi connections may end when you leave the app."))
            }
          }
        }
        if lib.session != nil {
          Section(tr("保存位置", "Destination")) {
            Text(lib.settings.destination?.displayName ?? tr("下载时选择", "Choose when downloading"))
            Toggle(tr("复制后回读校验", "Verify after copy"), isOn: Binding(
              get: { lib.settings.verifyAfterCopy },
              set: { enabled in Task { await lib.setVerification(enabled) } }))
              .disabled(!lib.canChangeConnection)
          }
        }
        AppIconSection()
        Section(tr("帮助与权限", "Help and permissions")) {
          NavigationLink(tr("连接帮助", "Connection help")) { CameraHelp() }
          if let url = URL(string: UIApplication.openSettingsURLString) {
            Link(tr("系统权限设置", "App permissions"), destination: url)
          }
          NavigationLink(tr("连接诊断", "Connection diagnostics")) {
            Form {
              Section {
                LabeledContent(tr("相机", "Camera"), value: lib.session?.model ?? lib.savedName ?? "—")
                LabeledContent(tr("固件", "Firmware"), value: lib.session?.firmware ?? "—")
                LabeledContent(tr("连接状态", "Connection"), value: stateLabel(lib.phase))
              }
              Section { ConnectionLog() }
            }
            .navigationTitle(tr("连接诊断", "Connection diagnostics"))
            .navigationBarTitleDisplayMode(.inline)
          }
          if lib.session == nil {
            NavigationLink(tr("高级连接", "Advanced connection")) {
              ManualConnection(address: lib.host) { address, ssid, password in
                guard lib.canChangeConnection, lib.session == nil else { return }
                lib.host = address
                lib.begin(.manual(ssid, password))
                dismiss()
              }
            }.accessibilityIdentifier("camera.advanced")
          }
        }
        Section {
          Button(tr("清理缩略图缓存", "Clear thumbnail cache")) { Task { await lib.pictures.clear() } }
        } footer: {
          Text(tr("仅清理预览缓存，保留原件和未完成任务。", "Clearing previews keeps originals and unfinished jobs."))
        }
      }
      .navigationTitle(tr("设置", "Settings"))
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button(tr("完成", "Done")) { dismiss() }.accessibilityIdentifier("settings.done")
        }
      }
      .alert(tr("忘记这台相机？", "Forget this camera?"), isPresented: $confirmingForget) {
        Button(tr("忘记相机", "Forget camera"), role: .destructive) { lib.forget() }
        Button(tr("取消", "Cancel"), role: .cancel) {}
      } message: {
        Text(tr("将断开连接，移除 Lumivo 的系统配件授权、相机绑定和已存热点。下次需重新选机。传输记录、照片和机身上的配对记录都会保留。",
          "This disconnects the camera and removes its accessory authorization, binding and saved Wi-Fi settings from Lumivo. Select it again next time. Your history, photos and camera-side pairing are kept."))
      }
      .alert(tr("断开并移除热点？", "Disconnect and remove Wi-Fi?"), isPresented: $confirmingRemoval) {
        Button(tr("断开并移除", "Disconnect and remove"), role: .destructive) { lib.setRememberHotspot(false) }
        Button(tr("取消", "Cancel"), role: .cancel) {}
      } message: {
        Text(tr("关闭后会移除 Lumivo 保存的相机热点，下次只临时加入。相机绑定和传输记录会保留。",
          "This removes the networks saved by Lumivo. Future connections will be temporary. Your camera binding and transfer history are kept."))
      }
    }
  }
}

private enum AppIconChoice: String, CaseIterable {
  case system, light, dark

  var alternateName: String? {
    switch self {
    case .system: nil
    case .light: "AppIconLight"
    case .dark: "AppIconDark"
    }
  }

  var title: String {
    switch self {
    case .system: tr("跟随系统", "System")
    case .light: tr("浅色", "Light")
    case .dark: tr("深色", "Dark")
    }
  }
}

private struct AppIconSection: View {
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.dynamicTypeSize) private var typeSize
  @State private var currentName = UIApplication.shared.alternateIconName
  @State private var changing = false
  @State private var changeFailed = false

  var body: some View {
    let supported = UIApplication.shared.supportsAlternateIcons
    let layout = typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(spacing: 18)) : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
    Section {
      layout {
        ForEach(AppIconChoice.allCases, id: \.self) { choice in
          let selected = choice.alternateName == currentName
          Button { select(choice) } label: {
            VStack(spacing: 10) {
              preview(choice, selected: selected)
              Text(choice.title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.primary)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("settings.icon.\(choice.rawValue)")
          .accessibilityLabel(choice.title)
          .accessibilityAddTraits(selected ? .isSelected : [])
        }
      }
      .padding(.vertical, 8)
      .disabled(changing || !supported)
      .onChange(of: scenePhase, initial: true) {
        if scenePhase == .active { currentName = UIApplication.shared.alternateIconName }
      }
      .alert(tr("暂时无法更换图标", "Couldn’t change app icon"), isPresented: $changeFailed) {
        Button(tr("好", "OK"), role: .cancel) {}
      } message: {
        Text(tr("已保留当前图标，请稍后再试。", "Your current icon is unchanged. Please try again later."))
      }
    } header: {
      Text(tr("应用图标", "App icon"))
    } footer: {
      Text(supported
        ? tr("「跟随系统」会匹配主屏幕的图标外观。", "System matches the icon appearance on your Home Screen.")
        : tr("此设备暂不支持更换图标。", "Changing the app icon isn’t available on this device."))
    }
  }

  private func preview(_ choice: AppIconChoice, selected: Bool) -> some View {
    ZStack {
      Image(choice == .dark ? "S9IconDark" : "S9IconLight").resizable()
      if choice == .system {
        Image("S9IconDark").resizable()
          .mask { Rectangle().scaleEffect(x: 0.5, y: 1, anchor: .trailing) }
      }
    }
    .frame(width: 60, height: 60)
    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    .overlay {
      if selected {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
          .inset(by: -4).stroke(Color.accentColor, lineWidth: 2)
      }
    }
    .overlay(alignment: .bottomTrailing) {
      if selected {
        Image(systemName: "checkmark.circle.fill")
          .font(.system(size: 20, weight: .semibold))
          .symbolRenderingMode(.palette)
          .foregroundStyle(.white, Color.accentColor)
          .background(.background, in: Circle())
          .offset(x: 6, y: 6)
      }
    }
    .accessibilityHidden(true)
  }

  private func select(_ choice: AppIconChoice) {
    let app = UIApplication.shared
    guard !changing, app.supportsAlternateIcons, choice.alternateName != app.alternateIconName else { return }
    changing = true
    Task {
      defer {
        currentName = app.alternateIconName
        changing = false
      }
      do {
        try await app.setAlternateIconName(choice.alternateName)
      } catch {
        // iOS may have applied the icon before its confirmation alert failed.
        changeFailed = app.alternateIconName != choice.alternateName
      }
    }
  }
}

private struct ManualConnection: View {
  @State var address: String
  let connect: (String, String, String) -> Void
  @State private var ssid = ""
  @State private var password = ""

  var body: some View {
    Form {
      Section {
        TextField("IP", text: $address).keyboardType(.decimalPad)
        TextField(tr("可选 Wi-Fi 名称", "Optional Wi-Fi name"), text: $ssid)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        SecureField(tr("Wi-Fi 密码", "Wi-Fi password"), text: $password).disabled(ssid.isEmpty)
      } footer: {
        Text(tr("仅适用于支持按地址连接的相机。S9 请返回同步页，使用蓝牙连接。",
          "For cameras that support manual addresses. For an S9, use Bluetooth from Sync."))
      }
      Button(tr("按地址连接", "Connect by address")) {
        connect(address, ssid, ssid.isEmpty ? "" : password)
        password = ""
      }.disabled(address.isEmpty)
    }.navigationTitle(tr("高级连接", "Advanced connection"))
  }
}

struct CameraHelp: View {
  var body: some View {
    List {
      Section(tr("首次连接", "First connection")) {
        Label(tr("打开相机蓝牙，在同步页选择自己的相机，核对机身名称。", "Enable camera Bluetooth and select your camera by name in Sync."), systemImage: "camera")
        Label(tr("先断开其他应用的相机连接。若这部 iPhone 以前连过相机，退出配对菜单，保持正常取景。首次配对请在机身选择「蓝牙 → 配对 → 添加新设备」。保留已有配对。",
          "Disconnect other camera apps. If this iPhone has connected before, exit the pairing menu and leave the camera in shooting mode. For a new pairing, choose Bluetooth → Pairing → Add New Device. Keep existing pairings."), systemImage: "checkmark.circle")
        Label(tr("按提示允许配件和本地网络访问。如果 iOS 连接配件失败，关闭系统面板后可点「用系统 Wi-Fi 继续」，再按提示加入。验证成功后会记住连接方式。",
          "Allow accessory and local network access when prompted. If accessory connection fails, dismiss the sheet and tap Continue with Wi-Fi. Lumivo remembers the method after verification."), systemImage: "wifi")
        Label(tr("如果反复显示「无法连接配件」，请在「设置 → 隐私与安全性 → 配件」查看这台相机允许哪些 App 连接。每个 App 都需要单独授权。忽略配件会影响其他 App，请先核对。",
          "If accessory setup keeps failing, check the camera’s allowed apps in Settings → Privacy & Security → Accessories. Each app needs its own access. Forgetting an accessory affects other apps."), systemImage: "hand.raised")
      }
      Section(tr("再次连接", "Reconnecting")) {
        Text(tr("保持相机正常取景，轻按半程快门即可唤醒。先断开其他相机应用的连接，再回到同步页。通常无需重新配对。", "Keep the camera in shooting mode. Half-press the shutter to wake it, disconnect other camera apps and return to Sync. Pairing again is usually unnecessary."))
        Text(tr("如果出现身份变化提示，请先核对机身名称。仅在确认是自己的相机后重新绑定。", "If the camera identity changes, verify the name on the camera. Rebind only if it is yours."))
      }
      Section(tr("保护原件", "Protecting originals")) {
        Text(tr("连接后只会读取目录。选择照片和保存位置后才开始导入。请在保存位置核对文件完整性，再处理存储卡上的原件。",
          "Connecting loads the directory. Imports start after you choose media and a destination. Check your saved files before removing originals from the memory card."))
      }
    }.navigationTitle(tr("连接帮助", "Connection help")).navigationBarTitleDisplayMode(.inline)
  }
}

struct ConnectionLog: View {
  @Environment(Library.self) private var lib
  var body: some View {
    let lines = lib.bluetooth.diagnostics
    VStack(alignment: .leading, spacing: 12) {
      Text(tr("本次运行最近 100 条事件，时间从启动或清空日志起算。", "Last 100 events since launch or reset."))
        .foregroundStyle(.secondary).font(.footnote)
      if !lines.isEmpty {
        Text(lines.reversed().joined(separator: "\n"))
          .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
          .frame(maxWidth: .infinity, alignment: .leading)
          .accessibilityIdentifier("camera.log")
        Button(tr("清空日志", "Clear log")) { lib.bluetooth.clearDiagnostics() }
          .buttonStyle(.borderless)
      }
    }
  }
}
