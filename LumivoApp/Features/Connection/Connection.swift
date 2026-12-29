import CameraCore
import SwiftUI

struct Connection: View {
  @Environment(Library.self) private var lib
  @State private var candidate: CameraBluetooth.Candidate?

  private var status: String {
    if lib.wiFiOffer?.canAuthorize == true { return tr("设置自动加入", "Set up Auto-Join") }
    if lib.wiFiOffer != nil { return tr("继续连接相机", "Continue connecting") }
    if lib.accessory.migrating { return tr("正在更新相机授权", "Updating camera access") }
    if lib.accessory.presenting { return tr("正在授权相机 Wi-Fi", "Authorizing camera Wi-Fi") }
    if lib.phase == "retrying" { return tr("正在重新连接", "Reconnecting") }
    if lib.busy && lib.phase != "discovering" { return stateLabel(lib.phase) }
    if lib.phase == "selectionRequired" {
      return lib.needsWiFiSelection ? tr("请确认相机 Wi-Fi", "Confirm camera Wi-Fi")
        : tr("请核对相机", "Check camera identity")
    }
    if lib.connectionIssue != nil { return tr("未完成连接", "Connection incomplete") }
    switch lib.bluetooth.state {
    case .idle:
      if lib.incompleteSetup != nil { return tr("连接尚未完成", "Setup incomplete") }
      return lib.savedName == nil ? tr("添加相机", "Add camera") : tr("相机已断开", "Camera disconnected")
    case .scanning:
      if lib.bluetooth.waitingForWake { return tr("等待相机唤醒", "Waiting for camera to wake") }
      if !lib.bluetooth.cameras.isEmpty && (lib.savedName == nil || !lib.autoReconnect) {
        return tr("选择相机", "Choose a camera")
      }
      if let name = lib.savedName, lib.autoReconnect {
        return tr("正在寻找 \(name)", "Looking for \(name)")
      }
      return tr("正在搜索附近的相机", "Searching for cameras")
    case .empty: return lib.bluetooth.cameras.isEmpty
      ? tr("未发现相机", "No cameras found") : tr("选择相机", "Choose a camera")
    case .denied: return tr("请允许蓝牙访问", "Allow Bluetooth access")
    case .disabled: return tr("蓝牙已关闭", "Bluetooth is off")
    case .unavailable: return tr("蓝牙不可用", "Bluetooth unavailable")
    case .refreshing: return tr("正在确认相机在线", "Checking camera availability")
    case .linking: return tr("正在连接蓝牙", "Connecting over Bluetooth")
    case .reading:
      switch lib.bluetooth.step {
      case .services, .characteristics: return tr("正在识别相机服务", "Discovering camera services")
      case .notifications, .handshake: return tr("正在与相机握手", "Contacting camera")
      case .registration: return tr("正在核对相机连接", "Checking camera connection")
      case .startAP, .waitAP: return tr("正在启动相机热点", "Starting camera Wi-Fi")
      case .certificate: return tr("正在验证相机身份", "Verifying camera identity")
      default: return tr("正在读取相机网络信息", "Reading camera Wi-Fi details")
      }
    case .linked: return tr("蓝牙已连接", "Bluetooth connected")
    case .disconnected: return tr("相机已断开", "Camera disconnected")
    }
  }

  private var hint: String {
    if let issue = lib.connectionIssue { return issue }
    if lib.phase == "retrying" { return tr("连接中断，正在自动重试一次。", "Connection interrupted. Retrying once.") }
    if lib.busy {
      if let offer = lib.wiFiOffer {
        if offer.canAuthorize {
          return tr("已识别这台相机。请为 Lumivo 授权使用相机热点，之后重连时就能自动加入。无需重新配对。",
            "Camera recognized. Allow Lumivo to use its hotspot to join automatically next time. No need to pair again.")
        }
        return tr("蓝牙已连接，iOS 未能添加配件。可先用系统 Wi-Fi 连接。若其他 App 添加过这台相机，可在「设置 → 隐私与安全性 → 配件」核对允许连接的 App。",
          "Bluetooth connected, but iOS couldn't add this accessory. Continue with Wi-Fi, or check allowed apps in Settings → Privacy & Security → Accessories if another app set up this camera.")
      }
      if lib.accessory.migrating {
        return tr("正在将已验证的相机 Wi-Fi 转为系统配件授权。若 iOS 显示提示，请核对后继续。",
          "Moving your verified camera Wi-Fi to accessory access. Review any message from iOS to continue.")
      }
      if lib.accessory.presenting {
        return tr("请核对系统面板中的相机并完成授权。", "Confirm your camera in the system picker.")
      }
      if lib.phase == "joiningWiFi" && lib.accessory.enabled && !lib.joiningWithSystemWiFi && lib.bluetooth.selected != nil {
        return tr("正在通过系统配件授权加入热点并验证连接，请保持相机唤醒。", "Joining the authorized hotspot and checking connectivity. Keep your camera awake.")
      }
      if lib.phase == "joiningWiFi" {
        if lib.joiningWithSystemWiFi && lib.usingSystemWiFi {
          return tr("正在检查已保存的相机热点。请保持相机唤醒。", "Checking your saved hotspot. Keep the camera awake.")
        }
        return tr("系统询问是否加入相机 Wi-Fi 时，请点“加入”。无需前往设置切换网络。",
          "Tap Join if iPhone asks to join the camera Wi-Fi. You can stay in Lumivo.")
      }
      if lib.phase == "browsing" {
        return tr("已连接。选择照片和保存位置后才会开始导入。", "Connected. Choose media and a destination before importing.")
      }
      if lib.accessory.enabled && lib.bluetooth.hasSavedS9 {
        return tr("请保持 S9 唤醒，正在核对相机身份。", "Keep your S9 awake while Lumivo verifies the camera.")
      }
      if lib.bluetooth.hasSavedS9 {
        return tr("请保持 S9 唤醒。如果 iPhone 询问是否加入相机 Wi-Fi，请点“加入”。",
          "Keep the S9 awake. Tap Join if iPhone asks to join the camera Wi-Fi.")
      }
      return tr("如出现配对或加入网络提示，请在相机和 iPhone 上确认。",
        "Confirm pairing or network prompts on the camera and iPhone.")
    }
    switch lib.bluetooth.state {
    case .denied: return tr("允许蓝牙访问后，Lumivo 才能搜索附近的相机。", "Lumivo needs Bluetooth access to find nearby cameras.")
    case .disabled: return tr("打开 iPhone 蓝牙后将继续搜索。", "Turn on Bluetooth on your iPhone to resume discovery.")
    case .unavailable: return tr("当前设备无法搜索蓝牙相机。", "This device cannot scan for Bluetooth cameras.")
    default:
      if let name = lib.savedName {
        if lib.bluetooth.state == .idle {
          return tr("已记住 \(name)。点“重新搜索”即可继续。", "Your \(name) is saved. Tap Search again to continue.")
        }
        if !lib.autoReconnect {
          return tr("自动重连已关闭。唤醒 \(name)，在下方点选相机即可连接。", "Auto-reconnect is off. Wake your \(name) and select it below.")
        }
        return tr("打开 \(name) 的蓝牙，保持正常取景。相机休眠时轻按半程快门即可，无需添加新设备。", "Keep Bluetooth on. Half-press the shutter to wake your \(name). No need to pair again.")
      }
      if lib.incompleteSetup != nil {
        return tr("上次连接还没完成。请保持相机唤醒，选择同一台相机继续。", "Setup is incomplete. Keep your camera awake and select it again to continue.")
      }
      return tr("如果这部 iPhone 连过相机，请让相机保持正常取景，再点选下方的相机。首次配对请在机身选择「蓝牙 → 配对 → 添加新设备」。",
        "If this iPhone has connected before, leave the camera in shooting mode and select it below. For a new pairing, choose Bluetooth → Pairing → Add New Device on the camera.")
    }
  }

  var body: some View {
    let radio = lib.bluetooth
    VStack(spacing: 20) {
      VStack(spacing: 12) {
        Group {
          if let name = radio.selected?.name ?? lib.savedName, !CameraDiscovery.isS9(name) {
            Image(systemName: "camera.fill").font(.system(size: 40)).foregroundStyle(.tint)
          } else {
            Image("S9Product").renderingMode(.original).resizable().scaledToFit()
              .shadow(color: .black.opacity(0.16), radius: 5, y: 4)
          }
        }
        .frame(width: 144, height: 96)
        .accessibilityHidden(true)
        HStack(spacing: 10) {
          if lib.wiFiOffer == nil && (radio.state == .scanning || lib.busy || lib.phase == "retrying") { ProgressView() }
          Text(status).font(.title3.bold()).accessibilityIdentifier("camera.status")
        }
        Text(hint).font(.subheadline).foregroundStyle(.secondary)
          .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
      }.padding(.top, 14)
      if lib.busy || lib.phase == "retrying" {
        ConnectionSteps(phase: lib.phase)
        if let offer = lib.wiFiOffer {
          if offer.canAuthorize {
            Button { offer.accept(.authorize) } label: {
              Label(tr("授权自动加入", "Allow Auto-Join"), systemImage: "wifi.circle")
                .frame(maxWidth: .infinity)
            }.buttonStyle(.borderedProminent).controlSize(.large)
              .accessibilityIdentifier("camera.authorizeAutoJoin")
          }
          Button { offer.accept(.systemWiFi) } label: {
            Label(tr("用系统 Wi-Fi 继续", "Continue with Wi-Fi"), systemImage: "wifi")
              .frame(maxWidth: .infinity)
          }.buttonStyle(.bordered).controlSize(.large)
            .accessibilityIdentifier("camera.continueWiFi")
          Text(lib.rememberHotspot
            ? tr("请按 iPhone 提示点「加入」。iOS 可能记住这个没有互联网的热点，可在 Lumivo 设置中关闭。",
              "Tap Join if prompted. iOS may remember this network without internet. You can turn this off in Lumivo settings.")
            : tr("这次仅临时加入，请按 iPhone 提示点「加入」。", "This connection is temporary. Tap Join if prompted."))
            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        Button(tr("取消连接", "Cancel connection")) { lib.cancelConnection() }
          .accessibilityIdentifier("camera.cancel")
      } else {
        ForEach(radio.cameras) { peer in
          Button {
            guard !lib.busy else { return }
            radio.prioritizeManualSelection()
            candidate = peer
          } label: {
            HStack {
              Image(systemName: "camera")
              Text(peer.name).lineLimit(1)
              Spacer()
              Image(systemName: "chevron.right").font(.caption.bold())
            }.padding(16).background(.quaternary, in: RoundedRectangle(cornerRadius: 15))
          }.accessibilityIdentifier("camera.candidate")
        }
        if radio.state == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
          Link(tr("打开应用权限", "Open App Settings"), destination: url)
        } else if radio.state == .scanning {
          Button(tr("停止搜索", "Stop searching")) { lib.cancelConnection() }
            .accessibilityIdentifier("camera.stop")
        } else {
          Button { lib.scanAgain() } label: {
            Label(tr("重新搜索", "Search again"), systemImage: "arrow.clockwise")
              .frame(maxWidth: .infinity)
          }.buttonStyle(.borderedProminent).controlSize(.large)
            .accessibilityIdentifier("camera.retry")
        }
        #if targetEnvironment(simulator)
        Button("Mock Camera") { lib.begin(.mock) }
          .accessibilityIdentifier("mock").font(.footnote)
        #endif
      }
    }.padding(.horizontal, 24).padding(.bottom, 24)
      .disabled(lib.store == nil)
      .alert(
        tr("重新绑定这台 S9？", "Rebind this S9?"),
        isPresented: Binding(get: { radio.bindingRequest != nil }, set: { _ in }),
        presenting: radio.bindingRequest
      ) { request in
        Button(tr("重新绑定", "Rebind")) { radio.respondToBinding(request, accept: true) }
        Button(tr("取消", "Cancel"), role: .cancel) { radio.respondToBinding(request, accept: false) }
      } message: { request in
        Text(tr(
          "无法自动核对新证书。请确认 \(request.name) 是上次绑定的同一台相机。验证成功后将沿用它的目录和下载记录。若是另一台相机，请取消并先在设置中忘记原相机。",
          "The new certificate could not be verified automatically. Confirm \(request.name) is the same camera to keep its folders and download history. For another camera, cancel and forget the previous camera in Settings first."))
      }
      .alert(tr("连接这台相机？", "Connect to this camera?"),
        isPresented: Binding(get: { candidate != nil }, set: { if !$0 { candidate = nil } }),
        presenting: candidate) { peer in
          if lib.offersSystemWiFi(for: peer) {
            Button(tr("用系统 Wi-Fi 连接", "Connect with Wi-Fi")) {
              lib.begin(.nearby(peer, systemWiFi: true))
            }
            Button(tr("使用配件授权", "Use accessory setup")) { lib.begin(.nearby(peer)) }
          } else if lib.incompleteSetup?.peer == peer.id {
            Button(tr("继续连接", "Continue connecting")) { lib.begin(.nearby(peer)) }
          } else {
            Button(lib.savedName == nil ? tr("配对并连接", "Pair and connect") : tr("连接", "Connect")) {
              lib.begin(.nearby(peer))
            }
          }
          Button(tr("取消", "Cancel"), role: .cancel) {}
        } message: { peer in
          if lib.incompleteSetup?.peer == peer.id {
            Text(tr("请核对 \(peer.name) 是刚才的相机。Lumivo 会重新验证相机，再继续连接 Wi-Fi。",
              "Check that \(peer.name) is the same camera. Lumivo will verify it again before joining Wi-Fi."))
          } else if lib.savedName == nil {
            Text(tr("请核对机身名称为 \(peer.name)，并断开其他应用的相机连接。如果已配对，让相机保持正常取景即可。首次配对请选择「添加新设备」。",
              "Check the camera name, \(peer.name), and disconnect other camera apps. If this iPhone is already paired, keep the camera in shooting mode. For a new pairing, choose Add New Device."))
          } else {
            Text(tr("请核对机身名称为 \(peer.name)，保持相机唤醒即可。", "Check that your camera shows \(peer.name) and keep it awake."))
          }
          if lib.rememberHotspot && (lib.offersSystemWiFi(for: peer) || !lib.accessory.enabled) {
            Text(tr("连接 S9 时，iOS 可能会保存相机热点。可在 Lumivo 设置中关闭。", "iOS may save S9 Wi-Fi. You can turn this off in Lumivo settings."))
          }
        }
  }
}

private struct ConnectionSteps: View {
  let phase: String
  @Environment(\.dynamicTypeSize) private var typeSize
  private var step: Int {
    switch phase {
    case "joiningWiFi": 1
    case "authorizing", "browsing": 2
    default: 0
    }
  }

  var body: some View {
    let steps = [tr("蓝牙", "Bluetooth"), "Wi-Fi", tr("图库", "Gallery")]
    let layout = typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
      : AnyLayout(HStackLayout(spacing: 16))
    layout {
      ForEach(steps.indices, id: \.self) { index in
        Label(steps[index], systemImage: index < step ? "checkmark.circle.fill"
              : index == step ? "circle.inset.filled" : "circle")
          .font(.subheadline.weight(index == step ? .semibold : .regular))
          .foregroundStyle(index <= step ? Color.accentColor : Color.secondary)
          .accessibilityValue(index < step ? tr("已完成", "Complete")
            : index == step ? tr("进行中", "In progress") : tr("等待", "Waiting"))
      }
    }
  }
}
