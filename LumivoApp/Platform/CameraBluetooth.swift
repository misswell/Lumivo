import CameraCore
import CoreBluetooth
import CryptoKit
import Foundation
import OSLog
import Observation

/// A link to a peripheral is not a camera authorization. Trust is committed by Library
/// only after the Wi-Fi driver reports a matching device identity.
@MainActor @Observable final class CameraBluetooth: NSObject {
  struct Candidate: Identifiable, Equatable {
    let id: UUID
    let name: String
    var requiresExistingPin = false
    var nameDigest: Data { Data(SHA256.hash(data: Data(name.utf8))) }
  }
  struct BindingRequest: Identifiable {
    let id = UUID()
    let name: String
  }
  private(set) var bindingRequest: BindingRequest?
  struct Network: Sendable {
    let ssid: String
    let password: String
    var pin: Data? = nil
    var firmware: String? = nil
    var change = LabBinding.Change.none
  }
  enum State: Equatable {
    case idle, scanning, empty, denied, disabled, unavailable
    case refreshing, linking, reading, linked, disconnected
  }
  typealias Step = CameraDiscovery.Step
  enum Failure: Error {
    case timeout(Step)
    case rejected(Int)
    case registration, registrationLost, hotspot, wrongCamera, identityChanged
    case lost, unsupported, permission, readFailed, stale
  }
  private static let logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Lumivo", category: "CameraConnection")
  private(set) var diagnostics: [String] = []
  private(set) var step: Step?
  @ObservationIgnored private var started = ContinuousClock.now
  @ObservationIgnored private var seen = [UUID: ContinuousClock.Instant]()
  @ObservationIgnored private var expected: CBCharacteristic?
  @ObservationIgnored private var generation = 0

  // Only fixed event names, stage names, counts and allowlisted error domains leave this class.
  func trace(_ event: String, error: Error? = nil) {
    let elapsed = started.duration(to: .now).components
    let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
    var line = "+\(ms)ms \(event)"
    if let error {
      let ns = error as NSError
      let domain =
        [
          "CBErrorDomain", "CBATTErrorDomain", "NSURLErrorDomain",
          "NEHotspotConfigurationErrorDomain", "NSPOSIXErrorDomain",
        ].contains(ns.domain)
        ? ns.domain : "other"
      line += " \(domain) code=\(ns.code)"
    }
    diagnostics.append(line)
    if diagnostics.count > 100 { diagnostics.removeFirst(diagnostics.count - 100) }
    #if DEBUG && LUMIVO_DEVICE_PROBE
      print("LumivoTrace " + line)
      // Joining the camera AP can drop wireless debugging. Keep only fixed
      // milestone flags in this development build, never SSIDs or identifiers.
      if ["scene.", "ask.", "scan.", "radio.", "ble.link.begin", "lab.rotatedPeer.", "lab.model.", "ble.registration.", "ble.handshake.",
          "ble.connected", "ble.link.failed", "ble.disconnected", "lab.hotspot.",
          "lab.identity.", "lab.binding.", "wifi.", "tls.pinVerified", "lab.authorized",
          "camera.gallery.", "camera.original.", "picker.pinch.", "authorization.failed", "connection.retryScheduled"].contains(where: event.hasPrefix) {
        probeEvents.append(line)
        if probeEvents.count > 100 { probeEvents.removeFirst() }
        try? Data(probeEvents.joined(separator: "\n").utf8).write(to: probeFile, options: .atomic)
      }
    #endif
    Self.logger.notice("\(line, privacy: .public)")
  }

  #if DEBUG && LUMIVO_DEVICE_PROBE
    @ObservationIgnored private var probeEvents: [String] = []
    private var probeFile: URL { URL.cachesDirectory.appending(path: "connection-milestones.txt") }
  #endif
  func clearDiagnostics() {
    #if DEBUG && LUMIVO_DEVICE_PROBE
      probeEvents.removeAll()
      try? FileManager.default.removeItem(at: probeFile)
    #endif
    diagnostics.removeAll()
    started = .now
  }

  private func enter(_ next: Step) {
    step = next
    timer?.cancel()
    trace("ble.\(next.rawValue).begin")
    timer = Task { [weak self] in
      do { try await Task.sleep(for: next.deadline) } catch { return }
      guard !Task.isCancelled, let self, self.step == next, self.waiting != nil else { return }
      self.abort(.timeout(next))
    }
  }
  private(set) var state = State.idle
  private(set) var cameras: [Candidate] = []
  private(set) var selected: Candidate?
  var onReconnect: ((Candidate) -> Void)?
  @ObservationIgnored private var hasBoundGrant: (@MainActor @Sendable (String) -> Bool)?
  @ObservationIgnored private var manager: CBCentralManager?
  @ObservationIgnored private var peers: [UUID: CBPeripheral] = [:]
  @ObservationIgnored private var current: CBPeripheral?
  @ObservationIgnored private var timer: Task<Void, Never>?
  @ObservationIgnored private var waiting: CheckedContinuation<Network, Error>?
  @ObservationIgnored private var pendingSSID: String?
  @ObservationIgnored private var nextRead: CBCharacteristic?
  private var scanningRequested = false
  private(set) var waitingForWake = false
  var savedS9Pin: Data? {
    let prefs = UserDefaults.standard
    guard let binding = try? CameraBinding.load(),
      let device = prefs.string(forKey: "camera.peripheral"), UUID(uuidString: device) != nil else { return nil }
    return binding.fingerprint
  }
  var hasSavedS9: Bool { savedS9Pin != nil }
  private var attempted = false
  @ObservationIgnored private var checkRotatedPeer: Task<Void, Never>?

  @ObservationIgnored private var clientID: UUID?
  @ObservationIgnored private var automaticAttempt = false
  @ObservationIgnored private var pairing: LabPairing?
  @ObservationIgnored private var fields: [LabPairing.Field: CBCharacteristic] = [:]
  private static let service = CBUUID(string: CameraDiscovery.cameraServiceUUID)
  private static let labService = CBUUID(string: CameraDiscovery.Profile.labService)
  @ObservationIgnored private var profile: CameraDiscovery.Profile?

  func scan(_ mode: CameraReconnect.Discovery) {
    guard mode != .paused, current == nil, waiting == nil, !scanningRequested else { return }
    attempted = mode == .listOnly
    checkRotatedPeer?.cancel()
    waitingForWake = false
    seen.removeAll()
    trace("scan.request")
    scanningRequested = true
    cameras = []
    peers = [:]
    #if targetEnvironment(simulator)
      // UI tests exercise the no-result path without a simulator Bluetooth permission alert.
      if ProcessInfo.processInfo.arguments.contains("-LumivoRadioTest") {
        state = .scanning
        return
      }
    #endif
    if let manager {
      update(manager)
    } else {
      manager = CBCentralManager(
        delegate: self, queue: .main,
        options: [
          CBCentralManagerOptionShowPowerAlertKey: false
        ])
    }
  }

  /// A tap reserves this scan for the confirmation sheet. Keep the peer and its
  /// sightings for open(), but never start a timed reconnect under that sheet.
  func prioritizeManualSelection() {
    attempted = true
    checkRotatedPeer?.cancel()
    checkRotatedPeer = nil
    trace("scan.manualSelection")
  }

  func stop() {
    checkRotatedPeer?.cancel()
    waitingForWake = false
    if waiting != nil { trace("ble.cancelled") }
    generation += 1
    scanningRequested = false
    if manager?.isScanning == true { manager?.stopScan() }
    timer?.cancel()
    if let current {
      current.delegate = nil
      if manager?.state == .poweredOn { manager?.cancelPeripheralConnection(current) }
    }
    current = nil
    selected = nil
    finish(.failure(CancellationError()))
    state = .idle
    cameras = []
    peers = [:]
  }

  private func update(_ central: CBCentralManager) {
    trace("radio.state=\(central.state.rawValue)")
    if central.state != .poweredOn {
      let lost = current != nil || waiting != nil
      if lost {
        current?.delegate = nil
        current = nil
        selected = nil
        finish(.failure(Failure.lost))
      }
      guard scanningRequested || lost else { return }
      timer?.cancel()
      cameras = []
      peers = [:]
      switch central.state {
      case .unauthorized: state = .denied
      case .poweredOff: state = .disabled
      case .unsupported: state = .unavailable
      default: state = .idle
      }
      return
    }
    guard scanningRequested, !central.isScanning, current == nil else { return }
    waitingForWake = false
    state = .scanning
    // Begin with the service advertised by the S9, then include name-only models.
    central.scanForPeripherals(
      withServices: [Self.service, Self.labService],
      options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    timer?.cancel()
    timer = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(4)) } catch { return }
      guard let self, self.state == .scanning, !Task.isCancelled else { return }
      central.stopScan()
      central.scanForPeripherals(
        withServices: nil,
        options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
      do { try await Task.sleep(for: .seconds(21)) } catch { return }
      guard !Task.isCancelled, self.state == .scanning else { return }
      if CameraReconnect.waitForWake(verified: self.hasSavedS9, attempted: self.attempted,
           manuallyStopped: !self.scanningRequested, candidateCount: self.cameras.count) {
        // Late wakeups can arrive well after the initial 25-second discovery window.
        // Leave only the camera service filters active until we leave the sync page.
        central.stopScan()
        central.scanForPeripherals(withServices: [Self.service, Self.labService],
          options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        self.waitingForWake = true
        self.trace("scan.waitForWake")
        return
      }
      self.trace("scan.end count=\(self.cameras.count)")
      self.manager?.stopScan()
      self.scanningRequested = false
      self.state = .empty
    }
    for peer in central.retrieveConnectedPeripherals(withServices: [Self.service, Self.labService]) {
      record(peer, name: peer.name)
    }
  }

  private func record(_ peer: CBPeripheral, name: String?, advertised: Bool = false) {
    guard scanningRequested, state == .scanning else { return }
    if waitingForWake {
      waitingForWake = false
      trace("scan.woke")
    }
    let wasFirstAdvertisement = advertised && seen[peer.identifier] == nil
    if advertised { seen[peer.identifier] = .now }
    let candidate = Candidate(id: peer.identifier, name: String((name ?? "LUMIX").prefix(48)))
    if let index = cameras.firstIndex(where: { $0.id == candidate.id }) {
      if candidate.name != cameras[index].name,
        CameraDiscovery.isS9(candidate.name) || cameras[index].name == "LUMIX"
      {
        cameras[index] = candidate
        trace("scan.nameUpdated s9Hint=\(CameraDiscovery.isS9(candidate.name))")
        considerReconnect(candidate)
      } else if wasFirstAdvertisement {
        considerReconnect(cameras[index])
      }
      return
    }
    trace(
      "scan.found s9Hint=\(CameraDiscovery.isS9(candidate.name)) connected=\(peer.state == .connected)"
    )
    peers[candidate.id] = peer
    cameras.append(candidate)
    considerReconnect(candidate)
  }

  private func considerReconnect(_ candidate: Candidate) {
    let prefs = UserDefaults.standard
    // A service-only advertisement can precede the local name in the scan response.
    if prefs.string(forKey: "camera.identity")?.hasPrefix("lab:") == true,
      !CameraDiscovery.isS9(candidate.name) { return }
    if CameraDiscovery.isS9(candidate.name), prefs.string(forKey: "camera.identity") != nil {
      let same = prefs.string(forKey: "camera.peripheral").flatMap(UUID.init(uuidString:)) == candidate.id
      trace("scan.knownPeer match=\(same) attempted=\(attempted)")
    }
    if !attempted,
      CameraDiscovery.mayReconnect(
        candidate: candidate.id,
        saved: prefs.string(forKey: "camera.peripheral").flatMap(UUID.init(uuidString:)),
        hasVerifiedCamera: prefs.string(forKey: "camera.identity")?.isEmpty == false,
        manualDisconnect: !scanningRequested
      )
    {
      attempted = true
      trace("scan.reconnect")
      onReconnect?(candidate)
    } else if shouldCheckRotatedPeer(candidate) {
      // Allow a second camera or a response from the original UUID to arrive first.
      checkRotatedPeer?.cancel()
      let enrolled = (try? CameraBinding.load())?.networkTag != nil
      checkRotatedPeer = Task { [weak self] in
        do { try await Task.sleep(for: enrolled ? .milliseconds(700) : .seconds(2)) } catch { return }
        guard let self, self.state == .scanning, self.scanningRequested,
          self.cameras.first == candidate, self.shouldCheckRotatedPeer(candidate)
        else { return }
        self.attempted = true
        var peer = candidate
        peer.requiresExistingPin = true
        self.trace("scan.verifyRotatedPeer")
        self.onReconnect?(peer)
      }
    }
  }

  private func shouldCheckRotatedPeer(_ peer: Candidate) -> Bool {
    let prefs = UserDefaults.standard
    guard let id = prefs.string(forKey: "camera.peripheral").flatMap(UUID.init(uuidString:)),
      id != peer.id, let identity = prefs.string(forKey: "camera.identity"),
      identity.hasPrefix("lab:"), seen[peer.id] != nil else { return false }
    return CameraDiscovery.mayCheckRotatedPeer(
      name: peer.name, sameAdvertisedName: prefs.data(forKey: "camera.nameDigest") == peer.nameDigest,
      verifiedLabBinding: hasSavedS9,
      candidateCount: cameras.count, manualDisconnect: !scanningRequested, attempted: attempted)
  }

  func open(
    _ camera: Candidate, client: UUID, automatic: Bool,
    hasBoundGrant: @escaping @MainActor @Sendable (String) -> Bool
  ) async throws -> Network {
    try Task.checkCancellation()
    guard let manager, manager.state == .poweredOn, let peer = peers[camera.id],
      current == nil, waiting == nil
    else {
      trace("ble.selection.stale")
      throw Failure.stale
    }
    manager.stopScan()
    scanningRequested = false
    attempted = true
    timer?.cancel()
    generation += 1
    let attempt = generation
    clientID = client
    self.hasBoundGrant = hasBoundGrant
    automaticAttempt = automatic
    selected = camera
    trace("ble.start s9Hint=\(CameraDiscovery.isS9(camera.name))")
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        waiting = continuation
        if CameraDiscovery.needsRefresh(
          connected: peer.state == .connected,
          lastSeenAge: seen[camera.id]?.duration(to: .now))
        {
          // Another app may hold a system connection, suppressing adverts.
          // Only a fresh, exact peripheral match can serve a manual selection.
          if !automatic, CameraDiscovery.isS9(camera.name),
            let connected = manager.retrieveConnectedPeripherals(withServices: [Self.labService])
              .first(where: { $0.identifier == camera.id }) {
            trace("ble.selection.systemConnected")
            link(connected, manager)
            return
          }
          state = .refreshing
          enter(.rediscover)
          manager.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        } else {
          link(peer, manager)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        if self?.generation == attempt, self?.waiting != nil { self?.stop() }
      }
    }
  }

  private func link(_ peer: CBPeripheral, _ central: CBCentralManager) {
    central.stopScan()
    current = peer
    peer.delegate = self
    state = .linking
    enter(.link)
    central.connect(peer)
  }

  private func abort(_ failure: Failure, cause: Error? = nil) {
    guard waiting != nil else { return }
    trace("ble.\(step?.rawValue ?? "idle").failed \(failure)", error: cause)
    if manager?.isScanning == true { manager?.stopScan() }
    if let current {
      current.delegate = nil
      if manager?.state == .poweredOn { manager?.cancelPeripheralConnection(current) }
    }
    current = nil
    selected = nil
    state = .disconnected
    finish(.failure(failure))
  }

  private func finish(_ result: Result<Network, Error>) {
    timer?.cancel()
    timer = nil
    clientID = nil
    hasBoundGrant = nil
    fields.removeAll()
    bindingRequest = nil
    pairing = nil
    profile = nil
    expected = nil
    step = nil
    pendingSSID = nil
    nextRead = nil
    let continuation = waiting
    waiting = nil
    continuation?.resume(with: result)
  }
}

extension CameraBluetooth: @preconcurrency CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) { update(central) }

  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any], rssi RSSI: NSNumber
  ) {
    guard advertisementData[CBAdvertisementDataIsConnectable] as? Bool != false else { return }
    let name = CameraDiscovery.displayName(
      advertised: advertisementData[CBAdvertisementDataLocalNameKey] as? String,
      cached: peripheral.name)
    let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
    guard
      CameraDiscovery.matches(
        name: name, services: services.map(\.uuidString),
        manufacturer: advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data)
    else { return }
    if step == .rediscover, waiting != nil {
      // Never substitute a nearby camera with the same display name.
      if peripheral.identifier == selected?.id {
        if let name, CameraDiscovery.isS9(name),
          let index = cameras.firstIndex(where: { $0.id == peripheral.identifier }) {
          let fresh = Candidate(
            id: peripheral.identifier, name: String(name.prefix(48)),
            requiresExistingPin: selected?.requiresExistingPin == true)
          if fresh.requiresExistingPin, fresh.nameDigest != selected?.nameDigest {
            abort(.identityChanged)
            return
          }
          cameras[index] = fresh
          selected = fresh
        }
        link(peripheral, central)
      }
      return
    }
    record(peripheral, name: name, advertised: true)
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard peripheral === current, state == .linking, waiting != nil else { return }
    state = .reading
    enter(.services)
    trace("ble.connected s9Hint=\(CameraDiscovery.isS9(peripheral.name ?? ""))")
    // A known S9 cannot use the legacy profile. Keep full discovery for
    // unpaired cameras and never reuse a service from a previous link.
    let labOnly = automaticAttempt && hasSavedS9 && selected.map { CameraDiscovery.isS9($0.name) } == true
    peripheral.discoverServices(labOnly ? [Self.labService] : [Self.labService, Self.service])
  }

  func centralManager(
    _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral,
    error: Error?
  ) {
    if peripheral === current, step == .link { abort(.lost, cause: error) }
  }

  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral,
    error: Error?
  ) {
    guard peripheral === current else { return }
    if case .read(let field) = pairing?.command { trace("lab.interrupted.\(field)") }
    trace("ble.disconnected phase=\(step?.rawValue ?? "afterRead")", error: error)
    peripheral.delegate = nil
    current = nil
    selected = nil
    state = .disconnected
    let registering = pairing != nil && (step == .registration || step == .networkName)
    finish(.failure(registering ? Failure.registrationLost : Failure.lost))
  }
}

extension CameraBluetooth: @preconcurrency CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard peripheral === current, step == .services, waiting != nil else { return }
    if let error {
      abort(.readFailed, cause: error)
      return
    }
    let services = peripheral.services ?? []
    guard
      let chosen = CameraDiscovery.Profile.select(services: services.map { $0.uuid.uuidString }),
      let service = services.first(where: { $0.uuid == CBUUID(string: chosen.service) })
    else {
      trace("ble.service.missing")
      abort(.unsupported)
      return
    }
    if chosen != .lab, let selected, CameraDiscovery.isS9(selected.name) || selected.requiresExistingPin {
      abort(.identityChanged)
      return
    }
    profile = chosen
    trace(
      "ble.profile=\(chosen.rawValue) legacyPresent=\(services.contains { $0.uuid == Self.service })"
    )
    enter(.characteristics)
    let requested =
      chosen == .lab
      ? LabPairing.Field.allCases.map { CBUUID(string: $0.rawValue) }
      : [CBUUID(string: chosen.networkName), CBUUID(string: chosen.networkKey)]
    peripheral.discoverCharacteristics(requested, for: service)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService,
    error: Error?
  ) {
    guard peripheral === current, waiting != nil, step == .characteristics,
      let profile, service.uuid == CBUUID(string: profile.service)
    else { return }
    if let error {
      abort(.readFailed, cause: error)
      return
    }
    let fields = service.characteristics ?? []
    let name = fields.first { $0.uuid == CBUUID(string: profile.networkName) }
    let key = fields.first { $0.uuid == CBUUID(string: profile.networkKey) }
    trace(
      "ble.fields nameReadable=\(name?.properties.contains(.read) == true) keyReadable=\(key?.properties.contains(.read) == true)"
    )
    guard let name, let key, name.properties.contains(.read), key.properties.contains(.read)
    else {
      abort(.unsupported)
      return
    }
    if profile == .lab {
      guard let selected, let clientID, CameraDiscovery.isS9(selected.name),
        let known = cameras.first(where: { $0.id == selected.id }), CameraDiscovery.isS9(known.name)
      else {
        abort(.wrongCamera)
        return
      }
      for id in LabPairing.Field.allCases {
        if id == .model || id == .firmware {
          self.fields[id] = fields.first {
            $0.uuid == CBUUID(string: id.rawValue) && $0.properties.contains(.read)
          }
          continue
        }
        guard let item = fields.first(where: { $0.uuid == CBUUID(string: id.rawValue) }) else {
          trace("lab.missing.\(id)")
          abort(.unsupported)
          return
        }
        let options = item.properties
        switch id {
        case .identity, .compatibility, .displayName:
          guard options.contains(.write) else {
            trace("lab.noAck.\(id)")
            abort(.unsupported)
            return
          }
        case .hotspot:
          guard !options.intersection([.write, .writeWithoutResponse]).isEmpty else {
            abort(.unsupported)
            return
          }
        case .status, .result:
          guard !options.intersection([.notify, .indicate]).isEmpty else {
            trace("lab.noEvents.\(id)")
            abort(.unsupported)
            return
          }
        default:
          guard options.contains(.read) else {
            abort(.unsupported)
            return
          }
        }
        self.fields[id] = item
      }
      var expectedPin: Data?
      if UserDefaults.standard.object(forKey: "camera.identity") != nil {
        guard let pin = savedS9Pin else {
          abort(.identityChanged)
          return
        }
        expectedPin = pin
      }
      guard self.fields[.model] != nil else { abort(.wrongCamera); return }
      if selected.requiresExistingPin {
        guard expectedPin != nil, selected.nameDigest == UserDefaults.standard.data(forKey: "camera.nameDigest"),
          self.fields[.model] != nil else { abort(.identityChanged); return }
      }
      pairing = LabPairing(
        client: clientID, readable: Set(self.fields.keys), expectedFingerprint: expectedPin,
        requiresExistingPin: automaticAttempt || selected.requiresExistingPin)
      performLabCommand(peripheral)
      return
    }
    nextRead = key
    expected = name
    enter(.networkName)
    peripheral.readValue(for: name)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard peripheral === current, waiting != nil else { return }
    if pairing != nil {
      if characteristic === fields[.status] || characteristic === fields[.result] {
        guard error == nil, let first = characteristic.value?.first else {
          abort(.hotspot, cause: error)
          return
        }
        let field: LabPairing.Field = characteristic === fields[.status] ? .status : .result
        trace("lab.event.\(field) value=\(first)")
        do {
          try pairing?.notification(field, first: first)
          if pairing?.command == .ready { performLabCommand(peripheral) }
        } catch { abort(.hotspot) }
        return
      }
      guard case .read(let id) = pairing?.command, characteristic === fields[id] else { return }
      advanceLab(peripheral, id, data: characteristic.value, error: error)
      return
    }
    guard characteristic === expected else { return }
    if let error {
      let ns = error as NSError
      if ns.domain == CBATTErrorDomain, (0x80...0x9F).contains(ns.code) {
        abort(.rejected(ns.code), cause: error)
        return
      }
      abort(Self.requiresPairing(ns) ? .permission : .readFailed, cause: error)
      return
    }
    guard let value = characteristic.value else {
      trace("ble.read.empty")
      abort(.readFailed)
      return
    }
    if step == .networkName {
      guard let ssid = CameraDiscovery.ssid(value), let nextRead else {
        trace("ble.networkName.invalid")
        abort(.unsupported)
        return
      }
      pendingSSID = ssid
      expected = nextRead
      enter(.networkKey)
      peripheral.readValue(for: nextRead)
    } else if step == .networkKey, characteristic === nextRead, let ssid = pendingSSID {
      guard let password = CameraDiscovery.credential(value) else {
        trace("ble.networkKey.invalid")
        abort(.unsupported)
        return
      }
      state = .linked
      trace("ble.networkInfo.ready")
      finish(.success(Network(ssid: ssid, password: password)))
    }
  }
}

extension CameraBluetooth {
  /// The caller owns the global Gate until this sequence completes or is cancelled.
  private func performLabCommand(_ peer: CBPeripheral) {
    guard let pairing, waiting != nil, current === peer else { return }
    switch pairing.command {
    case .observe(let id):
      guard let item = fields[id] else {
        abort(.unsupported)
        return
      }
      enter(.notifications)
      trace("lab.observe.\(id)")
      if item.isNotifying { advanceLab(peer, id) } else { peer.setNotifyValue(true, for: item) }
    case .read(let id):
      guard let item = fields[id] else {
        abort(.unsupported)
        return
      }
      switch id {
      case .initial: enter(.handshake)
      case .model, .firmware:
        enter(.registration)
        trace("lab.verify.\(id)")
      case .ssid: enter(.networkName)
      case .password: enter(.networkKey)
      case .fingerprint: enter(.certificate)
      default:
        abort(.unsupported)
        return
      }
      peer.readValue(for: item)
    case .register(let id, let payload):
      guard [.identity, .compatibility, .displayName].contains(id), let item = fields[id],
        payload.count <= peer.maximumWriteValueLength(for: .withResponse)
      else {
        abort(.unsupported)
        return
      }
      enter(.registration)
      trace("lab.register.\(id)")
      peer.writeValue(payload, for: item, type: .withResponse)
    case .confirmReplacement:
      guard let selected, selected.id == peer.identifier else { abort(.identityChanged); return }
      timer?.cancel()
      let prompt = BindingRequest(name: selected.name)
      bindingRequest = prompt
      trace("lab.binding.confirmationRequired")
      timer = Task { [weak self] in
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
        guard let self, self.bindingRequest?.id == prompt.id else { return }
        self.abort(.identityChanged)
      }
    case .startHotspot:
      guard let item = fields[.hotspot] else {
        abort(.unsupported)
        return
      }
      enter(.startAP)
      if item.properties.contains(.writeWithoutResponse) {
        guard peer.canSendWriteWithoutResponse else { return }
        peer.writeValue(Data([1]), for: item, type: .withoutResponse)
        advanceLab(peer, .hotspot)
      } else {
        peer.writeValue(Data([1]), for: item, type: .withResponse)
      }
    case .wait:
      enter(.waitAP)
      if fields[.status]?.isNotifying != true {
        let attempt = generation
        Task { [weak self] in
          do { try await Task.sleep(for: .seconds(5)) } catch { return }
          guard let self, self.generation == attempt, self.step == .waitAP,
            let network = self.pairing?.pendingJoin else { return }
          self.trace("lab.hotspot.verifyByJoin")
          self.state = .linked
          self.finish(.success(Network(ssid: network.ssid, password: network.password, pin: network.fingerprint, firmware: network.firmware,
          change: network.change)))
        }
      }
    case .ready:
      guard let network = pairing.network else {
        abort(.hotspot)
        return
      }
      state = .linked
      trace("lab.hotspot.ready")
      finish(
        .success(Network(ssid: network.ssid, password: network.password, pin: network.fingerprint, firmware: network.firmware,
          change: network.change)))
    }
  }

  func respondToBinding(_ request: BindingRequest, accept: Bool) {
    guard bindingRequest?.id == request.id, let current, current.identifier == selected?.id,
      waiting != nil, pairing?.command == .confirmReplacement else { return }
    bindingRequest = nil
    guard accept else { abort(.identityChanged); return }
    do {
      try pairing?.confirmReplacement()
      trace("lab.binding.confirmed")
      performLabCommand(current)
    } catch { abort(.identityChanged) }
  }

  private static func requiresPairing(_ error: NSError) -> Bool {
    error.domain == CBATTErrorDomain && [
      CBATTError.insufficientAuthentication, .insufficientEncryption,
      .insufficientEncryptionKeySize, .insufficientAuthorization,
    ].contains { $0.rawValue == error.code }
  }

  private func advanceLab(
    _ peer: CBPeripheral, _ id: LabPairing.Field,
    data: Data? = nil, error: Error? = nil
  ) {
    guard peer === current, waiting != nil, pairing != nil else { return }
    if let error {
      let ns = error as NSError
      if ns.domain == CBATTErrorDomain, (0x80...0x9f).contains(ns.code) {
        abort(.rejected(ns.code), cause: error)
      } else if Self.requiresPairing(ns) {
        abort(.permission, cause: error)
      } else if step == .registration {
        abort(.registration, cause: error)
      } else if step == .startAP {
        abort(.hotspot, cause: error)
      } else {
        abort(.readFailed, cause: error)
      }
      return
    }
    do {
      try pairing?.acknowledge(id, data: data) { old, ssid, password in
        self.verifyRenewal(previous: old, ssid: ssid, password: password)
      }
      if id == .fingerprint, selected?.requiresExistingPin == true,
        pairing?.command == .startHotspot {
        trace("lab.rotatedPeer.verified")
      }
      if id == .displayName { trace("lab.registration.acknowledged") }
      if id == .model { trace("lab.model.verified") }
      if id == .firmware { trace("lab.firmware.read") }
      performLabCommand(peer)
    } catch Fault.changed {
      trace("lab.identity.mismatch field=\(id)")
      abort(.identityChanged)
    } catch {
      trace("lab.invalid.\(id)")
      abort(.readFailed)
    }
  }

  /// A changed leaf may only start the hotspot after an independent check
  /// against the last fully authorized connection and the live system grant.
  private func verifyRenewal(previous: Data, ssid: String, password: String) -> Bool {
    guard let clientID, let selected, let binding = try? CameraBinding.load(),
      binding.fingerprint == previous, selected.id == current?.identifier,
      seen[selected.id] != nil, cameras.count == 1, cameras.first?.id == selected.id,
      selected.nameDigest == UserDefaults.standard.data(forKey: "camera.nameDigest"),
      CameraDiscovery.isS9(selected.name), hasBoundGrant?(ssid) == true
    else {
      trace("lab.binding.renewalUnavailable")
      return false
    }
    let matches = CameraBinding.matches(binding, client: clientID, ssid: ssid, password: password)
    trace("lab.binding.continuity enrolled=\(binding.networkTag != nil) match=\(matches)")
    return matches
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard peripheral === current, case .observe(let id) = pairing?.command,
      characteristic === fields[id]
    else { return }
    // With no client configuration descriptor, some S9 firmware still sends
    // indications. Continue only for the two optional AP event subscriptions.
    if let ns = error as NSError?, ns.domain == CBATTErrorDomain,
      ns.code == CBATTError.attributeNotFound.rawValue {
      trace("lab.noDescriptor.\(id)", error: error)
      advanceLab(peripheral, id)
      return
    }
    guard characteristic.isNotifying else {
      abort(.unsupported, cause: error)
      return
    }
    advanceLab(peripheral, id, error: error)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard peripheral === current else { return }
    switch pairing?.command {
    case .register(let id, _) where characteristic === fields[id]:
      advanceLab(peripheral, id, error: error)
    case .startHotspot where characteristic === fields[.hotspot]:
      advanceLab(peripheral, .hotspot, error: error)
    default: break
    }
  }

  func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
    guard peripheral === current, pairing?.command == .startHotspot,
      fields[.hotspot]?.properties.contains(.writeWithoutResponse) == true
    else { return }
    performLabCommand(peripheral)
  }
}
