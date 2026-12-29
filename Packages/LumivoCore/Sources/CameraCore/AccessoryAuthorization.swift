import Foundation

/// The S9 may rotate its BLE address. Authorization follows the exact hotspot
/// together with the camera's verified Lab identity, never a name or a prefix.
public enum AccessoryAuthorization {
  public enum Action: Equatable, Sendable { case join, checkSavedRoute, migrate, request, select, reject }

  /// The saved configuration can identify an existing route, but cannot
  /// authorize a picker or another call to apply(). Consent is per attempt.
  public struct SavedHotspot: Sendable {
    let configuredSSID: String?
    let credentialMatches: Bool
    fileprivate private(set) var setupRequested = false

    public init(configuredSSID: String?, credentialMatches: Bool) {
      self.configuredSSID = configuredSSID
      self.credentialMatches = credentialMatches
    }

    public func requestingSetup(configuredSSID: String?) -> Self {
      var current = Self(configuredSSID: configuredSSID, credentialMatches: credentialMatches)
      current.setupRequested = true
      return current
    }
  }

  /// A hint for the next manual selection in this process. It is never a
  /// binding, an automatic reconnect target, or proof of Wi-Fi ownership.
  public struct IncompleteSetup: Sendable {
    public let peer: UUID
    private let fingerprint: Data
    public var choseWiFi = false

    public init(peer: UUID, fingerprint: Data) {
      self.peer = peer
      self.fingerprint = fingerprint
    }

    public func canRetryWiFi(peer: UUID, fingerprint: Data, automatic: Bool) -> Bool {
      !automatic && choseWiFi && self.peer == peer
        && fingerprint.count == 32 && self.fingerprint == fingerprint
    }
  }

  public enum PickerFailure: Equatable, Sendable {
    case connection, cancelled, restricted, setup

    /// Codes from ASErrorDomain only. iOS can report a connection failure
    /// followed by cancellation when the user closes the failed system sheet.
    public static func recording(_ code: Int?, after first: Self?) -> Self {
      if code == 750 || first == .restricted { return .restricted }
      if let first, first != .setup { return first }
      switch code {
      case 150, 200: return .connection
      case 700: return .cancelled
      default: return .setup
      }
    }

    public func canOfferWiFi(automatic: Bool, dismissed: Bool, matchingGrants: Int) -> Bool {
      self == .connection && !automatic && dismissed && matchingGrants == 0
    }
  }

  /// The system can keep its error sheet onscreen long after setup failed.
  /// Let the user dismiss it, then give the live grant list time to settle.
  public struct PickerAttempt: Sendable {
    public enum Decision: Equatable, Sendable {
      case wait, authorized, offerWiFi, cancelled, restricted, mismatch, setupFailed, expired
    }

    private var deadline: ContinuousClock.Instant
    private var startedPairing = false
    private var closedAt: ContinuousClock.Instant?
    private var failure: PickerFailure?
    public private(set) var shown = false
    public var presenting: Bool { closedAt == nil }

    public init(startedAt: ContinuousClock.Instant = .now) {
      deadline = startedAt.advanced(by: .seconds(90))
    }

    public mutating func didPresent() {
      if presenting { shown = true }
    }

    // Each stage gets at most one extension. Repeated events can't keep a
    // stale handshake alive or revive a request after its deadline.
    public mutating func pairingStarted(at now: ContinuousClock.Instant = .now) {
      guard shown, presenting, !startedPairing, failure == nil, now < deadline else { return }
      startedPairing = true
      deadline = max(deadline, now.advanced(by: .seconds(60)))
    }

    public mutating func recordFailure(_ code: Int?, at now: ContinuousClock.Instant = .now) {
      let previous = failure
      failure = .recording(code, after: previous)
      if shown, presenting, now < deadline, failure == .connection, previous != .connection {
        deadline = max(deadline, now.advanced(by: .seconds(60)))
      }
    }

    public mutating func close(at now: ContinuousClock.Instant = .now) {
      guard presenting else { return }
      closedAt = now
      if now < deadline {
        // Include the two-second grace period even on a last-moment dismissal.
        deadline = max(deadline, now.advanced(by: .seconds(3)))
      }
    }

    public func decision(automatic: Bool, matchingGrants: Int, at now: ContinuousClock.Instant = .now) -> Decision {
      guard now < deadline else { return .expired }
      guard let closedAt else { return .wait }
      if failure == .restricted { return .restricted }
      if failure == .cancelled { return .cancelled }
      if matchingGrants > 1 { return .mismatch }
      // A late grant after failure requires a fresh, explicit selection.
      if matchingGrants == 1 { return failure == nil ? .authorized : .setupFailed }
      guard closedAt.duration(to: now) >= .seconds(2) else { return .wait }
      guard let failure else { return .cancelled }
      return failure.canOfferWiFi(automatic: automatic, dismissed: shown, matchingGrants: matchingGrants)
        ? .offerWiFi : .setupFailed
    }
  }

  private static func validNetwork(_ ssid: String) -> Bool {
    CameraDiscovery.isS9(ssid)
      && CameraDiscovery.ssid(Data(ssid.utf8))?.utf8.elementsEqual(ssid.utf8) == true
  }

  /// After LabBinding.propose, only an explicit choice can start a new
  /// configuration. Reconnect requires a previously verified, app-owned one.
  public static func systemWiFi(
    automatic: Bool, confirmed: Bool, remember: Bool, configuredSSID: String?,
    offeredSSID: String, credentialMatches: Bool
  ) -> CameraReconnect.Hotspot? {
    guard validNetwork(offeredSSID) else { return nil }
    if remember, credentialMatches,
      configuredSSID?.utf8.elementsEqual(offeredSSID.utf8) == true { return .verified }
    guard !automatic, confirmed else { return nil }
    return remember ? .provisional : .temporary
  }

  public static func action(
    offeredSSID: String, authorizedSSIDs: [String], knownNetwork: Bool,
    fingerprint: Data?, previous: Data?, change: LabBinding.Change,
    automatic: Bool, migrationSSID: String?, savedHotspot: SavedHotspot? = nil
  ) -> Action {
    guard let fingerprint, fingerprint.count == 32, validNetwork(offeredSSID)
    else { return .reject }
    if let previous {
      guard previous.count == 32 else { return .reject }
      switch change {
      case .none: guard previous == fingerprint else { return .reject }
      case .userConfirmed(let old):
        guard !automatic, old == previous, fingerprint != previous else { return .reject }
      case .verifiedRenewal(let old):
        guard knownNetwork, old == previous, fingerprint != previous else { return .reject }
      }
    } else if automatic || change != .none { return .reject }

    let matches = authorizedSSIDs.filter { $0.utf8.elementsEqual(offeredSSID.utf8) }
    guard matches.count <= 1 else { return .reject }
    if let savedHotspot {
      guard automatic, knownNetwork, previous != nil, savedHotspot.credentialMatches else {
        return .reject
      }
      // Migration can move the configuration out of the application's Wi-Fi
      // list. On restart, an exact live grant takes precedence over that list.
      if matches.count == 1 { return .join }
      guard savedHotspot.configuredSSID?.utf8.elementsEqual(offeredSSID.utf8) == true
      else { return .select }
      // Migration can resolve to a shared record with a disconnected BLE
      // peripheral. Use exact Wi-Fi discovery only after an explicit tap.
      return savedHotspot.setupRequested ? .request : .checkSavedRoute
    }
    if automatic && !knownNetwork { return .select }
    if matches.count == 1 { return .join }
    if case .verifiedRenewal = change { return .reject }
    // Explicit selection is required for new authorizations, including after revocation.
    guard !automatic else { return .select }
    if knownNetwork, previous == fingerprint,
      migrationSSID?.utf8.elementsEqual(offeredSSID.utf8) == true { return .migrate }
    return .request
  }
}
