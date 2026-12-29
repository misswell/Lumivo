import AccessorySetupKit
import CameraCore
import CryptoKit
import Darwin
import Dispatch
import Foundation
import Network
import NetworkExtension

private struct CameraNetworkIPv4: Sendable {
  let address: UInt32
  let netmask: UInt32
}

@MainActor
enum CameraNetwork {
  enum Failure: Error, Equatable, Sendable {
    case invalidCredentials
    case cancelled
    case timeout
    case wrongNetwork
    case joinFailed
  }

  private static let rememberedKey = "camera.savedHotspotDigests"
  private static let pendingKey = "camera.pendingHotspotDigest"

  private static func configuredNetworks() async -> [String] {
    await withCheckedContinuation { continuation in
      NEHotspotConfigurationManager.shared.getConfiguredSSIDs { continuation.resume(returning: $0) }
    }
  }

  private static func digest(_ ssid: String) -> Data {
    Data(SHA256.hash(data: Data(ssid.utf8)))
  }

  static func isRemembered(_ ssid: String?) -> Bool {
    guard let ssid else { return false }
    return (UserDefaults.standard.array(forKey: rememberedKey) as? [Data])?.contains(digest(ssid)) == true
  }

  static var hasRememberedNetworks: Bool {
    (UserDefaults.standard.array(forKey: rememberedKey) as? [Data])?.isEmpty == false
  }

  private static let accessoryKey = "camera.accessoryNetworkDigest"
  private static let systemKey = "camera.systemWiFiDigest"
  private static let migrationKey = "camera.hotspotMigrationAttempt.v1"

  static var usesSystemWiFi: Bool {
    UserDefaults.standard.data(forKey: systemKey)?.count == 32
  }

  /// A remembered preference alone is not permission to re-create a network
  /// the user removed in Settings. Check this app's live iOS configurations.
  static func configuredSystemSSID() async -> String? {
    guard let saved = UserDefaults.standard.data(forKey: systemKey), saved.count == 32 else { return nil }
    return await configuredNetworks().first { isRemembered($0) && digest($0) == saved }
  }

  static func recordSystemChoice(_ ssid: String) {
    UserDefaults.standard.set(digest(ssid), forKey: systemKey)
  }

  static func isSavedSystemNetwork(_ ssid: String) -> Bool {
    isRemembered(ssid) && UserDefaults.standard.data(forKey: systemKey) == digest(ssid)
  }

  static func isBoundAccessory(_ ssid: String?) -> Bool {
    guard let ssid else { return false }
    let prefs = UserDefaults.standard
    if let saved = prefs.data(forKey: accessoryKey) { return saved == digest(ssid) }
    if usesSystemWiFi { return isSavedSystemNetwork(ssid) }
    // Upgrade only from an unambiguous, previously verified app configuration.
    let legacy = prefs.array(forKey: rememberedKey) as? [Data]
    return legacy?.count == 1 && legacy?.first == digest(ssid)
  }

  static func recordBoundAccessory(_ ssid: String) {
    UserDefaults.standard.set(digest(ssid), forKey: accessoryKey)
    UserDefaults.standard.removeObject(forKey: systemKey)
    UserDefaults.standard.removeObject(forKey: migrationKey)
  }

  static func clearBoundAccessory() {
    UserDefaults.standard.removeObject(forKey: accessoryKey)
    UserDefaults.standard.removeObject(forKey: systemKey)
    UserDefaults.standard.removeObject(forKey: migrationKey)
  }

  static func confirmNetwork(_ ssid: String) {
    let prefs = UserDefaults.standard
    var saved = prefs.array(forKey: rememberedKey) as? [Data] ?? []
    if !saved.contains(digest(ssid)) {
      saved.append(digest(ssid))
      prefs.set(saved, forKey: rememberedKey)
    }
    prefs.removeObject(forKey: pendingKey)
  }

  // If first pairing fails or the process exits before authorization, roll back
  // only a newly requested app configuration. Never remove a pre-existing one.
  static func discardPendingNetwork() async {
    let prefs = UserDefaults.standard
    guard let pending = prefs.data(forKey: pendingKey) else { return }
    let configured = await configuredNetworks()
    guard prefs.data(forKey: pendingKey) == pending else { return }
    for ssid in configured where digest(ssid) == pending && !isRemembered(ssid) {
      NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
    }
    prefs.removeObject(forKey: pendingKey)
  }

  // A disconnect leaves saved configurations intact.
  static func forgetRememberedNetworks() {
    let prefs = UserDefaults.standard
    guard let saved = prefs.array(forKey: rememberedKey) as? [Data], !saved.isEmpty else { return }
    prefs.removeObject(forKey: rememberedKey)
    Task {
      for ssid in await configuredNetworks() where saved.contains(digest(ssid)) {
        if (prefs.array(forKey: rememberedKey) as? [Data])?.contains(digest(ssid)) == true { continue }
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: ssid)
      }
    }
  }

  static func migrationNetwork() async -> String? {
    let owned = await configuredNetworks().filter { isRemembered($0) && CameraDiscovery.isS9($0) }
    return owned.count == 1 ? owned.first : nil
  }

  /// An accessory join is always temporary. A successful return still needs
  /// Wi-Fi route validation followed by the pinned HTTPS camera handshake.
  static func joinAccessory(
    _ device: ASAccessory, network: CameraBluetooth.Network, allowJoin: Bool, fastReconnect: Bool,
    canRecover: @escaping @MainActor @Sendable () -> Bool,
    trace: @escaping @MainActor @Sendable (String) -> Void
  ) async throws -> String {
    try Task.checkCancellation()
    guard device.state == .authorized, let ssid = device.ssid,
      ssid.utf8.elementsEqual(network.ssid.utf8), !network.password.isEmpty else {
      throw CameraAccessory.Failure.mismatch
    }
    func joinOnce() async throws {
      try Task.checkCancellation()
      guard device.state == .authorized, device.ssid?.utf8.elementsEqual(ssid.utf8) == true
      else { throw CameraAccessory.Failure.unavailable }
      trace("ask.wifi.join.begin")
      do {
        try await NEHotspotConfigurationManager.shared.joinAccessoryHotspot(device, passphrase: network.password)
        trace("ask.wifi.join.returned")
      } catch let error as NSError {
        try Task.checkCancellation()
        guard error.domain == NEHotspotConfigurationErrorDomain,
          error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue else {
          trace("ask.wifi.join.error code=\(error.code)")
          throw mapConfigurationError(error)
        }
        trace("ask.wifi.associated")
      }
    }

    var requested = false
    if await currentSSID()?.utf8.elementsEqual(ssid.utf8) == true {
      trace("ask.wifi.reuse")
    } else if allowJoin {
      // iOS may finish auto-joining while the camera starts advertising its AP.
      try await Task.sleep(for: CameraReconnect.Timing.joinDelay(fast: fastReconnect))
      if await currentSSID()?.utf8.elementsEqual(ssid.utf8) == true {
        trace("ask.wifi.autoJoined")
      } else {
        try await joinOnce()
        requested = true
      }
    }
    try Task.checkCancellation()
    guard canRecover() else {
      return try await verifiedEndpoint(ssid: ssid, fastReconnect: fastReconnect, trace: trace)
    }
    do {
      return try await verifiedEndpoint(ssid: ssid, timeout: .seconds(8), fastReconnect: fastReconnect, trace: trace)
    } catch Failure.timeout {
      // Rebuild the path monitor within the original 25 s route budget. If
      // auto-join dropped the hotspot, use our one unspent association request.
      // A submitted request, rejection or cancellation is never replayed.
      try Task.checkCancellation()
      guard canRecover() else { throw Failure.timeout }
      trace("wifi.route.refresh requested=\(requested)")
      if !requested, allowJoin, let current = await currentSSID(),
        !current.utf8.elementsEqual(ssid.utf8), canRecover() {
        try await joinOnce()
      }
      return try await verifiedEndpoint(ssid: ssid, timeout: .seconds(17), trace: trace)
    }
  }

  static func hasRoute(ssid: String, host: String) async -> Bool {
    if let current = await currentSSID(), !current.utf8.elementsEqual(ssid.utf8) { return false }
    guard let address = IPv4Address(host).flatMap({ ipv4Value($0) }) else { return false }
    return wifiIPv4Addresses().contains { sameSubnet($0, candidate: address) }
  }

  /// Observe the Wi-Fi interface even if cellular remains the default path.
  /// A path event only schedules local route checks, never a camera request.
  static func routeChanges() -> AsyncStream<Void> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
      let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
      continuation.onTermination = { @Sendable _ in monitor.cancel() }
      monitor.pathUpdateHandler = { _ in continuation.yield(()) }
      monitor.start(queue: DispatchQueue(label: "Lumivo.CameraNetwork.session"))
    }
  }

  /// Wait only for an existing, app-owned route. This never applies a
  /// configuration or interprets a slow DHCP lease as a failed association.
  static func waitForSavedRoute(
    _ ssid: String, trace: @escaping @MainActor @Sendable (String) -> Void
  ) async throws -> String? {
    try Task.checkCancellation()
    trace("wifi.autoJoin.wait")
    do {
      let endpoint = try await verifiedEndpoint(ssid: ssid, timeout: .seconds(10), trace: trace)
      trace("wifi.reusingCurrent")
      return endpoint
    } catch Failure.timeout {
      try Task.checkCancellation()
      let current = await currentSSID()
      if current?.utf8.elementsEqual(ssid.utf8) == true {
        trace("wifi.autoJoin.waitingForAddress")
        return try await verifiedEndpoint(ssid: ssid, trace: trace)
      }
      trace(current == nil ? "wifi.autoJoin.noSSID" : "wifi.autoJoin.otherNetwork")
      return nil
    }
  }

  static func join(
    ssid: String, password: String, policy: CameraReconnect.Hotspot = .temporary,
    mayRequestJoin: Bool = true, requireExisting: Bool = false,
    trace: @escaping @MainActor @Sendable (String) -> Void = { _ in }
  ) async throws -> String {
    do {
      try Task.checkCancellation()
      guard !ssid.isEmpty else { throw Failure.invalidCredentials }
      let remember = policy != .temporary
      let configured = remember ? await configuredNetworks().contains { $0.utf8.elementsEqual(ssid.utf8) } : false
      try Task.checkCancellation()
      if requireExisting && !configured { throw CameraAccessory.Failure.needsSelection }
      // Automatic recovery already waited and obtained an explicit choice.
      // Check the current route again in case iOS joined during that choice.
      if configured && policy == .verified && !requireExisting {
        if let endpoint = try await waitForSavedRoute(ssid, trace: trace) {
          confirmNetwork(ssid)
          return endpoint
        }
      } else if (!remember || configured), await currentSSID()?.utf8.elementsEqual(ssid.utf8) == true {
        trace("wifi.reusingCurrent")
        return try await verifiedEndpoint(ssid: ssid)
      }

      try Task.checkCancellation()
      guard mayRequestJoin else { throw Failure.timeout }
      if requireExisting {
        guard await configuredSystemSSID()?.utf8.elementsEqual(ssid.utf8) == true else {
          throw CameraAccessory.Failure.needsSelection
        }
        try Task.checkCancellation()
      }
      let configuration =
        password.isEmpty
        ? NEHotspotConfiguration(ssid: ssid)
        : NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
      configuration.joinOnce = !remember
      trace(remember ? "wifi.configuration.persist" : "wifi.configuration.temporary")
      if policy == .provisional && !configured {
        // The user may have removed this network outside the app. An old
        // receipt must not protect a new, unverified configuration on failure.
        let prefs = UserDefaults.standard
        let key = digest(ssid)
        if var saved = prefs.array(forKey: rememberedKey) as? [Data], saved.contains(key) {
          saved.removeAll { $0 == key }
          prefs.set(saved, forKey: rememberedKey)
        }
        prefs.set(key, forKey: pendingKey)
      }

      do {
        try await NEHotspotConfigurationManager.shared.apply(configuration)
        trace("wifi.apply.returned")
      } catch is CancellationError {
        throw Failure.cancelled
      } catch let error as NSError {
        if !(error.domain == NEHotspotConfigurationErrorDomain
          && error.code == NEHotspotConfigurationError.alreadyAssociated.rawValue)
        {
          throw mapConfigurationError(error)
        }
      }

      if remember {
        if await configuredNetworks().contains(where: { $0.utf8.elementsEqual(ssid.utf8) }) {
          if policy == .verified { confirmNetwork(ssid) }
          trace("wifi.configuration.saved")
        } else {
          trace("wifi.configuration.unconfirmed")
        }
      }
      try Task.checkCancellation()
      return try await verifiedEndpoint(ssid: ssid)
    } catch let failure as CameraAccessory.Failure {
      throw failure
    } catch let failure as Failure {
      throw failure
    } catch is CancellationError {
      throw Failure.cancelled
    } catch {
      throw Failure.joinFailed
    }
  }

  private static func mapConfigurationError(_ error: NSError) -> Failure {
    if error.domain == NSCocoaErrorDomain,
      error.code == CocoaError.Code.userCancelled.rawValue
    {
      return .cancelled
    }
    guard error.domain == NEHotspotConfigurationErrorDomain else {
      return .joinFailed
    }
    switch error.code {
    case NEHotspotConfigurationError.userDenied.rawValue:
      return .cancelled
    case NEHotspotConfigurationError.invalid.rawValue,
      NEHotspotConfigurationError.invalidSSID.rawValue,
      NEHotspotConfigurationError.invalidWPAPassphrase.rawValue,
      NEHotspotConfigurationError.invalidWEPPassphrase.rawValue:
      return .invalidCredentials
    default:
      return .joinFailed
    }
  }

  private static func verifiedEndpoint(
    ssid: String, timeout: Duration = .seconds(25), fastReconnect: Bool = false,
    trace: @escaping @MainActor @Sendable (String) -> Void = { _ in }
  ) async throws -> String {
    let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
    let (paths, continuation) = AsyncStream.makeStream(
      of: NWPath.self, bufferingPolicy: .bufferingNewest(1))
    continuation.onTermination = { @Sendable _ in
      monitor.cancel()
    }
    monitor.pathUpdateHandler = { @Sendable path in
      continuation.yield(path)
    }
    monitor.start(queue: DispatchQueue(label: "Lumivo.CameraNetwork.path"))
    defer {
      continuation.finish()
      monitor.cancel()
    }

    return try await withThrowingTaskGroup(of: String.self) { group in
      group.addTask {
        try await Task.sleep(for: timeout)
        throw Failure.timeout
      }
      group.addTask {
        try await withTaskCancellationHandler {
          var last = ""
          for await path in paths {
            try Task.checkCancellation()
            guard isWiFiOnly(path) else {
              await trace("wifi.route.wait wifi=\(path.usesInterfaceType(.wifi)) ipv4=\(path.supportsIPv4)")
              continue
            }

            while !Task.isCancelled {
              let currentPath = monitor.currentPath
              guard isWiFiOnly(currentPath) else { break }

              let addresses = wifiIPv4Addresses()
              let candidate = verifiedEndpoint(for: currentPath, localAddresses: addresses)
              let observed = await currentSSID()
              let matchingSSID = observed?.utf8.elementsEqual(ssid.utf8) == true
              let label = observed == nil ? "unknown" : matchingSSID ? "match" : "other"
              let route = "wifi.route ssid=\(label) ipv4=\(!addresses.isEmpty) gateway=\(candidate != nil) s9=\(candidate == "192.168.54.1")"
              if last != route { await trace(route); last = route }
              guard let endpoint = candidate else {
                try await Task.sleep(for: .milliseconds(250))
                continue
              }

              if observed != nil && !matchingSSID {
                // apply() can return before the old network stops being current.
                try await Task.sleep(for: .milliseconds(250))
                continue
              }
              let delay = CameraReconnect.Timing.routeDelay(
                fast: fastReconnect, matchingSSID: matchingSSID, cameraGateway: endpoint == "192.168.54.1")
              try await Task.sleep(for: delay)
              var confirmed = await currentSSID()
              if confirmed == nil && delay < .milliseconds(250) {
                try await Task.sleep(for: .milliseconds(250) - delay)
                confirmed = await currentSSID()
              }
              if let confirmed, !confirmed.utf8.elementsEqual(ssid.utf8) { continue }
              let settledPath = monitor.currentPath
              guard isWiFiOnly(settledPath),
                let settledEndpoint = verifiedEndpoint(
                  for: settledPath, localAddresses: wifiIPv4Addresses()),
                endpoint == settledEndpoint
              else {
                continue
              }
              // Without Wi-Fi Info, never treat an arbitrary router on a previous
              // network as the camera simply because iOS accepted the configuration.
              guard confirmed == ssid || settledEndpoint == "192.168.54.1" else { continue }
              try Task.checkCancellation()
              return settledEndpoint
            }
          }

          if Task.isCancelled {
            throw Failure.cancelled
          }
          throw Failure.wrongNetwork
        } onCancel: {
          continuation.finish()
          monitor.cancel()
        }
      }

      guard let result = try await group.next() else {
        throw Failure.wrongNetwork
      }
      group.cancelAll()
      return result
    }
  }

  private static func currentSSID() async -> String? {
    await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
      NEHotspotNetwork.fetchCurrent { network in
        continuation.resume(returning: network?.ssid)
      }
    }
  }

  private nonisolated static func isWiFiOnly(_ path: NWPath) -> Bool {
    guard path.status == .satisfied,
      path.supportsIPv4,
      path.usesInterfaceType(.wifi)
    else {
      return false
    }
    return !path.usesInterfaceType(.cellular)
      && !path.usesInterfaceType(.wiredEthernet)
      && !path.usesInterfaceType(.other)
      && !path.usesInterfaceType(.loopback)
  }

  private nonisolated static func verifiedEndpoint(
    for path: NWPath,
    localAddresses: [CameraNetworkIPv4]
  ) -> String? {
    guard isWiFiOnly(path), !localAddresses.isEmpty else { return nil }

    if !path.gateways.isEmpty {
      for gateway in path.gateways {
        guard let address = gatewayIPv4(from: gateway),
          isPrivateIPv4(address),
          localAddresses.contains(where: { sameSubnet($0, candidate: address) }),
          let endpoint = try? CameraEndpoint(dottedIPv4(address))
        else {
          continue
        }
        return endpoint.host
      }
      return nil
    }

    guard let endpoint = try? CameraEndpoint("192.168.54.1"),
      let address = IPv4Address(endpoint.host).flatMap({ ipv4Value($0) }),
      isPrivateIPv4(address),
      localAddresses.contains(where: { sameSubnet($0, candidate: address) })
    else {
      return nil
    }
    return endpoint.host
  }

  private nonisolated static func gatewayIPv4(from endpoint: NWEndpoint) -> UInt32? {
    guard case .hostPort(let host, _) = endpoint else { return nil }
    switch host {
    case .ipv4(let address):
      guard allows(address.interface) else { return nil }
      return ipv4Value(address)
    case .name(let name, let interface):
      guard allows(interface), let address = IPv4Address(name) else { return nil }
      return ipv4Value(address)
    default:
      return nil
    }
  }

  private nonisolated static func allows(_ interface: NWInterface?) -> Bool {
    guard let interface else { return true }
    if case .wifi = interface.type {
      return true
    }
    return false
  }

  private nonisolated static func ipv4Value(_ address: IPv4Address) -> UInt32? {
    let bytes = address.rawValue
    guard bytes.count == 4 else { return nil }
    return bytes.reduce(UInt32(0)) { result, byte in
      (result << 8) | UInt32(byte)
    }
  }

  private nonisolated static func wifiIPv4Addresses() -> [CameraNetworkIPv4] {
    var head: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&head) == 0, let first = head else { return [] }
    defer { freeifaddrs(head) }

    var addresses: [CameraNetworkIPv4] = []
    var cursor: UnsafeMutablePointer<ifaddrs>? = first
    while let current = cursor {
      let entry = current.pointee
      cursor = entry.ifa_next

      guard let name = entry.ifa_name, String(cString: name) == "en0",
        entry.ifa_flags & UInt32(IFF_UP) != 0,
        entry.ifa_flags & UInt32(IFF_RUNNING) != 0,
        let addressPointer = entry.ifa_addr,
        addressPointer.pointee.sa_family == UInt8(AF_INET),
        let maskPointer = entry.ifa_netmask,
        maskPointer.pointee.sa_family == UInt8(AF_INET)
      else {
        continue
      }

      let address = addressPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
      }
      let netmask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
        UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
      }
      if address != 0, netmask != 0 {
        addresses.append(CameraNetworkIPv4(address: address, netmask: netmask))
      }
    }
    return addresses
  }

  private nonisolated static func sameSubnet(
    _ local: CameraNetworkIPv4,
    candidate: UInt32
  ) -> Bool {
    let hostBits = ~local.netmask
    guard local.netmask != 0,
      hostBits & (hostBits &+ 1) == 0,
      isPrivateIPv4(local.address),
      isPrivateIPv4(candidate),
      candidate != local.address
    else {
      return false
    }

    let localNetwork = local.address & local.netmask
    let broadcast = localNetwork | hostBits
    return candidate & local.netmask == localNetwork
      && candidate != localNetwork
      && candidate != broadcast
  }

  private nonisolated static func isPrivateIPv4(_ address: UInt32) -> Bool {
    let first = address >> 24
    let second = (address >> 16) & 0xff
    return first == 10
      || (first == 172 && (16...31).contains(Int(second)))
      || (first == 192 && second == 168)
  }

  private nonisolated static func dottedIPv4(_ address: UInt32) -> String {
    let first = address >> 24
    let second = (address >> 16) & 0xff
    let third = (address >> 8) & 0xff
    let fourth = address & 0xff
    return "\(first).\(second).\(third).\(fourth)"
  }
}
