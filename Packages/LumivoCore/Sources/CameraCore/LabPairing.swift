import Foundation

/// Lab wire format. Values are scoped to one user-approved connection, never persisted.
public struct LabPairing: Sendable {
  public static let clientName = "Lumivo"
  public static let compatibility = "LUMIX LUT Creators APP 3.1.0"

  public enum Field: String, CaseIterable, Sendable {
    case initial = "239C7203-922F-43E9-BDF1-6D1FEDF6F43F"
    case identity = "BFF12E7F-5944-4EB6-A90F-48D8786157EA"
    case compatibility = "ED8B1352-5AA7-4155-B7C9-521292DD1932"
    case displayName = "05A797B6-9C2F-4D18-99A7-FA61A3880BFE"
    case model = "C623F9BD-BEAE-443B-B5E6-AF4652B81343"
    case firmware = "D2A2A363-16A4-43DF-89F4-7817BE9F0CDE"
    case fingerprint = "1BE8A9E3-178B-46C4-B6B3-43D4A5311FC1"
    case hotspot = "7644371C-1DDC-4B16-832F-F07C322E311B"
    case result = "6C875728-7636-425E-818A-F1D93A39E075"
    case status = "DCBA3A74-80BC-4919-8EF4-0C9F99CC20DD"
    case ssid = "657EDBA2-5BC8-42DD-974F-21871D7DBCD1"
    case password = "42D509F7-F122-4816-92D1-5E402D9453CB"
  }

  public enum Command: Equatable, Sendable {
    case observe(Field)
    case read(Field)
    case register(Field, Data)
    case confirmReplacement, startHotspot, wait, ready
  }

  public struct Network: Sendable {
    public let ssid: String
    public let password: String
    public let fingerprint: Data
    public let firmware: String?
    public let change: LabBinding.Change
  }

  private let id: UUID
  private let expectedFingerprint: Data?
  private let readable: Set<Field>
  private var firmware: String?
  private var session = Data()
  private var ssid = ""
  private var password = ""
  private var fingerprint = Data()
  private var enabled = false
  private let requiresExistingPin: Bool
  private var change = LabBinding.Change.none
  public private(set) var command: Command = .observe(.result)

  public init(
    client: UUID, readable: Set<Field> = [], expectedFingerprint: Data? = nil,
    requiresExistingPin: Bool = false
  ) {
    self.requiresExistingPin = requiresExistingPin
    self.expectedFingerprint = expectedFingerprint
    id = client
    self.readable = readable
  }

  public var network: Network? {
    guard command == .ready else { return nil }
    return Network(ssid: ssid, password: password, fingerprint: fingerprint, firmware: firmware,
      change: change)
  }

  /// Some S9 bodies omit the status CCCD. In this case a join is a *probe*,
  /// never evidence of readiness. Only the pinned HTTPS session establishes trust.
  public var pendingJoin: Network? {
    guard command == .wait else { return nil }
    return Network(ssid: ssid, password: password, fingerprint: fingerprint, firmware: firmware,
      change: change)
  }

  /// Only AP status and AP action result can arrive independently of a pending request.
  public mutating func notification(_ field: Field, first: UInt8) throws {
    switch field {
    case .status:
      enabled = first == 1
      if enabled && command == .wait { command = .ready }
    case .result:
      if first == 1 { throw Fault.denied }
    default: throw Fault.invalidInput
    }
  }

  public mutating func acknowledge(
    _ field: Field, data: Data? = nil,
    verifyRenewal: (Data, String, String) -> Bool = { _, _, _ in false }
  ) throws {
    switch command {
    case .observe(.result) where field == .result:
      if requiresExistingPin {
        guard expectedFingerprint?.count == 32, readable.contains(.model) else { throw Fault.changed }
      }
      command = .observe(.status)
    case .observe(.status) where field == .status:
      command = .read(.initial)
    case .read(.initial) where field == .initial:
      guard let data, data.count == 4 else { throw Fault.malformed }
      session = Data(data)
      command = .register(.identity, frame(withUnsafeBytes(of: id.uuid) { Data($0) }))
    case .register(.identity, _) where field == .identity:
      var app = Data(Self.compatibility.utf8)
      app.append(Data(repeating: 0, count: 32 - app.count))
      command = .register(.compatibility, app)
    case .register(.compatibility, _) where field == .compatibility:
      command = .register(.displayName, frame(Data(Self.clientName.utf8)))
    case .register(.displayName, _) where field == .displayName:
      command = .read(readable.contains(.model) ? .model : afterModel)
    case .read(.model) where field == .model:
      guard let name = Self.label(data), CameraDiscovery.isS9(name) || name.uppercased() == "S9"
      else { throw Fault.changed }
      command = .read(afterModel)
    case .read(.firmware) where field == .firmware:
      if let version = Self.label(data), version.utf8.count <= 16,
        version.range(of: #"^[vV]?[0-9]{1,3}(\.[0-9]{1,3}){1,3}$"#, options: .regularExpression) != nil
      {
        firmware = version
      }
      command = .read(.ssid)
    case .read(.ssid) where field == .ssid:
      guard let data, let name = CameraDiscovery.ssid(data) else { throw Fault.malformed }
      ssid = name
      command = .read(.password)
    case .read(.password) where field == .password:
      guard let data, let credential = CameraDiscovery.credential(try unpack(data)),
        !credential.isEmpty
      else { throw Fault.malformed }
      password = credential
      session.removeAll()
      command = .read(.fingerprint)
    case .read(.fingerprint) where field == .fingerprint:
      guard let data else { throw Fault.malformed }
      let pin = try Self.parsePin(data)
      if let expectedFingerprint, expectedFingerprint != pin {
        guard expectedFingerprint.count == 32, readable.contains(.model) else { throw Fault.changed }
        if verifyRenewal(expectedFingerprint, ssid, password) {
          change = .verifiedRenewal(previous: expectedFingerprint)
          fingerprint = pin
          command = .startHotspot
        } else {
          // A passive scan cannot trigger a user-confirmed replacement.
          guard !requiresExistingPin else { throw Fault.changed }
          fingerprint = pin
          command = .confirmReplacement
        }
      } else {
        fingerprint = pin
        command = .startHotspot
      }
    case .startHotspot where field == .hotspot:
      command = enabled ? .ready : .wait
    default: throw Fault.invalidInput
    }
  }

  /// A user's explicit decision for the current live BLE exchange only.
  public mutating func confirmReplacement() throws {
    guard command == .confirmReplacement, let expectedFingerprint,
      fingerprint.count == 32, fingerprint != expectedFingerprint
    else { throw Fault.invalidInput }
    change = .userConfirmed(previous: expectedFingerprint)
    command = .startHotspot
  }

  private var afterModel: Field { readable.contains(.firmware) ? .firmware : .ssid }

  private static func label(_ data: Data?) -> String? {
    guard let data, (1...64).contains(data.count),
      let result = String(data: data.prefix { $0 != 0 }, encoding: .ascii)
    else { return nil }
    return result.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func frame(_ payload: Data) -> Data {
    var bytes = [UInt8(payload.count)] + Array(payload)
    while bytes.count % 4 != 1 { bytes.append(0) }
    bytes += [255, 255, 255]
    return Data(bytes.indices.map { bytes[$0 ^ 3] ^ session[$0 % 4] })
  }

  private func unpack(_ data: Data) throws -> Data {
    guard (4...72).contains(data.count), data.count % 4 == 0, session.count == 4 else {
      throw Fault.malformed
    }
    let bytes = Array(data)
    let plain = bytes.indices.map { bytes[$0 ^ 3] ^ session[3 - ($0 % 4)] }
    let n = Int(plain[0])
    guard n > 0, n < plain.count else { throw Fault.malformed }
    return Data(plain[1...n])
  }

  public static func parsePin(_ value: Data) throws -> Data {
    if value.count == 32 { return Data(value) }
    let hex = value.filter { ![0, 9, 10, 13, 32, 58].contains($0) }
    guard hex.count == 64, let text = String(data: hex, encoding: .ascii),
      text.allSatisfy(\.isHexDigit)
    else { throw Fault.malformed }
    var result = Data()
    var remaining = text[...]
    while !remaining.isEmpty {
      guard let byte = UInt8(remaining.prefix(2), radix: 16) else { throw Fault.malformed }
      result.append(byte)
      remaining = remaining.dropFirst(2)
    }
    return result
  }
}
