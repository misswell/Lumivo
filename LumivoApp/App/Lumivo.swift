import CameraCore
#if targetEnvironment(simulator)
import CameraSimulator
#endif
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
@Observable @MainActor final class Library {
  var camera: (any CameraDriver)?
  var session: CameraSessionInfo?
  var store: Store?
  var engine: Engine?
  let pictures = Pictures(), background = Background()
  var assets = [CameraAsset]()
  private(set) var items = [Item]()
  let photoLibrary = PhotoLibraryService()
  var catalog = [MediaItem]()
  var directory = SourceDirectory()
  var currentFolderPath = ""
  var settings = DeviceSettings()
  var profiles: [CameraProfile] = []
  var interruptions = 0
  var showPreviouslySynced = false
  var downloadFormatFilter: MediaFormatFilter = .all
  var completionMessage: String?
  var progress: SyncProgress?
  var isCancellingSync = false
  var indexTask: Task<Void, Never>?
  var indexPreview: (counts: MediaCounts, estimated: Bool)?
  @ObservationIgnored var positions = [UUID: Int]()
  @ObservationIgnored var completedIndex: (device: String, scope: String, target: String, index: ImportIndex)?
  var updatingHistory = false

  func replaceHistory(_ result: [Item]) {
    completedIndex = nil
    items = result
    positions = Dictionary(uniqueKeysWithValues: result.enumerated().map { ($1.id, $0) })
  }

  func applyUpdates(_ updates: [Item]) {
    if !updates.isEmpty { completedIndex = nil }
    for item in updates {
      if let index = positions[item.id] {
        items[index] = item
      } else {
        positions[item.id] = items.count
        items.append(item)
      }
    }
  }
  var selection = Set<String>()
  var next: String?
  var galleryIssue: String?
  private(set) var galleryTotal: Int?
  private(set) var labFolder: LabCamera.Folder?
  private var galleryDenied: String {
    tr("已连接相机，但机身暂未允许读取图库（403）。请检查机身提示，再重新读取。", "Connected. The camera denied gallery access (403). Check the camera, then retry.")
  }
  var host = UserDefaults.standard.string(forKey: "lastIP") ?? "192.168.54.1"
  var phase = "idle"
  var notice: String?
  var busy = false
  var running = false
  var tab = 0
  var rates: Rates?
  var current = Set<UUID>()
  private var worker: Task<Void, Never>?
  private(set) var root: URL?
  init() {
    bluetooth.onReconnect = { [weak self] peer in
      guard let self, self.discoveryMode == .reconnect else { return }
      self.begin(.nearby(peer, systemWiFi: self.usingSystemWiFi), automatic: true)
    }
    accessory.trace = { [weak bluetooth] in bluetooth?.trace($0) }
    accessory.onChange = { [weak self] in
      guard let self else { return }
      if let problem = self.accessory.problem {
        self.connectionIssue = self.connectionMessage(problem)
        if !self.busy { self.phase = "error" }
      } else { self.discover() }
    }
    accessory.onRevoked = { [weak self] in
      guard let self else { return }
      if self.connecting != nil { self.cancelConnection() }
      else if self.session != nil { self.disconnect() }
      else { self.bluetooth.stop() }
    }
    background.register()
    background.expired = { [weak self] in self?.pause() }
  }
  func setup() async {
    guard store == nil else { return }
    #if DEBUG && LUMIVO_DEVICE_PROBE
      let access = PhotoLibraryService.Access.current
      bluetooth.trace("camera.gallery.photos browse=\(access.canBrowse) add=\(access.canAdd) request=\(access.canRequestAlbums) restricted=\(access.isRestricted)")
    #endif
    do {
      let (folder, db) = try await Task.detached {
        var folder = try FileManager.default.url(
          for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("Transfers")
        #if targetEnvironment(simulator)
        // Keep mock transfer history across a test relaunch, isolated from earlier test runs.
        if let raw = ProcessInfo.processInfo.environment["LUMIVO_UI_TEST_STORE"],
          let id = UUID(uuidString: raw) {
          folder = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        }
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try (folder, Store(folder.appendingPathComponent("history.sqlite")))
      }.value
      root = folder
      replaceHistory(try await db.reconcile(root: folder))
      await CameraNetwork.discardPendingNetwork()
      if accessory.enabled {
        let previous = bluetooth.hasSavedS9 ? savedPeerID : nil
        let ssid = previous != nil && rememberHotspot ? await CameraNetwork.migrationNetwork() : nil
        accessory.activate(knownSSID: ssid)
      }
      store = db
      await refreshProfiles()
      discover()
    } catch { notice = tr("无法打开传输记录", "Cannot open history") }
  }
  private let gate = Gate()
  let bluetooth = CameraBluetooth()
  let accessory = CameraAccessory()
  private var savedPeerID: UUID? {
    UserDefaults.standard.string(forKey: "camera.peripheral").flatMap(UUID.init(uuidString:))
  }
  private var connecting: Task<Void, Never>?
  private var foreground = false
  private var connectedSSID: String?
  private var recoveryTask: Task<Void, Never>?
  private var alreadyRetried = false
  private var retryExistingRouteOnly = false
  private var manualSelectionRequired = false
  private(set) var needsWiFiSelection = false
  private var userStopped = false
  private var configuringConnection = false
  private(set) var autoReconnect = UserDefaults.standard.object(forKey: "camera.autoReconnect") as? Bool ?? true
  private(set) var rememberHotspot = CameraReconnect.rememberHotspot(
    preference: UserDefaults.standard.object(forKey: "camera.rememberHotspot") as? Bool)
  private(set) var usingSystemWiFi = CameraNetwork.usesSystemWiFi
  private(set) var joiningWithSystemWiFi = false
  private(set) var incompleteSetup: AccessoryAuthorization.IncompleteSetup?

  func offersSystemWiFi(for peer: CameraBluetooth.Candidate) -> Bool {
    usingSystemWiFi || (incompleteSetup?.peer == peer.id && incompleteSetup?.choseWiFi == true)
  }

  struct WiFiOffer {
    enum Choice: Sendable { case authorize, systemWiFi }
    let canAuthorize: Bool
    fileprivate let response: AsyncStream<Choice>.Continuation
    func accept(_ choice: Choice) {
      guard choice != .authorize || canAuthorize else { return }
      response.yield(choice)
      response.finish()
    }
  }
  private(set) var wiFiOffer: WiFiOffer?
  var connectionIssue: String?
  var savedName = UserDefaults.standard.string(forKey: "camera.name")

  var canChangeConnection: Bool {
    store != nil && !busy && !running && !updatingHistory && !isPreparingDownloadIndex
  }

  var usingCameraHotspot: Bool { connectedSSID != nil }

  private var discoveryMode: CameraReconnect.Discovery {
    CameraReconnect.discovery(
      autoReconnect: autoReconnect, hasBinding: savedName != nil,
      needsSelection: manualSelectionRequired, userStopped: userStopped,
      active: foreground && tab == 0 && !configuringConnection && session == nil
        && store != nil && !busy && !running && phase != "retrying"
        && (connectionIssue == nil || manualSelectionRequired))
  }

  private func discover() {
    if accessory.enabled && !accessory.ready { return }
    bluetooth.scan(discoveryMode)
  }

  func setConfiguringConnection(_ presented: Bool) {
    configuringConnection = presented
    if presented {
      leaveSyncTab()
    } else if foreground, tab == 0 {
      setForeground(true)
    }
  }

  func setAutoReconnect(_ enabled: Bool) {
    guard canChangeConnection, enabled != autoReconnect else { return }
    autoReconnect = enabled
    UserDefaults.standard.set(enabled, forKey: "camera.autoReconnect")
    if session == nil {
      leaveSyncTab()
      discover()
    }
  }

  func setRememberHotspot(_ enabled: Bool) {
    guard canChangeConnection, enabled != rememberHotspot else { return }
    if !enabled && usingCameraHotspot { disconnect() }
    rememberHotspot = enabled
    UserDefaults.standard.set(enabled, forKey: "camera.rememberHotspot")
    if !enabled { CameraNetwork.forgetRememberedNetworks() }
    bluetooth.trace(enabled ? "wifi.remember.enabled" : "wifi.remember.disabled")
  }

  func setForeground(_ active: Bool) {
    foreground = active
    if !active {
      recoveryTask?.cancel()
      if session == nil { cancelConnection(manual: false) }
      return
    }
    guard store != nil, tab == 0, !configuringConnection else { return }
    if let session {
      if let connectedSSID {
        checkRoute(ssid: connectedSSID, scope: session.scope)
      }
      return
    }
    // A system prompt can temporarily mark the scene inactive. Never treat that
    // transition as consent to retry or discard a previous refusal.
    discover()
  }

  func leaveSyncTab() {
    recoveryTask?.cancel()
    if wiFiOffer != nil { cancelConnection() }
    if session == nil, !busy {
      if phase == "retrying" { phase = "idle" }
      bluetooth.stop()
    }
  }

  private func checkRoute(ssid: String, scope: String) {
    recoveryTask?.cancel()
    recoveryTask = Task { [weak self] in
      for await _ in CameraNetwork.routeChanges() {
        guard let self, !Task.isCancelled else { return }
        while foreground && tab == 0 && !configuringConnection && session?.scope == scope {
          if !canChangeConnection {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            continue
          }
          if await CameraNetwork.hasRoute(ssid: ssid, host: host) { break }
          do { try await Task.sleep(for: .seconds(2)) } catch { return }
          if await CameraNetwork.hasRoute(ssid: ssid, host: host) { break }
          guard !Task.isCancelled, foreground, tab == 0, !configuringConnection,
            session?.scope == scope else { return }
          guard canChangeConnection else { continue }
          bluetooth.trace("wifi.route.lost")
          disconnect(manual: false)
          discover()
          return
        }
      }
    }
  }

  func scanAgain() {
    guard !busy, !running, session == nil else { return }
    recoveryTask?.cancel()
    alreadyRetried = false
    bluetooth.stop()
    connectionIssue = nil
    phase = "idle"
    userStopped = false
    discover()
  }

  func forget() {
    guard canChangeConnection, savedName != nil else { return }
    if session != nil { disconnect() }
    let id = savedPeerID
    if accessory.enabled, let id {
      busy = true
      Task {
        do {
          try await accessory.forget()
          busy = false
          guard savedPeerID == id else { return }
          clearBinding()
        } catch {
          busy = false
          notice = tr("未能移除系统配件授权，已保留相机记录。", "Could not remove system authorization. The camera record was kept.")
        }
      }
    } else { clearBinding() }
  }

  private func clearBinding() {
    let prefs = UserDefaults.standard
    CameraBinding.forget()
    prefs.removeObject(forKey: "camera.conservativeTiming")
    prefs.removeObject(forKey: "camera.slowJoin")
    prefs.removeObject(forKey: "camera.slowGallery")
    CameraNetwork.clearBoundAccessory()
    usingSystemWiFi = false
    incompleteSetup = nil
    CameraNetwork.forgetRememberedNetworks()
    manualSelectionRequired = false
    if let binding = prefs.string(forKey: "camera.identity"), prefs.string(forKey: "pin." + host) == binding {
      prefs.removeObject(forKey: "pin." + host)
    }
    for key in ["camera.peripheral", "camera.identity", "camera.name", "camera.nameDigest", "lastIP"] {
      prefs.removeObject(forKey: key)
    }
    savedName = nil
    host = "192.168.54.1"
    scanAgain()
  }

  func cancelConnection(manual: Bool = true) {
    recoveryTask?.cancel()
    connecting?.cancel()
    if manual { userStopped = true }
    bluetooth.stop()
    if !busy { phase = "idle" }
  }

  func disconnect(manual: Bool = true) {
    guard !busy, !running, !updatingHistory else { return }
    recoveryTask?.cancel()
    connectedSSID = nil
    let old = camera
    if manual { userStopped = true }
    bluetooth.stop()
    session = nil
    resetWorkflow()
    camera = nil
    engine = nil
    assets = []
    selection = []
    next = nil
    galleryIssue = nil
    galleryTotal = nil
    labFolder = nil
    phase = "idle"
    connectionIssue = nil
    Task { await old?.disconnect() }
  }

  enum Source {
    case nearby(CameraBluetooth.Candidate, systemWiFi: Bool = false)
    case manual(String, String)
    #if targetEnvironment(simulator)
    case mock
    #endif
  }

  func begin(_ source: Source, automatic: Bool = false) {
    guard !busy, !running, session == nil, store != nil, connecting == nil else { return }
    recoveryTask?.cancel()
    if !automatic { alreadyRetried = false; userStopped = false }
    busy = true
    connectionIssue = nil
    connecting = Task { [weak self] in
      guard let self else { return }
      defer {
        connecting = nil
        joiningWithSystemWiFi = false
        busy = false
        if Task.isCancelled || phase == "selectionRequired" { discover() }
      }
      await connect(source, automatic: automatic)
    }
  }

  // Keep the current, verified BLE exchange in memory while the user decides.
  // A response belongs to just this attempt. A stale button, cancellation or
  // background transition cannot authorize a subsequent join.
  private func offerWiFi(canAuthorize: Bool) async throws -> WiFiOffer.Choice {
    try Task.checkCancellation()
    guard foreground, tab == 0, !configuringConnection else { throw CancellationError() }
    let (responses, response) = AsyncStream<WiFiOffer.Choice>.makeStream(bufferingPolicy: .bufferingOldest(1))
    wiFiOffer = WiFiOffer(canAuthorize: canAuthorize, response: response)
    bluetooth.trace("wifi.alternative.offered")
    let expiry = Task {
      do { try await Task.sleep(for: .seconds(60)) } catch { return }
      response.finish()
    }
    defer {
      expiry.cancel()
      response.finish()
      wiFiOffer = nil
    }
    for await choice in responses {
      try Task.checkCancellation()
      guard foreground, tab == 0, !configuringConnection else { throw CancellationError() }
      bluetooth.trace(choice == .authorize ? "ask.setup.selected" : "wifi.alternative.accepted")
      return choice
    }
    try Task.checkCancellation()
    throw CameraAccessory.Failure.expired
  }

  private enum WiFiRoute {
    case accessory(String), saved(String), requestSystemWiFi
  }

  private func accessoryRoute(
    network: CameraBluetooth.Network, automatic: Bool, savedHotspot: AccessoryAuthorization.SavedHotspot?,
    allowJoin: Bool, timing: CameraReconnect.Timing?
  ) async throws -> WiFiRoute {
    let radio = bluetooth
    let authorization = accessory
    let previous = radio.savedS9Pin
    do {
      var device = try await gate.run {
        try await authorization.authorizedAccessory(
          network: network, previous: previous, automatic: automatic, savedHotspot: savedHotspot)
      }
      if device == nil {
        guard automatic, let savedHotspot else { throw CameraAccessory.Failure.mismatch }
        joiningWithSystemWiFi = true
        let existing = try await gate.run {
          try await CameraNetwork.waitForSavedRoute(network.ssid) { radio.trace($0) }
        }
        if let existing { return .saved(existing) }
        guard allowJoin else { throw CameraNetwork.Failure.timeout }
        let choice = try await offerWiFi(canAuthorize: true)
        if choice == .systemWiFi { return .requestSystemWiFi }
        joiningWithSystemWiFi = false
        // A choice belongs to this BLE exchange. Re-read iOS ownership and
        // the live grant list in case either changed while the offer was up.
        let configured = await CameraNetwork.configuredSystemSSID()
        try Task.checkCancellation()
        guard foreground, tab == 0, !configuringConnection, autoReconnect, rememberHotspot,
          !userStopped, !manualSelectionRequired, radio.savedS9Pin == previous
        else { throw CancellationError() }
        device = try await gate.run {
          try await authorization.authorizedAccessory(network: network, previous: previous,
            automatic: true, savedHotspot: savedHotspot.requestingSetup(configuredSSID: configured))
        }
      }
      guard let device else { throw CameraAccessory.Failure.needsSelection }
      let quick = timing?.fastJoin == true
      let recoverRoute = timing?.canRecoverRoute == true
      let address = try await gate.run {
        try await CameraNetwork.joinAccessory(
          device, network: network, allowJoin: allowJoin, fastReconnect: quick,
          canRecover: { [weak self] in
            guard let self else { return false }
            return recoverRoute && foreground && tab == 0 && !userStopped && autoReconnect
              && rememberHotspot && !manualSelectionRequired && authorization.hasBoundGrant(for: network.ssid)
          }
        ) { radio.trace($0) }
      }
      return .accessory(address)
    } catch CameraAccessory.Failure.connectionFailed {
      // Only a user-initiated picker can reach this path. A failed sheet is
      // never itself consent to reconfigure Wi-Fi.
      _ = try await offerWiFi(canAuthorize: false)
      return .requestSystemWiFi
    }
  }

  private func connect(_ source: Source, automatic: Bool) async {
    guard let store, let root else { return }
    let defaults = UserDefaults.standard
    var candidate: CameraBluetooth.Candidate?
    var previousLab: LabBinding?
    var pendingLab: LabBinding?
    var timing: CameraReconnect.Timing?
    var labFirmware: String?
    var previousBinding: String?
    var joinedSSID: String?
    var hotspotPolicy = CameraReconnect.Hotspot.temporary
    var pendingDriver: (any CameraDriver)?
    do {
      try Task.checkCancellation()
      let client = defaults.string(forKey: "client").flatMap(UUID.init(uuidString:)) ?? UUID()
      defaults.set(client.uuidString, forKey: "client")
      let mock: Bool
      let ip: String
      switch source {
      #if targetEnvironment(simulator)
      case .mock:
        bluetooth.stop()
        if ProcessInfo.processInfo.arguments.contains("-LumivoWiFiRecoveryTest") {
          phase = "joiningWiFi"
          incompleteSetup = .init(peer: UUID(), fingerprint: Data(repeating: 1, count: 32))
          let saved = ProcessInfo.processInfo.arguments.contains("-LumivoSavedRouteTest")
          if try await offerWiFi(canAuthorize: saved) == .authorize {
            // Simulate a failed picker after the user requested setup.
            _ = try await offerWiFi(canAuthorize: false)
          }
          incompleteSetup = nil
        }
        mock = true
        ip = "127.0.0.1"
      #endif
      case .manual(let ssid, let password):
        bluetooth.stop()
        mock = false
        ip = host
        if !ssid.isEmpty {
          phase = "joiningWiFi"
          let _ = try await gate.run {
            try await CameraNetwork.join(ssid: ssid, password: password)
          }
        }
      case .nearby(let peer, let systemWiFi):
        mock = false
        candidate = peer
        phase = "discovering"
        let radio = bluetooth
        previousBinding = defaults.string(forKey: "camera.identity")
        previousLab = try CameraBinding.load()
        let authorization = accessory
        if systemWiFi {
          guard offersSystemWiFi(for: peer), !automatic || (usingSystemWiFi && previousLab != nil)
          else { throw Fault.changed }
        }
        let configured = systemWiFi && rememberHotspot ? await CameraNetwork.configuredSystemSSID() : nil
        let upgradeHotspot = automatic && systemWiFi && authorization.enabled
        if automatic && systemWiFi {
          guard rememberHotspot, configured != nil || authorization.hasMigratedSystemGrant
          else { throw CameraAccessory.Failure.needsSelection }
        }
        let hasGrant: @MainActor @Sendable (String) -> Bool = { ssid in
          if systemWiFi {
            return configured?.utf8.elementsEqual(ssid.utf8) == true
              || (CameraNetwork.isSavedSystemNetwork(ssid) && authorization.hasGrant(for: ssid))
          }
          return authorization.hasBoundGrant(for: ssid)
        }
        let network = try await gate.run {
          try await radio.open(peer, client: client, automatic: automatic, hasBoundGrant: hasGrant)
        }
        // The name can be resolved while rechecking a stale selection.
        if let refreshed = radio.selected, refreshed.id == peer.id { candidate = refreshed }
        var credentialMatches = false
        labFirmware = network.firmware
        if let pin = network.pin {
          guard previousBinding == previousLab?.deviceID else { throw Fault.changed }
          let proposal = try LabBinding.propose(
            previous: previousLab, offered: pin, change: network.change, automatic: automatic)
          if let previousLab {
            let matches = CameraBinding.matches(
              previousLab, client: client, ssid: network.ssid, password: network.password)
            credentialMatches = matches
            var verifiedAccessoryRenewal = false
            if case .verifiedRenewal = network.change {
              guard matches, hasGrant(network.ssid) else { throw Fault.changed }
              verifiedAccessoryRenewal = !systemWiFi && authorization.hasBoundGrant(for: network.ssid)
            }
            let legacy = defaults.bool(forKey: "camera.conservativeTiming")
            timing = CameraReconnect.Timing(
              automatic: automatic, alreadyRetried: alreadyRetried, credentialMatches: matches,
              sameLeaf: previousLab.fingerprint == pin, boundGrant: hasGrant(network.ssid),
              remember: rememberHotspot, slowJoin: legacy || defaults.bool(forKey: "camera.slowJoin"),
              slowGallery: legacy || defaults.bool(forKey: "camera.slowGallery"),
              verifiedAccessoryRenewal: verifiedAccessoryRenewal)
            radio.trace("lab.binding.check credential=\(matches) leaf=\(previousLab.fingerprint == pin)")
          } else {
            if systemWiFi, incompleteSetup?.canRetryWiFi(
              peer: peer.id, fingerprint: pin, automatic: automatic) != true {
              incompleteSetup = nil
              throw Fault.changed
            }
            incompleteSetup = .init(peer: peer.id, fingerprint: pin)
          }
          pendingLab = CameraBinding.prepared(
            proposal, client: client, ssid: network.ssid, password: network.password)
        } else if systemWiFi || previousLab != nil || network.change != .none { throw Fault.changed }
        try Task.checkCancellation()
        phase = "joiningWiFi"
        radio.trace("wifi.join.begin")
        joinedSSID = network.ssid
        let mayPrompt = !(automatic && alreadyRetried && retryExistingRouteOnly)
        var useSystem = systemWiFi && !upgradeHotspot
        var verifiedRoute: String?
        if upgradeHotspot {
          guard network.pin != nil, pendingLab != nil, credentialMatches,
            foreground, tab == 0, !configuringConnection, !userStopped, autoReconnect,
            rememberHotspot, !manualSelectionRequired
          else { throw CameraAccessory.Failure.needsSelection }
        }
        if authorization.enabled && network.pin != nil && !useSystem {
          let savedHotspot: AccessoryAuthorization.SavedHotspot? = upgradeHotspot
            ? .init(configuredSSID: configured, credentialMatches: credentialMatches)
            : nil
          radio.trace("wifi.timing.fast=\(timing?.fastJoin == true)")
          switch try await accessoryRoute(
            network: network, automatic: automatic, savedHotspot: savedHotspot,
            allowJoin: mayPrompt, timing: timing) {
          case .accessory(let address): verifiedRoute = address
          case .saved(let address):
            hotspotPolicy = .verified
            verifiedRoute = address
          case .requestSystemWiFi: useSystem = true
          }
        }
        if let verifiedRoute {
          ip = verifiedRoute
        } else if useSystem {
          guard pendingLab != nil, !network.password.isEmpty, CameraDiscovery.isS9(candidate?.name ?? ""),
            let policy = AccessoryAuthorization.systemWiFi(
              automatic: automatic, confirmed: !automatic, remember: rememberHotspot,
              configuredSSID: configured, offeredSSID: network.ssid, credentialMatches: credentialMatches)
          else { throw CameraAccessory.Failure.needsSelection }
          incompleteSetup?.choseWiFi = true
          joiningWithSystemWiFi = true
          hotspotPolicy = policy
          ip = try await gate.run {
            try await CameraNetwork.join(ssid: network.ssid, password: network.password, policy: policy,
              mayRequestJoin: mayPrompt, requireExisting: automatic) { radio.trace($0) }
          }
        } else {
          let confirmed: Data?
          if case .userConfirmed(let old) = network.change { confirmed = old } else { confirmed = nil }
          let policy = CameraReconnect.hotspot(
            preference: rememberHotspot, previous: radio.savedS9Pin, offered: network.pin,
            firstSelection: previousBinding == nil && !automatic && CameraDiscovery.isS9(peer.name),
            confirmedReplacement: confirmed)
          hotspotPolicy = policy
          ip = try await gate.run {
            try await CameraNetwork.join(ssid: network.ssid, password: network.password, policy: policy,
                                         mayRequestJoin: mayPrompt) {
              radio.trace($0)
            }
          }
        }
      }
      try Task.checkCancellation()
      if candidate != nil { bluetooth.trace("wifi.endpoint.verified") }
      let endpoint = try CameraEndpoint(ip)
      let driver: any CameraDriver
      if mock {
        #if targetEnvironment(simulator)
          if ProcessInfo.processInfo.arguments.contains("-LumivoDirectoryFixture") {
            driver = LabCamera(directoryFixture: gate, store: store)
          } else {
            driver = MockCamera(denyFirstGallery: ProcessInfo.processInfo.arguments.contains("-LumivoGalleryDeniedTest"))
          }
        #else
          throw Fault.unsupported
        #endif
      } else if let pendingLab {
        driver = LabCamera(gate: gate, store: store, client: client, binding: pendingLab, firmware: labFirmware) { [weak bluetooth] event in
          Task { @MainActor in bluetooth?.trace(event) }
        }
      } else {
        let addressPin = defaults.string(forKey: "pin." + ip)
        var pin = addressPin
        if candidate != nil, let known = defaults.string(forKey: "camera.identity") {
          guard addressPin == nil || addressPin == known else { throw Fault.changed }
          pin = known
        }
        driver = Panasonic(client: client, pinnedID: pin, gate: gate)
      }
      pendingDriver = driver
      phase = "authorizing"
      if candidate != nil { bluetooth.trace("camera.authorization.begin") }
      let info = try await driver.connect(to: endpoint)
      try Task.checkCancellation()
      if candidate != nil {
        guard defaults.string(forKey: "camera.identity") == previousBinding else { throw Fault.changed }
        if let pendingLab {
          guard info.id == pendingLab.deviceID, let joinedSSID else { throw Fault.changed }
          if joiningWithSystemWiFi {
            if automatic, await CameraNetwork.configuredSystemSSID()?.utf8.elementsEqual(joinedSSID.utf8) != true {
              throw CameraAccessory.Failure.needsSelection
            }
            try Task.checkCancellation()
          } else if accessory.enabled && !accessory.hasGrant(for: joinedSSID) { throw Fault.changed }
          try CameraBinding.commit(pendingLab, replacing: previousLab)
          // Clear a backoff only after this stage has actually succeeded.
          defaults.removeObject(forKey: "camera.slowJoin")
          let changed = previousLab.map { $0.fingerprint != pendingLab.fingerprint } ?? false
          bluetooth.trace("lab.binding.committed enrolled=\(pendingLab.networkTag != nil) changed=\(changed) retained=\(previousBinding == info.id)")
        }
      }
      if !mock {
        host = ip
        if pendingLab == nil { defaults.set(info.id, forKey: "pin." + ip) }
        defaults.set(ip, forKey: "lastIP")
        if let candidate {
          if joiningWithSystemWiFi, pendingLab != nil, let joinedSSID {
            if hotspotPolicy != .temporary { CameraNetwork.confirmNetwork(joinedSSID) }
            CameraNetwork.recordSystemChoice(joinedSSID)
            usingSystemWiFi = true
            bluetooth.trace("wifi.alternative.verified")
          } else if accessory.enabled, pendingLab != nil, let joinedSSID {
            accessory.didVerify(joinedSSID)
            usingSystemWiFi = false
          } else if hotspotPolicy == .provisional, let joinedSSID {
            CameraNetwork.confirmNetwork(joinedSSID)
          }
          manualSelectionRequired = false
          incompleteSetup = nil
          if pendingLab == nil { defaults.set(info.id, forKey: "camera.identity") }
          defaults.set(candidate.id.uuidString, forKey: "camera.peripheral")
          defaults.set(info.model, forKey: "camera.name")
          if pendingLab != nil, CameraDiscovery.isS9(candidate.name) {
            defaults.set(candidate.nameDigest, forKey: "camera.nameDigest")
          } else {
            defaults.removeObject(forKey: "camera.nameDigest")
          }
          savedName = info.model
        }
      }
      camera = driver
      assets = []
      catalog = []
      selection = []
      next = nil
      galleryIssue = nil
      galleryTotal = nil
      labFolder = nil
      do {
        // The S9 can acknowledge login before its gallery is ready. Wait once,
        // without replaying rejected authorization or directory requests.
        if pendingLab != nil {
          phase = "browsing"
          let quick = timing?.fastGallery == true
          bluetooth.trace("camera.gallery.timing.fast=\(quick)")
          try await Task.sleep(for: CameraReconnect.Timing.galleryDelay(fast: quick))
        }
        try await page()
        if pendingLab != nil {
          defaults.removeObject(forKey: "camera.slowGallery")
          defaults.removeObject(forKey: "camera.conservativeTiming")
        }
      } catch LabResponseError.rejected(403) {
        // Authentication succeeded. Retain the pinned session for a user-initiated read only.
        try Task.checkCancellation()
        if timing?.fastGallery == true { defaults.set(true, forKey: "camera.slowGallery") }
        galleryIssue = galleryDenied
        phase = "galleryBlocked"
        if candidate != nil { bluetooth.trace("camera.gallery.rejected code=403") }
      }
      try Task.checkCancellation()
      if candidate != nil && galleryIssue == nil { bluetooth.trace("camera.gallery.ready count=\(assets.count)") }
      connectedSSID = pendingLab == nil ? nil : joinedSSID
      alreadyRetried = false
      session = info
      await restoreWorkflow()
      engine = Engine(driver: driver, store: store, root: root)
      if let connectedSSID, foreground, tab == 0, !configuringConnection {
        checkRoute(ssid: connectedSSID, scope: info.scope)
      }
    } catch {
      if let failure = error as? CameraBluetooth.Failure, incompleteSetup?.peer == candidate?.id {
        switch failure {
        case .registration, .registrationLost, .timeout(.registration), .identityChanged:
          incompleteSetup = nil
        default: break
        }
      }
      if candidate != nil {
        if let failure = error as? CameraNetwork.Failure {
          if timing?.fastJoin == true, failure == .timeout || failure == .joinFailed {
            defaults.set(true, forKey: "camera.slowJoin")
          }
          bluetooth.trace("wifi.failed \(failure)")
        } else if error is CancellationError {
          bluetooth.trace("connection.cancelled")
        } else if let failure = error as? CameraAccessory.Failure {
          bluetooth.trace("ask.failed \(failure)")
        } else if !(error is CameraBluetooth.Failure) {
          bluetooth.trace(phase == "browsing" ? "gallery.failed" : "authorization.failed", error: error)
        }
      }
      await pendingDriver?.disconnect()
      bluetooth.stop()
      if hotspotPolicy == .provisional { await CameraNetwork.discardPendingNetwork() }
      session = nil
      camera = nil
      engine = nil
      assets = []
      next = nil
      galleryIssue = nil
      galleryTotal = nil
      labFolder = nil
      guard !Task.isCancelled else { phase = "idle"; return }
      phase = "error"
      connectionIssue = connectionMessage(error)
      if candidate != nil {
        recover(error, canReuse: hotspotPolicy == .verified && CameraNetwork.isRemembered(joinedSSID))
      }
    }
  }

  private func recover(_ error: Error, canReuse: Bool) {
    let failure: CameraReconnect.Failure
    switch error {
    case CameraBluetooth.Failure.identityChanged:
      needsWiFiSelection = false
      failure = .identity
    case CameraAccessory.Failure.needsSelection:
      needsWiFiSelection = true
      failure = .identity
    case CameraBluetooth.Failure.lost, CameraBluetooth.Failure.stale,
      CameraBluetooth.Failure.timeout(.link), CameraBluetooth.Failure.timeout(.rediscover),
      CameraBluetooth.Failure.timeout(.services), CameraBluetooth.Failure.timeout(.characteristics):
      failure = .transport
    case CameraNetwork.Failure.timeout: failure = .routeTimeout
    case CameraNetwork.Failure.cancelled: failure = .userCancelled
    default: failure = .authorization
    }
    switch CameraReconnect.action(failure, verified: bluetooth.hasSavedS9,
      active: foreground && tab == 0, alreadyRetried: alreadyRetried, mayReuseHotspot: canReuse) {
    case .stop: return
    case .manualSelection:
      manualSelectionRequired = true
      bluetooth.trace("scan.selectionRequired")
      // Resume only after begin() releases its busy state.
      phase = "selectionRequired"
    case .retry:
      guard autoReconnect, !manualSelectionRequired, !userStopped else { return }
      alreadyRetried = true
      retryExistingRouteOnly = failure == .routeTimeout
      bluetooth.trace("connection.retryScheduled")
      connectionIssue = nil
      phase = "retrying"
      recoveryTask = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(2)) } catch { return }
        guard let self, !Task.isCancelled, foreground, tab == 0, !running, !busy,
          session == nil, connectionIssue == nil else { return }
        phase = "idle"
        discover()
      }
    }
  }

  private func connectionMessage(_ error: Error) -> String {
    if let issue = error as? CameraAccessory.Failure {
      switch issue {
      case .needsSelection:
        if usingSystemWiFi {
          return tr("请选择相机，点「使用配件授权」设置自动加入。也可以选择用系统 Wi-Fi 连接。无需删除配对。",
            "Select the camera and tap Use accessory setup for Auto-Join, or connect with Wi-Fi. Keep the existing pairing.")
        }
        return tr("请点选这台相机，按系统提示授权使用相机 Wi-Fi。无需删除配对。", "Select your camera and authorize its Wi-Fi when prompted. Keep the existing pairing.")
      case .cancelled: return tr("已取消配件授权。", "Accessory setup cancelled.")
      case .restricted: return tr("iOS 已限制配件访问。请检查系统权限后重试。", "iOS restricted accessory access. Check permissions before trying again.")
      case .connectionFailed: return tr("iOS 未能添加配件。请保持相机唤醒并重新选择。", "iOS could not add the accessory. Keep the camera awake and select it again.")
      case .mismatch: return tr("相机热点与已授权的配件不匹配。请核对机身并重新选择。", "Camera Wi-Fi does not match the authorized accessory. Check the camera and select it again.")
      case .unavailable: return tr("系统配件服务未就绪，请重新打开 Lumivo。", "Accessory setup is unavailable. Reopen Lumivo.")
      case .expired, .setup: return tr("配件授权未完成。请保持相机唤醒，再点选这台相机。", "Setup did not finish. Wake the camera and select it again.")
      }
    }
    if let failure = error as? CameraBluetooth.Failure {
      if bluetooth.hasSavedS9 {
        switch failure {
        case .registrationLost, .registration, .timeout(.registration):
          return tr("S9 未完成重连。保持正常取景，断开其他应用的相机连接后再试，无需添加新设备。",
            "S9 reconnection interrupted. Keep the camera awake, disconnect other camera apps and try again. No new pairing is needed.")
        case .timeout(.rediscover), .timeout(.link), .stale, .lost:
          return tr("暂时联系不上已绑定的 S9。轻按半程快门唤醒，保持蓝牙开启，再重新搜索。",
            "Your saved S9 is out of reach. Half-press the shutter to wake it, leave Bluetooth on and scan again.")
        case .identityChanged:
          return tr("相机身份与记录不同。请核对机身名称，确认是自己的 S9 后再点选并确认重新绑定。无需删除配对。",
            "Camera identity changed. Check the camera name and select your S9 to confirm a rebind. Keep the existing pairing.")
        default: break
        }
      }
      switch failure {
      case .registrationLost, .registration, .timeout(.registration):
        return tr("配对未完成。如果这部 iPhone 连过 S9，请退出「添加新设备」，回到正常取景后点「重新搜索」。首次配对请在机身选择「蓝牙 → 配对 → 添加新设备」。",
          "Pairing didn’t finish. If this iPhone has connected before, exit Add New Device, return to shooting mode and tap Search again. For a new pairing, choose Bluetooth → Pairing → Add New Device on the S9.")
      case .hotspot, .timeout(.startAP), .timeout(.waitAP):
        return tr("相机未确认启动热点，请检查机身提示。", "The camera did not confirm hotspot startup. Check its display.")
      case .identityChanged:
        return tr("机身型号或证书与记录不符。已停止连接，请核对所选机身。", "The camera model or certificate does not match. Check the selected camera.")
      case .wrongCamera:
        return tr("尚未识别到 S9 名称。请等待相机名称显示后再选择。", "Wait for the S9 name to appear before selecting it.")
      case .rejected(let code):
        let hex = String(code, radix: 16, uppercase: true)
        return tr("蓝牙已连接，相机拒绝了当前请求（ATT 0x\(hex)）。尚未加入 Wi-Fi。",
          "Bluetooth connected. Camera rejected the request (ATT 0x\(hex)). Wi-Fi was not joined.")
      case .permission:
        return tr("相机要求蓝牙认证或加密。请核对机身与 iPhone 的配对提示。", "Bluetooth authentication or encryption required. Check both devices for a pairing prompt.")
      case .unsupported:
        return tr("蓝牙已连接，但相机未提供兼容的热点信息。请查看设置中的连接日志。", "Bluetooth connected, but compatible network details are unavailable. See the connection log.")
      case .timeout(.rediscover), .stale:
        return tr("没有再次收到相机的蓝牙广播。请唤醒相机，确认蓝牙已开启后重新搜索。", "The camera stopped advertising. Wake it, check that Bluetooth is on and search again.")
      case .timeout(.link):
        return tr("蓝牙连接超时。请保持相机唤醒，断开其他应用的相机连接后再试。", "Bluetooth timed out. Keep the camera awake, disconnect other camera apps and try again.")
      case .timeout(.networkName), .timeout(.networkKey):
        return tr("蓝牙已连接，等待读取热点信息超时。请检查机身配对提示。", "Bluetooth connected. Timed out reading network information. Check the camera for pairing prompts.")
      case .timeout:
        return tr("蓝牙已连接，读取相机服务超时。", "Bluetooth connected. Camera service discovery timed out.")
      case .lost:
        return tr("蓝牙连接失败或已断开。请查看设置中的连接日志。", "Bluetooth connection failed or was lost. See the connection log in Settings.")
      case .readFailed:
        return tr("无法读取蓝牙服务或热点信息。请查看设置中的连接日志。", "Could not read Bluetooth services or network details. See the connection log in Settings.")
      }
    }
    if let failure = error as? CameraNetwork.Failure {
      switch failure {
      case .cancelled:
        return tr("已取消加入相机 Wi-Fi。", "Joining camera Wi-Fi was cancelled.")
      case .invalidCredentials:
        return tr("无法识别相机的网络信息。", "Camera Wi-Fi details could not be used.")
      case .joinFailed, .wrongNetwork, .timeout:
        return tr("相机 Wi-Fi 未就绪。请保持相机唤醒，在 iPhone 上确认加入网络后重试。无需重新配对。",
          "Camera Wi-Fi is not ready. Keep the camera awake and accept any iPhone join prompt. No new pairing is needed.")
      }
    }
    if let error = error as? URLError, [.serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
      .serverCertificateHasBadDate, .serverCertificateNotYetValid].contains(error.code)
    {
      return tr("相机证书验证失败，已停止连接。请核对机身与相机网络。", "Could not verify the camera certificate. Check the camera and its network.")
    }
    switch error as? Fault {
    case .changed: return tr("相机身份不符，已停止连接。请核对机身。", "Camera identity changed. Check the camera before reconnecting.")
    case .unsupported: return tr("该相机的授权方式暂不支持。", "This camera's authorization method is not supported.")
    case .busy: return tr("相机正忙，请结束其他应用的连接后重试。", "Camera busy. Close other camera connections before retrying.")
    case .denied: return tr("机身未授权连接。", "Camera authorization was declined.")
    default: return tr("无法打开相机图库。请检查本地网络权限与机身连接状态。", "Cannot open the gallery. Check Local Network access and camera status.")
    }
  }
  func page(indexing: Bool = false) async throws {
    guard let camera else { return }
    let deepScroll = next != nil && assets.count >= 2 * LabCatalog.browseLimit
    let limit = camera is LabCamera ? (indexing || deepScroll ? LabCatalog.scanLimit : LabCatalog.browseLimit) : 50
    if !indexing { phase = "browsing" }
    for _ in 0..<8 {
      let result = try await camera.listAssets(cursor: next, limit: limit)
      // A completed camera page advances the driver's cursor even if the user
      // cancelled concurrently. Keep the page and cursor together.
      if let token = next, result.next == token { throw Fault.changed }
      assets += result.assets
      catalog += MediaItem.catalog(result.assets)
      if let lab = camera as? LabCamera {
        galleryTotal = result.total
        labFolder = await lab.folder
      }
      #if targetEnvironment(simulator)
      if camera is MockCamera { galleryTotal = result.total }
      #endif
      next = result.next
      galleryIssue = nil
      if indexing && camera is LabCamera {
        bluetooth.trace("camera.gallery.page rows=\(result.assets.count) loaded=\(assets.count) total=\(galleryTotal ?? 0)")
      }
      try Task.checkCancellation()
      if !result.assets.isEmpty || next == nil { break }
    }
    if !indexing { phase = "ready" }
  }
  func discoverRootFolders() async throws {
    guard let driver = camera as? LabCamera, let scope = session?.scope else { throw Fault.disconnected }
    while let folder = labFolder, !folder.complete {
      try Task.checkCancellation()
      guard !busy, !running, session?.scope == scope else { throw CancellationError() }
      let snapshot = try await driver.discoverNextFolder()
      guard session?.scope == scope, (camera as? LabCamera) === driver,
            snapshot.active == labFolder?.active else { throw CancellationError() }
      labFolder = snapshot
    }
  }

  func refreshRootFolders() async {
    guard let driver = camera as? LabCamera, !busy, !running else { return }
    busy = true
    defer { busy = false }
    do {
      let result = try await driver.refreshDirectory()
      if (camera as? LabCamera) === driver { labFolder = result }
    } catch { notice = "暂时无法刷新文件夹，请重试。" }
  }

  func switchLabFolder(to entry: LabCamera.Folder.Entry) async -> Bool {
    guard let driver = camera as? LabCamera, let folder = labFolder, session != nil,
      folder.entries.contains(entry), !busy, !running, !updatingHistory else { return false }
    if entry == folder.active { return true }
    busy = true
    defer { busy = false }
    do {
      let result = try await driver.switchFolder(to: entry)
      let active = await driver.folder
      guard (camera as? LabCamera) === driver else { return false }
      assets = result.assets
      catalog = MediaItem.catalog(result.assets)
      galleryTotal = result.total
      labFolder = active
      next = result.next
      currentFolderPath = ""
      galleryIssue = nil
      completionMessage = nil
      phase = "ready"
      selection = []
      refreshCatalog()
      return true
    } catch {
      if case Fault.changed = error, folder.reused, let fresh = try? await driver.refreshDirectory(invalidate: true),
         (camera as? LabCamera) === driver {
        labFolder = fresh
        notice = "相机目录已有变化，正在重新查找文件夹。"
      } else {
        notice = "未能切换目录，已保留当前内容。请重试。"
      }
      return false
    }
  }
  func more() async {
    guard !busy, !running, session != nil, next != nil || galleryIssue != nil else { return }
    busy = true
    let prior = catalog.count
    defer { busy = false; refreshCatalog(appendedFrom: prior) }
    do {
      try await page()
      galleryIssue = nil
      if camera is LabCamera { bluetooth.trace("camera.gallery.ready count=\(assets.count)") }
    } catch {
      phase = "galleryBlocked"
      if case LabResponseError.rejected(403) = error {
        galleryIssue = galleryDenied
      } else {
        galleryIssue = tr("读取图库失败。可以重试，或断开后重新连接相机。", "Could not load the gallery. Retry or disconnect and reconnect.")
      }
      if camera is LabCamera { bluetooth.trace("gallery.failed", error: error) }
    }
  }
  func start(_ queue: [Item]) {
    guard !running, !busy, !updatingHistory, !queue.isEmpty, galleryIssue == nil || !assets.isEmpty,
      let engine, let store, let session,
      queue.allSatisfy({ $0.device == session.id }) else { return }
    running = true
    completionMessage = nil
    let batches = Set(queue.map(\.job))
    current = Set(queue.map(\.id)).union(items.filter { batches.contains($0.job) }.map(\.id))
    phase = "transferring"
    rates = nil
    progress = SyncProgress(total: current.count)
    let idleTimer = UIApplication.shared.isIdleTimerDisabled
    UIApplication.shared.isIdleTimerDisabled = true
    background.begin()
    worker = Task {
      await store.beginTracking()
      let monitor = Task {
        while !Task.isCancelled {
          try? await Task.sleep(for: .milliseconds(350))
          guard !Task.isCancelled else { return }
          rates = engine.meter.sample()
          applyUpdates(await store.takeUpdates())
          updateProgress()
        }
      }
      var failure: Error?
      do {
        try await engine.run(queue, session: session, exporter: DeviceExporter(store: store), retries: 2, pipeline: true)
      } catch {
        failure = error
      }
      monitor.cancel()
      await monitor.value
      applyUpdates(await store.takeUpdates(finish: true))
      // Recover a committed import intent even if the final receipt could not be saved.
      if items.contains(where: { $0.state == .importing }), let root {
        do {
          replaceHistory(try await store.reconcile(root: root))
        } catch {
          failure = Fault.store
        }
      }
      rates = engine.meter.sample()
      interruptions = (try? await store.interruptions(device: session.id)) ?? interruptions
      UIApplication.shared.isIdleTimerDisabled = idleTimer
      running = false
      isCancellingSync = false
      progress = nil
      refreshCatalog()
      worker = nil
      let batch = items.filter { current.contains($0.id) }
      let complete = failure == nil && batch.count == current.count && batch.allSatisfy { $0.state == .completed }
      phase = complete ? "ready" : "paused"
      let saved = batch.filter { $0.state == .completed }.count
      let failed = batch.filter { $0.state == .failed }.count
      let pendingCount = max(0, current.count - saved - failed)
      let finished = Set(batch.filter { $0.state == .completed }.map { $0.variant.rawValue + ":" + $0.remote })
      if complete {
        selection = []
      } else {
        selection.subtract(finished)
      }
      if batch.contains(where: { $0.state == .importUnknown || $0.state == .importing }) {
        completionMessage = "有保存结果待核对，请先到记录页核对，避免重复保存。"
      } else if complete {
        completionMessage = "同步完成，成功 \(saved)，失败 \(failed)，跳过 0"
      } else {
        let reason = Task.isCancelled ? "传输已取消" : "传输已暂停"
        completionMessage = "\(reason)，成功 \(saved)，失败 \(failed)，未传输 \(pendingCount)。请到记录页查看并继续。"
      }
      background.end(complete)
    }
  }
  func pause() { worker?.cancel() }
  func change(_ item: Item, _ state: Stage) async {
    guard !running, !updatingHistory, let store else { return }
    updatingHistory = true
    defer { updatingHistory = false }
    do {
      guard var x = try await store.item(item.id), x.state == item.state else { return }
      switch (x.state, state) {
      case (.importUnknown, .completed), (.importUnknown, .paused): break
      case (.queued, .cancelled), (.paused, .cancelled), (.readyToImport, .cancelled),
        (.resolving, .cancelled), (.downloading, .cancelled), (.verifying, .cancelled),
        (.failed, .cancelled): break
      default: return
      }
      x.state = state
      x.error = nil
      try await store.save([x])
      applyUpdates([x])
      refreshCatalog()
      interruptions = try await store.interruptions(device: x.device)
    } catch { notice = tr("记录保存失败", "History update failed") }

  }
}
@main struct LumivoApp: App {
  @State private var library = Library()
  @Environment(\.scenePhase) private var phase
  var body: some Scene {
    WindowGroup {
      TabView(selection: $library.tab) {
        Tab(tr("同步", "Sync"), systemImage: "arrow.triangle.2.circlepath", value: 0) { Gallery() }
        Tab(tr("记录", "History"), systemImage: "clock", value: 1) { Transfers() }
      }.environment(library).task { await library.setup() }
        // Observe the live scene independently of SQLite startup. The initial
        // scene value captured before an await may already be stale at return.
        .onChange(of: phase, initial: true) { _, new in
          library.bluetooth.trace("scene." + (new == .active ? "active" : new == .inactive ? "inactive" : "background"))
          if new == .background {
            library.setForeground(false)
            library.background.background()
          } else if new == .active { library.setForeground(true) }
        }
        .onChange(of: library.tab) { _, tab in
          if tab == 0 { library.setForeground(phase == .active) }
          else { library.leaveSyncTab() }
        }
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
    "selectionRequired": ("请核对相机", "Check camera identity"),
    "retrying": ("正在重新连接", "Reconnecting"),
    "idle": ("未连接", "Disconnected"), "joiningWiFi": ("正在加入热点", "Joining Wi-Fi"),
    "discovering": ("发现设备", "Discovering"), "authorizing": ("等待机身确认", "Awaiting approval"),
    "galleryBlocked": ("图库读取中断", "Gallery unavailable"),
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
    "store": ("无法保存传输记录", "History write failed"),
    "malformed": ("无法识别相机返回的数据", "Unexpected camera response"),
    "limit": ("内容超过支持范围", "Content exceeds limits"),
    "unsafeURL": ("资源不属于当前相机", "Resource does not belong to this camera"),
    "transient": ("传输未完成，可重试", "Transfer interrupted. Retry when ready."),
    "file": ("文件读写失败", "File operation failed"),
    "disconnected": ("相机已断开", "Camera disconnected"),
  ]
  guard let pair = names[value] else { return value }
  return tr(pair.0, pair.1)
}
