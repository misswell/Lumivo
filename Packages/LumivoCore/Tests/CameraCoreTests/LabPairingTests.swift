import CameraCore
import Foundation
import Testing

private func registered(_ readable: Set<LabPairing.Field> = [], pin: Data? = nil) throws -> LabPairing {
  let id = try #require(UUID(uuidString: "00010203-0405-0607-0809-0A0B0C0D0E0F"))
  var flow = LabPairing(client: id, readable: readable, expectedFingerprint: pin)
  #expect(flow.network == nil)
  try flow.acknowledge(.result)
  try flow.acknowledge(.status)
  try flow.acknowledge(.initial, data: Data([1, 2, 3, 4]))
  guard case .register(.identity, let bytes) = flow.command else { throw Fault.malformed }
  #expect(bytes.count == 20)
  #expect(bytes.prefix(4) == Data([3, 3, 3, 20]))
  try flow.acknowledge(.identity)
  guard case .register(.compatibility, let info) = flow.command else { throw Fault.malformed }
  #expect(info.count == 32)
  try flow.acknowledge(.compatibility)
  try flow.acknowledge(.displayName)
  return flow
}

@Test func labAPNeedsBothWriteAndReadiness() throws {
  var flow = try registered()
  #expect(flow.command == .read(.ssid))
  try flow.acknowledge(.ssid, data: Data("S9-fixture".utf8))
  // Synthetic wire fixture for the eight ASCII digits 12345678.
  try flow.acknowledge(.password, data: Data([50, 48, 50, 12, 54, 52, 54, 48, 254, 253, 252, 60]))
  try flow.acknowledge(.fingerprint, data: Data(String(repeating: "ad", count: 32).utf8))
  #expect(flow.command == .startHotspot)
  #expect(flow.pendingJoin == nil)
  var early = flow
  try early.notification(.status, first: 1)
  #expect(early.network == nil)
  try early.acknowledge(.hotspot)
  try flow.acknowledge(.hotspot)
  #expect(flow.command == .wait)
  #expect(flow.pendingJoin?.fingerprint == Data(repeating: 0xad, count: 32))
  try flow.notification(.status, first: 0)
  #expect(flow.command == .wait)
  #expect(flow.network == nil)
  try flow.notification(.status, first: 1)
  #expect(flow.network?.password == "12345678")
  #expect(flow.pendingJoin == nil)
  #expect(early.network?.fingerprint == Data(repeating: 0xad, count: 32))
}

@Test func labStopsOnUnexpectedInput() throws {
  var flow = LabPairing(client: UUID())
  #expect(throws: Fault.invalidInput) { try flow.acknowledge(.hotspot) }
  #expect(throws: Fault.denied) { try flow.notification(.result, first: 1) }
  try flow.acknowledge(.result)
  try flow.acknowledge(.status)
  #expect(throws: Fault.malformed) { try flow.acknowledge(.initial, data: Data([0])) }
  var waiting = try registered()
  #expect(throws: Fault.malformed) { try waiting.acknowledge(.ssid, data: Data("home".utf8)) }
  #expect(throws: Fault.malformed) { try LabPairing.parsePin(Data("abc".utf8)) }
  #expect(waiting.network == nil)
}

@Test func labChecksAvailableBodyInformationBeforeWiFi() throws {
  var flow = try registered([.model, .firmware])
  #expect(flow.command == .read(.model))
  #expect(throws: Fault.changed) {
    try flow.acknowledge(.model, data: Data("DC-S5".utf8))
  }
  #expect(flow.command == .read(.model))
  try flow.acknowledge(.model, data: Data("DC-S9\0".utf8))
  #expect(flow.command == .read(.firmware))
  try flow.acknowledge(.firmware, data: Data("2.1\0".utf8))
  #expect(flow.command == .read(.ssid))
  var partial = try registered([.firmware])
  #expect(partial.command == .read(.firmware))
  try partial.acknowledge(.firmware, data: Data())
  #expect(partial.command == .read(.ssid))
}

@Test func mismatchedCameraCannotStartHotspot() throws {
  let saved = Data(repeating: 9, count: 32)
  var flow = try registered(pin: saved)
  try flow.acknowledge(.ssid, data: Data("S9-fixture".utf8))
  try flow.acknowledge(.password, data: Data([50, 48, 50, 12, 54, 52, 54, 48, 254, 253, 252, 60]))
  var matching = flow
  #expect(throws: Fault.changed) {
    try flow.acknowledge(.fingerprint, data: Data(repeating: 4, count: 32))
  }
  #expect(flow.command == .read(.fingerprint))
  #expect(flow.pendingJoin == nil)
  try matching.acknowledge(.fingerprint, data: saved)
  #expect(matching.command == .startHotspot)
}

@Test func changedPinRequiresLiveUserApprovalAndVerifiedModel() throws {
  let saved = Data(repeating: 9, count: 32)
  let current = Data(repeating: 4, count: 32)
  var flow = try registered([.model], pin: saved)
  #expect(throws: Fault.invalidInput) { try flow.confirmReplacement() }
  try flow.acknowledge(.model, data: Data("DC-S9".utf8))
  try flow.acknowledge(.ssid, data: Data("S9-fixture".utf8))
  try flow.acknowledge(.password, data: Data([50, 48, 50, 12, 54, 52, 54, 48, 254, 253, 252, 60]))
  var stable = flow
  try stable.acknowledge(.fingerprint, data: saved)
  #expect(stable.command == .startHotspot)
  try stable.acknowledge(.hotspot)
  #expect(stable.pendingJoin?.change == LabBinding.Change.none)
  try flow.acknowledge(.fingerprint, data: current)
  #expect(flow.command == .confirmReplacement)
  try flow.notification(.status, first: 1)
  #expect(flow.pendingJoin == nil && flow.network == nil)
  #expect(throws: Fault.invalidInput) { try flow.acknowledge(.hotspot) }
  #expect(throws: Fault.invalidInput) { try flow.acknowledge(.fingerprint, data: saved) }
  try flow.confirmReplacement()
  #expect(flow.command == .startHotspot)
  #expect(throws: Fault.invalidInput) { try flow.confirmReplacement() }
  try flow.acknowledge(.hotspot)
  #expect(flow.network?.fingerprint == current)
  #expect(flow.network?.change == .userConfirmed(previous: saved))
}

@Test func rotatedPeerRequiresExistingPinBeforeHotspotAndCannotRebind() throws {
  let old = Data(repeating: 9, count: 32)
  var flow = LabPairing(client: UUID(), readable: [.model], expectedFingerprint: old,
                        requiresExistingPin: true)
  var missing = LabPairing(client: UUID(), readable: [.model], requiresExistingPin: true)
  #expect(throws: Fault.changed) { try missing.acknowledge(.result) }
  var noModel = LabPairing(client: UUID(), expectedFingerprint: old, requiresExistingPin: true)
  #expect(throws: Fault.changed) { try noModel.acknowledge(.result) }
  try flow.acknowledge(.result)
  try flow.acknowledge(.status)
  try flow.acknowledge(.initial, data: Data([1, 2, 3, 4]))
  try flow.acknowledge(.identity)
  try flow.acknowledge(.compatibility)
  try flow.acknowledge(.displayName)
  try flow.acknowledge(.model, data: Data("DC-S9".utf8))
  try flow.acknowledge(.ssid, data: Data("S9-fixture".utf8))
  try flow.acknowledge(.password, data: Data([50, 48, 50, 12, 54, 52, 54, 48, 254, 253, 252, 60]))
  #expect(throws: Fault.changed) { try flow.acknowledge(.fingerprint, data: Data(count: 32)) }
  #expect(throws: Fault.invalidInput) { try flow.confirmReplacement() }
  var renewal = flow
  let newLeaf = Data(repeating: 4, count: 32)
  try renewal.acknowledge(.fingerprint, data: newLeaf) { expected, network, credential in
    expected == old && network == "S9-fixture" && credential.utf8.count == 8
  }
  #expect(renewal.command == .startHotspot)
  #expect(renewal.network == nil)
  try renewal.acknowledge(.hotspot)
  #expect(renewal.pendingJoin?.fingerprint == newLeaf)
  #expect(renewal.pendingJoin?.change == .verifiedRenewal(previous: old))
  #expect(throws: Fault.invalidInput) { try renewal.confirmReplacement() }
  try flow.acknowledge(.fingerprint, data: old)
  #expect(flow.command == .startHotspot)
}

@Test func proofCannotReplaceModelVerification() throws {
  var flow = try registered(pin: Data(repeating: 1, count: 32))
  try flow.acknowledge(.ssid, data: Data("S9-fixture".utf8))
  try flow.acknowledge(.password, data: Data([50, 48, 50, 12, 54, 52, 54, 48, 254, 253, 252, 60]))
  #expect(throws: Fault.changed) {
    try flow.acknowledge(.fingerprint, data: Data(repeating: 2, count: 32)) { _, _, _ in true }
  }
  #expect(flow.network == nil && flow.pendingJoin == nil)
}
