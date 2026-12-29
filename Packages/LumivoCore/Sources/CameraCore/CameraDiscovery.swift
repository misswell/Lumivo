import Foundation

public enum CameraDiscovery {
  public static let cameraServiceUUID = "054ac620-3214-11e6-ac0d-0002a5d5c51b"

  // The advertised service can coexist with the newer Lab GATT service on one peripheral.
  public enum Profile: String, Sendable {
    case lab, legacy
    public static let labService = "1fe71b85-8344-4e6a-bf1a-ac7acdb3f8af"

    public static func select(services: [String]) -> Self? {
      let available = Set(services.map { $0.lowercased() })
      if available.contains(labService) { return .lab }
      if available.contains(CameraDiscovery.cameraServiceUUID) { return .legacy }
      return nil
    }

    public var service: String {
      self == .lab ? Self.labService : CameraDiscovery.cameraServiceUUID
    }
    public var networkName: String {
      self == .lab ? "657edba2-5bc8-42dd-974f-21871d7dbcd1" : "e206a5c0-3214-11e6-afe4-0002a5d5c51b"
    }
    public var networkKey: String {
      self == .lab ? "42d509f7-f122-4816-92d1-5e402d9453cb" : "c97cf1a5-3c03-4290-8c1b-9e74b9500f54"
    }
  }

  public static func displayName(advertised: String?, cached: String?) -> String? {
    let names = [advertised, cached].compactMap {
      $0?.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
    }.filter {
      !$0.isEmpty && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    return names.first(where: isS9) ?? names.first(where: isCameraName) ?? names.first
  }

  /// A model hint is never a substitute for the selected peripheral or the Wi-Fi identity pin.
  public static func isS9(_ name: String) -> Bool {
    var model = name.lowercased()
    if model.hasPrefix("lumix ") || model.hasPrefix("lumix-") {
      model.removeFirst(6)
    }
    return (model.hasPrefix("s9-") || model.hasPrefix("dc-s9")) && isCameraName(model)
  }

  public static func needsRefresh(connected: Bool, lastSeenAge: Duration?) -> Bool {
    guard !connected else { return false }
    guard let lastSeenAge else { return true }
    return lastSeenAge < .zero || lastSeenAge > .seconds(2)
  }

  public enum Step: String, Sendable, CaseIterable {
    case rediscover, link, services, characteristics, networkName, networkKey
    case notifications, handshake, registration, certificate, startAP, waitAP

    public var deadline: Duration {
      switch self {
      case .rediscover: .seconds(12)
      case .link: .seconds(20)
      case .services, .characteristics: .seconds(10)
      case .networkName, .networkKey, .registration: .seconds(60)
      case .notifications, .handshake, .certificate, .startAP: .seconds(12)
      case .waitAP: .seconds(25)
      }
    }
  }

  public static func matches(name: String?, services: [String], manufacturer: Data?) -> Bool {
    _ = manufacturer
    if Profile.select(services: services) != nil {
      return true
    }
    guard let name else { return false }
    return isCameraName(name)
  }

  public static func ssid(_ data: Data) -> String? {
    guard (1...32).contains(data.count) else { return nil }
    let payload: Data
    if let paddingStart = data.firstIndex(of: 0) {
      guard data[paddingStart...].allSatisfy({ $0 == 0 }) else { return nil }
      payload = Data(data[..<paddingStart])
    } else {
      payload = data
    }
    guard (1...32).contains(payload.count),
      let name = String(data: payload, encoding: .utf8),
      isCameraName(name)
    else { return nil }
    return name
  }

  public static func credential(_ data: Data) -> String? {
    guard !data.isEmpty else { return nil }
    if data.allSatisfy({ $0 == 0 }) {
      return data.count == 32 || data.count == 64 ? "" : nil
    }
    guard data.count <= 64 else { return nil }
    let payload: Data
    if let paddingStart = data.firstIndex(of: 0) {
      guard data[paddingStart...].allSatisfy({ $0 == 0 }) else { return nil }
      payload = Data(data[..<paddingStart])
    } else {
      payload = data
    }
    guard (8...63).contains(payload.count) else { return nil }
    let printableASCII = UInt8(0x20)...UInt8(0x7E)
    guard payload.allSatisfy({ printableASCII.contains($0) }) else { return nil }
    return String(decoding: payload, as: UTF8.self)
  }

  /// An exact saved, device-specific name can select a candidate for the Lab handshake.
  /// Hotspot activation still requires an independent verified Lab binding.
  public static func mayCheckRotatedPeer(
    name: String, sameAdvertisedName: Bool, verifiedLabBinding: Bool, candidateCount: Int,
    manualDisconnect: Bool, attempted: Bool
  ) -> Bool {
    var model = name.lowercased()
    if model.hasPrefix("lumix ") || model.hasPrefix("lumix-") { model.removeFirst(6) }
    guard model != "dc-s9", isS9(name), verifiedLabBinding, sameAdvertisedName else { return false }
    return candidateCount == 1 && !manualDisconnect && !attempted
  }

  public static func mayReconnect(
    candidate: UUID, saved: UUID?, hasVerifiedCamera: Bool, manualDisconnect: Bool
  ) -> Bool {
    guard hasVerifiedCamera, !manualDisconnect, let saved else { return false }
    return candidate == saved
  }

  private static func isCameraName(_ name: String) -> Bool {
    let normalized = name.lowercased()
    for prefix in ["s9-", "s5-"] {
      if normalized.hasPrefix(prefix), hasUsableSuffix(normalized.dropFirst(prefix.count)) {
        return true
      }
    }
    for prefix in ["dc-s9", "dc-s5", "lumix"] {
      if normalized == prefix { return true }
      guard normalized.hasPrefix(prefix) else { continue }
      let boundaryIndex = normalized.index(normalized.startIndex, offsetBy: prefix.count)
      guard "-_ ".contains(normalized[boundaryIndex]) else { continue }
      if hasUsableSuffix(normalized[normalized.index(after: boundaryIndex)...]) {
        return true
      }
    }
    return false
  }

  private static func hasUsableSuffix(_ suffix: Substring) -> Bool {
    guard let first = suffix.unicodeScalars.first, let last = suffix.unicodeScalars.last,
      first.value > 0x20, first.value != 0x7F,
      last.value > 0x20, last.value != 0x7F
    else { return false }
    return suffix.unicodeScalars.allSatisfy {
      $0.value != 0x7F && !CharacterSet.controlCharacters.contains($0)
    }
  }
}

/// Controls recovery for previously verified cameras. Discovery is passive. A link
/// retry is bounded and never a reason to replay a rejected authorization.
public enum CameraReconnect {
  /// Only a previously verified device may use the shorter waits. A slow
  /// association and a slow gallery are independent camera states.
  public struct Timing: Equatable, Sendable {
    public let fastJoin: Bool
    public let fastGallery: Bool
    public let canRecoverRoute: Bool

    public init(automatic: Bool, alreadyRetried: Bool, credentialMatches: Bool, sameLeaf: Bool,
                boundGrant: Bool, remember: Bool, slowJoin: Bool, slowGallery: Bool,
                verifiedAccessoryRenewal: Bool = false) {
      // A validated renewal may save idle time, never expand permission to retry.
      let trusted = automatic && !alreadyRetried && credentialMatches && boundGrant
      let quick = trusted && (sameLeaf || (verifiedAccessoryRenewal && remember))
      fastJoin = quick && !slowJoin
      fastGallery = quick && !slowGallery
      canRecoverRoute = trusted && sameLeaf && remember
    }

    public static func joinDelay(fast: Bool) -> Duration {
      fast ? .milliseconds(100) : .seconds(2)
    }

    public static func routeDelay(fast: Bool, matchingSSID: Bool, cameraGateway: Bool) -> Duration {
      fast && matchingSSID && cameraGateway ? .milliseconds(80) : .milliseconds(250)
    }

    public static func galleryDelay(fast: Bool) -> Duration {
      fast ? .milliseconds(250) : .seconds(3)
    }
  }

  /// Discovery and network retention are independent preferences. A manual
  /// disconnect lasts for this app session until an explicit search.
  public enum Discovery: Equatable, Sendable {
    case paused, listOnly, reconnect
  }

  public static func discovery(
    autoReconnect: Bool?, hasBinding: Bool, needsSelection: Bool,
    userStopped: Bool, active: Bool
  ) -> Discovery {
    guard active, !userStopped else { return .paused }
    guard hasBinding, autoReconnect ?? true, !needsSelection else { return .listOnly }
    return .reconnect
  }

  public enum Failure: Sendable {
    case transport, routeTimeout, identity, userCancelled, authorization
  }
  public enum Action: Sendable, Equatable {
    case stop, manualSelection, retry
  }

  public static func action(
    _ failure: Failure, verified: Bool, active: Bool, alreadyRetried: Bool,
    mayReuseHotspot: Bool
  ) -> Action {
    guard verified, active else { return .stop }
    switch failure {
    case .identity: return .manualSelection
    case .transport: return alreadyRetried ? .stop : .retry
    case .routeTimeout: return mayReuseHotspot && !alreadyRetried ? .retry : .stop
    case .userCancelled, .authorization: return .stop
    }
  }

  public static func waitForWake(
    verified: Bool, attempted: Bool, manuallyStopped: Bool, candidateCount: Int
  ) -> Bool {
    verified && !attempted && !manuallyStopped && candidateCount == 0
  }

  public enum Hotspot: Sendable, Equatable {
    case temporary, provisional, verified
  }

  public static func rememberHotspot(preference: Bool?) -> Bool { preference ?? true }

  // A new association may be requested once at first pairing. It is not a
  // binding until pinned HTTPS and camera authorization have both succeeded.
  public static func hotspot(
    preference: Bool?, previous: Data?, offered: Data?, firstSelection: Bool, confirmedReplacement: Data?
  ) -> Hotspot {
    guard rememberHotspot(preference: preference), let offered, offered.count == 32 else { return .temporary }
    guard let previous else {
      return firstSelection && confirmedReplacement == nil ? .provisional : .temporary
    }
    guard previous.count == 32 else { return .temporary }
    if previous == offered && confirmedReplacement == nil { return .verified }
    return previous != offered && confirmedReplacement == previous ? .provisional : .temporary
  }
}
