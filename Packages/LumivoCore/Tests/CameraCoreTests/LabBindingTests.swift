import CameraCore
import Foundation
import Testing

private let old = Data(repeating: 1, count: 32)
private let fresh = Data(repeating: 2, count: 32)
private let tag = Data(repeating: 3, count: 32)

@Test func firstPairingCreatesDistinctLocalIDsAndRequiresExplicitSelection() throws {
  #expect(throws: Fault.changed) {
    try LabBinding.propose(previous: nil, offered: old, change: .none, automatic: true)
  }
  let a = try LabBinding.propose(previous: nil, offered: old, change: .none, automatic: false)
  let b = try LabBinding.propose(previous: nil, offered: old, change: .none, automatic: false)
  #expect(a.deviceID != b.deviceID)
  #expect(throws: Fault.changed) { try LabBinding.restore(deviceID: a.deviceID, record: nil) }
  let encoded = try JSONEncoder().encode(a)
  #expect(try LabBinding.restore(deviceID: a.deviceID, record: encoded) == a)
  #expect(throws: Fault.changed) { try LabBinding.restore(deviceID: b.deviceID, record: encoded) }
  #expect(throws: Fault.changed) { try LabBinding.restore(deviceID: nil, record: encoded) }
}

@Test func migrationDoesNotTrustNewLeafOrCorruptStorage() throws {
  let id = "lab:" + old.base64EncodedString()
  let original = try #require(try LabBinding.restore(deviceID: id, record: nil))
  #expect(original.networkTag == nil && original.fingerprint == old)
  #expect(throws: Fault.changed) { try LabBinding.restore(deviceID: id, record: Data()) }
  #expect(throws: Fault.changed) { try LabBinding.restore(deviceID: "lab:bad", record: nil) }
  for change in [LabBinding.Change.none, .verifiedRenewal(previous: old), .userConfirmed(previous: old)] {
    #expect(throws: Fault.changed) {
      try LabBinding.propose(previous: original, offered: fresh, change: change, automatic: true)
    }
  }
  let manual = try LabBinding.propose(previous: original, offered: fresh,
    change: .userConfirmed(previous: old), automatic: false)
  #expect(manual.deviceID == id)
  #expect(manual.fingerprint == fresh)
}

@Test func renewalCommitsOnlyTheProposedLeafAndRejectsStaleProof() throws {
  let id = "lab:" + old.base64EncodedString()
  let legacy = try #require(try LabBinding.restore(deviceID: id, record: nil))
  let current = legacy.withNetworkTag(tag)
  let pending = try LabBinding.propose(previous: current, offered: fresh,
    change: .verifiedRenewal(previous: old), automatic: true)
  #expect(current.fingerprint == old && current.networkTag == tag)
  #expect(pending.networkTag == nil && pending.deviceID == id)
  let record = try JSONEncoder().encode(pending.withNetworkTag(tag))
  let saved = try #require(try LabBinding.restore(deviceID: id, record: record))
  #expect(saved.fingerprint == fresh && saved.deviceID == id)
  #expect(throws: Fault.changed) {
    try LabBinding.propose(previous: saved, offered: tag, change: .verifiedRenewal(previous: old), automatic: true)
  }
  #expect(throws: Fault.changed) {
    try LabBinding.propose(previous: saved, offered: old, change: .none, automatic: true)
  }
  #expect(throws: Fault.changed) {
    try LabBinding.propose(previous: saved, offered: Data(), change: .none, automatic: false)
  }
}
