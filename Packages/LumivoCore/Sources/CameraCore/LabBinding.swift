import Foundation

/// The ledger key survives leaf certificate renewal. Never union two histories
/// based on a device name, a Bluetooth address or an SSID.
public struct LabBinding: Codable, Sendable, Equatable {
  public let deviceID: String
  public let fingerprint: Data
  public let networkTag: Data?

  public enum Change: Sendable, Equatable {
    case none
    case verifiedRenewal(previous: Data)
    case userConfirmed(previous: Data)
  }

  /// Build 34 used the enrolled leaf itself as the database key. Keep that
  /// string intact so no cache, receipts or interrupted jobs have to be moved.
  public static func restore(deviceID: String?, record: Data?) throws -> Self? {
    guard let deviceID, deviceID.hasPrefix("lab:") else {
      guard record == nil else { throw Fault.changed }
      return nil
    }
    let suffix = String(deviceID.dropFirst(4))
    let legacy = Data(base64Encoded: suffix)
    if let record {
      guard let binding = try? JSONDecoder().decode(Self.self, from: record),
        binding.deviceID == deviceID, binding.fingerprint.count == 32,
        binding.networkTag == nil || binding.networkTag?.count == 32,
        legacy?.count == 32 || UUID(uuidString: suffix) != nil else { throw Fault.changed }
      return binding
    }
    guard let legacy, legacy.count == 32 else { throw Fault.changed }
    return Self(deviceID: deviceID, fingerprint: legacy, networkTag: nil)
  }

  /// Validate one live transition before joining Wi-Fi. This is a proposal,
  /// never persisted until the TLS challenge and camera login have succeeded.
  public static func propose(
    previous: Self?, offered: Data, change: Change, automatic: Bool
  ) throws -> Self {
    guard offered.count == 32 else { throw Fault.changed }
    guard let previous else {
      guard !automatic, change == .none else { throw Fault.changed }
      return Self(deviceID: "lab:" + UUID().uuidString, fingerprint: offered, networkTag: nil)
    }
    switch change {
    case .none:
      guard offered == previous.fingerprint else { throw Fault.changed }
    case .verifiedRenewal(let old):
      guard previous.networkTag?.count == 32, old == previous.fingerprint,
            old != offered else { throw Fault.changed }
    case .userConfirmed(let old):
      guard !automatic, old == previous.fingerprint, old != offered else { throw Fault.changed }
    }
    return Self(deviceID: previous.deviceID, fingerprint: offered, networkTag: nil)
  }

  public func withNetworkTag(_ tag: Data?) -> Self {
    Self(deviceID: deviceID, fingerprint: fingerprint, networkTag: tag)
  }
}
