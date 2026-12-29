import AccessorySetupKit
import CameraCore
import Foundation
import Observation
import UIKit

/// The S9 can advertise under a new Core Bluetooth identifier. Use a Wi-Fi
/// accessory grant and require an independent, verified Lab handshake every time.
@MainActor @Observable final class CameraAccessory {
  enum Failure: Error {
    case unavailable, cancelled, restricted, mismatch, setup, expired, needsSelection, connectionFailed
  }

  private(set) var ready = false
  private var picker: AccessoryAuthorization.PickerAttempt?
  var presenting: Bool { picker?.presenting == true }
  private(set) var migrating = false
  private(set) var hasAuthorization = false
  private(set) var problem: Failure?
  @ObservationIgnored private let session = ASAccessorySession()
  @ObservationIgnored private var activated = false
  @ObservationIgnored private var migrationSSID: String?
  @ObservationIgnored private var pendingID: UUID?
  @ObservationIgnored var onChange: (() -> Void)?
  @ObservationIgnored var onRevoked: (() -> Void)?
  @ObservationIgnored var trace: (String) -> Void = { _ in }

  var enabled: Bool {
    #if targetEnvironment(simulator)
      return false
    #else
      return true
    #endif
  }

  func activate(knownSSID: String?) {
    guard enabled, !activated else { return }
    activated = true
    migrationSSID = knownSSID
    trace("ask.activate")
    session.activate(on: .main) { [weak self] event in
      MainActor.assumeIsolated { self?.receive(event) }
    }
  }

  private var authorized: [ASAccessory] {
    session.accessories.filter { $0.state == .authorized && $0.ssid != nil }
  }

  private func matches(_ ssid: String) -> [ASAccessory] {
    authorized.filter { $0.ssid?.utf8.elementsEqual(ssid.utf8) == true }
  }

  func hasBoundGrant(for ssid: String) -> Bool {
    CameraNetwork.isBoundAccessory(ssid) && hasGrant(for: ssid)
  }

  func hasGrant(for ssid: String) -> Bool {
    ready && matches(ssid).count == 1
  }

  // A process can end between iOS completing a migration and camera login.
  // Consult only this app's live grant for its own verified hotspot.
  var hasMigratedSystemGrant: Bool {
    ready && authorized.compactMap(\.ssid).filter(CameraNetwork.isSavedSystemNetwork).count == 1
  }

  private func refresh() {
    hasAuthorization = authorized.filter { CameraNetwork.isBoundAccessory($0.ssid) }.count == 1
  }

  func didVerify(_ ssid: String) {
    CameraNetwork.recordBoundAccessory(ssid)
    migrationSSID = nil
    refresh()
  }

  private func recordPickerFailure(_ code: Int?) {
    guard pendingID != nil else { return }
    picker?.recordFailure(code)
  }

  private func receive(_ event: ASAccessoryEvent) {
    if let error = event.error { trace("ask.event.error code=\((error as NSError).code)") }
    switch event.eventType {
    case .activated:
      ready = true
      refresh()
      trace("ask.ready wifiCount=\(authorized.count) known=\(hasAuthorization)")
      onChange?()
    case .invalidated:
      ready = false
      hasAuthorization = false
      problem = .unavailable
      picker?.close()
      trace("ask.invalidated")
      onChange?()
    case .pickerDidPresent:
      picker?.didPresent()
      trace("ask.picker.presented")
    case .pickerSetupPairing:
      picker?.pairingStarted()
      trace("ask.picker.pairing")
    case .pickerDidDismiss:
      if let error = event.error { recordPickerFailure((error as? ASError)?.code.rawValue) }
      trace("ask.picker.dismissed")
      picker?.close()
      refresh()
    case .pickerSetupFailed:
      recordPickerFailure((event.error as? ASError)?.code.rawValue)
      trace("ask.picker.setupFailed")
    case .migrationComplete:
      refresh()
      trace("ask.migration.complete count=\(authorized.count)")
      // Migration can complete without a presentation or dismissal event.
      if picker?.shown == false { picker?.close() }
    case .accessoryAdded, .accessoryChanged, .accessoryRemoved:
      refresh()
      let removed = event.eventType == .accessoryRemoved
      trace("ask.changed wifiCount=\(authorized.count) known=\(hasAuthorization) removed=\(removed)")
      if removed, CameraNetwork.isBoundAccessory(event.accessory?.ssid) {
        migrationSSID = nil
        onRevoked?()
      }
    default: break
    }
  }

  func forget() async throws {
    guard ready else { throw Failure.unavailable }
    let bound = authorized.filter { CameraNetwork.isBoundAccessory($0.ssid) }
    guard bound.count <= 1 else { throw Failure.mismatch }
    if let device = bound.first { try await session.removeAccessory(device) }
    migrationSSID = nil
    hasAuthorization = false
  }

  /// A nil result only permits passive route verification for a saved network.
  func authorizedAccessory(
    network: CameraBluetooth.Network, previous: Data?, automatic: Bool,
    savedHotspot: AccessoryAuthorization.SavedHotspot? = nil
  ) async throws -> ASAccessory? {
    try Task.checkCancellation()
    guard ready else { throw Failure.unavailable }
    let ssid = network.ssid
    // Never repeat a stalled migration when recovering a Wi-Fi fallback.
    // Older installations without a fallback still support manual migration.
    let retrySSID = CameraNetwork.usesSystemWiFi ? nil : migrationSSID
    let action = AccessoryAuthorization.action(
      offeredSSID: ssid, authorizedSSIDs: authorized.compactMap(\.ssid),
      knownNetwork: savedHotspot == nil ? CameraNetwork.isBoundAccessory(ssid) : CameraNetwork.isSavedSystemNetwork(ssid),
      fingerprint: network.pin,
      previous: previous, change: network.change,
      automatic: automatic, migrationSSID: retrySSID, savedHotspot: savedHotspot)
    switch action {
    case .reject: throw Failure.mismatch
    case .select:
      trace("ask.selectionRequired")
      throw Failure.needsSelection
    case .join:
      if savedHotspot != nil { trace("ask.saved.existingGrant") }
    case .checkSavedRoute:
      trace("ask.saved.noGrant")
      return nil
    case .request, .migrate:
      // The policy issues .request during reconnect only after choosing
      // accessory setup on the current, revalidated Wi-Fi offer.
      try await request(ssid: ssid, migrate: action == .migrate)
    }
    try Task.checkCancellation()
    let found = matches(ssid)
    guard ready, found.count == 1, let device = found.first else { throw Failure.mismatch }
    trace("ask.authorization.verified")
    return device
  }

  // Showing the picker and receiving its final authorization are separate
  // events. Keep the watchdog running even if the completion is delayed.
  private func present(_ item: ASPickerDisplayItem, id: UUID) {
    session.showPicker(for: [item]) { [weak self] error in
      guard let code = (error as NSError?)?.code else { return }
      let setupCode = (error as? ASError)?.code.rawValue
      Task { @MainActor in
        guard let self, self.pendingID == id else { return }
        self.trace("ask.picker.error code=\(code)")
        self.recordPickerFailure(setupCode)
        if self.picker?.shown == false { self.picker?.close() }
      }
    }
  }

  private func request(ssid: String, migrate: Bool) async throws {
    guard !presenting, pendingID == nil else { throw Failure.setup }
    let descriptor = ASDiscoveryDescriptor()
    descriptor.ssid = ssid
    let image = UIImage(named: "S9Product")?.withRenderingMode(.alwaysOriginal)
      ?? UIImage(systemName: "camera.fill") ?? UIImage()
    let item: ASPickerDisplayItem
    if migrate {
      // Pass only the exact SSID. The S9 rotates its BLE identity, and a
      // shared system accessory can still contain an obsolete peripheral.
      let old = ASMigrationDisplayItem(name: "LUMIX DC-S9", productImage: image, descriptor: descriptor)
      old.hotspotSSID = ssid
      item = old
      migrationSSID = nil
    } else {
      item = ASPickerDisplayItem(name: "LUMIX DC-S9", productImage: image, descriptor: descriptor)
    }

    trace(migrate ? "ask.migration.request" : "ask.picker.request")
    let id = UUID()
    pendingID = id
    migrating = migrate
    picker = .init()
    defer { pendingID = nil; migrating = false }
    present(item, id: id)
    while let picker {
      try Task.checkCancellation()
      guard ready else { throw Failure.unavailable }
      let count = picker.presenting ? 0 : matches(ssid).count
      switch picker.decision(automatic: false, matchingGrants: count) {
      case .wait: try await Task.sleep(for: .milliseconds(150))
      case .authorized: return
      case .offerWiFi:
        trace("ask.picker.connectionFailed")
        throw Failure.connectionFailed
      case .cancelled: throw Failure.cancelled
      case .restricted: throw Failure.restricted
      case .mismatch: throw Failure.mismatch
      case .setupFailed: throw Failure.setup
      case .expired: throw Failure.expired
      }
    }
    throw Failure.unavailable
  }
}
