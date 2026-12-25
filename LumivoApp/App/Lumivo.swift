import CameraCore
import CameraSimulator
import NetworkExtension
import PanasonicDriver
import SwiftUI
import TransferCore
import TransferStore

func tr(_ zh: String, _ en: String) -> String {
  Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}
func sizeText(_ n: Int64) -> String {
  ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}
enum Choice: String, CaseIterable { case JPEG, RAW, both }
@Observable @MainActor final class Library {
  var camera: (any CameraDriver)?
  var session: CameraSessionInfo?
  var store: Store?
  var engine: Engine?
  let pictures = Pictures(), background = Background()
  var assets = [CameraAsset]()
  var items = [Item]()
  var selection = Set<String>()
  var next: String?
  var host = UserDefaults.standard.string(forKey: "lastIP") ?? "192.168.54.1"
  var phase = "idle"
  var notice: String?
  var busy = false
  var running = false
  var tab = 0
  var destination =
    Destination(rawValue: UserDefaults.standard.string(forKey: "target") ?? "") ?? .files
  {
    didSet { UserDefaults.standard.set(destination.rawValue, forKey: "target") }
  }
  var preference = Choice(rawValue: UserDefaults.standard.string(forKey: "format") ?? "") ?? .both {
    didSet { UserDefaults.standard.set(preference.rawValue, forKey: "format") }
  }
  var onlyNew = (UserDefaults.standard.object(forKey: "onlyNew") as? Bool) ?? true {
    didSet { UserDefaults.standard.set(onlyNew, forKey: "onlyNew") }
  }
  var rates: Rates?
  var current = Set<UUID>()
  private var worker: Task<Void, Never>?
  private var root: URL?
  init() {
    background.register()
    background.expired = { [weak self] in self?.pause() }
  }
  func setup() async {
    guard store == nil else { return }
    do {
      let (folder, db) = try await Task.detached {
        let folder = try FileManager.default.url(
          for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Transfers")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try (folder, Store(folder.appendingPathComponent("history.sqlite")))
      }.value
      root = folder
      items = try await db.reconcile(root: folder)
      store = db
    } catch { notice = tr("无法打开传输记录", "Cannot open history") }
  }
  func connect(mock: Bool, ssid: String = "", password: String = "") async {
    guard !busy, !running, let store, let root else { return }
    busy = true
    defer { busy = false }
    await camera?.disconnect()
    session = nil
    camera = nil
    engine = nil
    assets = []
    selection = []
    next = nil
    let ip = mock ? "127.0.0.1" : host
    do {
      let ep = try CameraEndpoint(ip)
      if !mock && !ssid.isEmpty {
        phase = "joiningWiFi"
        let config =
          password.isEmpty
          ? NEHotspotConfiguration(ssid: ssid)
          : NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        config.joinOnce = true
        do { try await NEHotspotConfigurationManager.shared.apply(config) } catch let error
          as NSError
          where error.domain == NEHotspotConfigurationErrorDomain
          && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue
        {}
      }
      phase = "discovering"
      let defaults = UserDefaults.standard
      let client = defaults.string(forKey: "client").flatMap(UUID.init(uuidString:)) ?? UUID()
      defaults.set(client.uuidString, forKey: "client")
      let driver: any CameraDriver
      if mock {
        driver = MockCamera()
      } else {
        driver = Panasonic(client: client, pinnedID: defaults.string(forKey: "pin." + ip))
      }
      phase = "authorizing"
      let info = try await driver.connect(to: ep)
      if !mock {
        defaults.set(info.id, forKey: "pin." + ip)
        defaults.set(ip, forKey: "lastIP")
      }
      session = info
      camera = driver
      engine = Engine(driver: driver, store: store, root: root)
      phase = "ready"
      try await page()
    } catch {
      phase = "error"
      notice =
        tr("连接失败。检查热点、局域网权限与机身授权。", "Check Wi-Fi, Local Network permission and camera approval.")
        + " " + ((error as? Fault)?.rawValue ?? "network")
    }
  }
  private func page() async throws {
    guard let camera else { return }
    phase = "browsing"
    for _ in 0..<8 {
      let result = try await camera.listAssets(cursor: next, limit: 50)
      assets += result.assets
      next = result.next
      if !result.assets.isEmpty || next == nil { break }
    }
    assets.sort { $0.captured > $1.captured }
    phase = "ready"
  }
  func more() async {
    guard !busy, !running else { return }
    busy = true
    defer { busy = false }
    do { try await page() } catch {
      phase = "paused"
      notice = tr("请重新连接相机", "Reconnect the camera")
    }
  }
  var proposal: [Item] {
    guard let session else { return [] }
    let batch = UUID()
    return assets.filter { selection.contains($0.id) }.flatMap { asset in
      asset.originals.compactMap { r -> Item? in
        if preference == .JPEG && r.variant == .originalRAW
          || preference == .RAW && r.variant == .originalJPEG
        {
          return nil
        }
        if items.contains(where: {
          $0.matches(session, asset, r, destination)
            && ($0.state != .cancelled && ($0.state != .completed || onlyNew))
        }) {
          return nil
        }
        return Item(
          job: batch, session: session, asset: asset, resource: r, destination: destination)
      }
    }
  }
  func start(_ queue: [Item]) {
    guard !running, !busy, !queue.isEmpty, let engine, let store, let session else { return }
    running = true
    selection = []
    tab = 1
    current = Set(queue.map(\.id))
    phase = "transferring"
    rates = nil
    background.begin()
    worker = Task {
      let monitor = Task {
        while !Task.isCancelled {
          rates = engine.meter.sample()
          if let all = try? await store.all(), !Task.isCancelled { items = all }
          background.update(
            items.filter { current.contains($0.id) && $0.state == .completed }.count, queue.count)
          try? await Task.sleep(for: .milliseconds(350))
        }
      }
      var success = false
      do {
        try await engine.run(queue, session: session, exporter: DeviceExporter())
        success = true
      } catch {
        if !Task.isCancelled {
          notice = tr("已暂停。请检查连接、授权和可用空间。", "Paused. Check connection, permissions and storage.")
        }
      }
      monitor.cancel()
      await monitor.value
      items = (try? await store.all()) ?? items
      rates = engine.meter.sample()
      running = false
      worker = nil
      let done = items.filter { current.contains($0.id) && $0.state == .completed }.count
      phase = success ? "ready" : "paused"
      background.end(success && done == queue.count)
    }
  }
  func pause() { worker?.cancel() }
  func change(_ item: Item, _ state: Stage) async {
    guard !running, let store else { return }
    var x = item
    x.state = state
    do {
      try await store.save([x])
      items = try await store.all()
    } catch { notice = tr("记录保存失败", "History update failed") }
  }
}
@main struct LumivoApp: App {
  @State private var library = Library()
  @Environment(\.scenePhase) private var phase
  var body: some Scene {
    WindowGroup {
      TabView(selection: $library.tab) {
        Tab(tr("相机", "Camera"), systemImage: "camera", value: 0) { Gallery() }
        Tab(tr("传输", "Transfers"), systemImage: "arrow.down.circle", value: 1) { Transfers() }
        Tab(tr("设置", "Settings"), systemImage: "gearshape", value: 2) { SettingsPage() }
      }.environment(library).task { await library.setup() }
        .onChange(of: phase) { _, new in if new == .background { library.background.background() } }
        .alert(
          "Lumivo",
          isPresented: Binding(
            get: { library.notice != nil }, set: { if !$0 { library.notice = nil } })
        ) {
          Button("OK") { library.notice = nil }
        } message: {
          Text(library.notice ?? "")
        }
    }
  }
}
func stateLabel(_ value: String) -> String {
  let names: [String: (String, String)] = [
    "idle": ("未连接", "Disconnected"), "joiningWiFi": ("正在加入热点", "Joining Wi-Fi"),
    "discovering": ("发现设备", "Discovering"), "authorizing": ("等待机身确认", "Awaiting approval"),
    "ready": ("已连接", "Connected"), "browsing": ("正在读取目录", "Browsing"),
    "transferring": ("传输中", "Transferring"), "error": ("连接失败", "Connection failed"),
    "queued": ("等待中", "Queued"), "resolving": ("查找原件", "Locating original"),
    "downloading": ("下载中", "Downloading"), "verifying": ("校验中", "Verifying"),
    "readyToImport": ("已下载，待保存", "Downloaded"), "importing": ("保存中", "Saving"),
    "completed": ("已保存", "Saved"), "paused": ("已暂停", "Paused"),
    "failed": ("失败", "Failed"), "cancelled": ("已取消", "Cancelled"),
    "importUnknown": ("保存结果待确认", "Confirm save result"), "photos": ("相册", "Photos"),
    "files": ("文件", "Files"),
    "disk": ("可用空间不足", "Low storage"), "denied": ("未授权", "Access denied"),
    "busy": ("相机忙", "Camera busy"),
    "changed": ("请重新加载并核对媒体", "Reload and check media identity"),
    "network": ("连接中断", "Disconnected"),
    "integrity": ("原件校验失败", "Validation failed"), "export": ("导出失败", "Export failed"),
    "unsupported": ("当前协议不支持", "Unsupported protocol"),
  ]
  guard let pair = names[value] else { return value }
  return tr(pair.0, pair.1)
}
