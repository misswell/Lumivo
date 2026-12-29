import CameraCore
import Foundation
import Testing

private let hotspot = "S9-fixture"
private let pin = Data(repeating: 7, count: 32)
private let other = Data(repeating: 8, count: 32)
private func action(
  _ authorized: [String] = [hotspot], offered: String = hotspot,
  known: Bool = true, live: Data? = pin, saved: Data? = pin,
  replacement: Data? = nil, automatic: Bool = true, migration: String? = nil
) -> AccessoryAuthorization.Action {
  AccessoryAuthorization.action(offeredSSID: offered, authorizedSSIDs: authorized,
    knownNetwork: known, fingerprint: live, previous: saved,
    change: replacement.map { .userConfirmed(previous: $0) } ?? .none,
    automatic: automatic, migrationSSID: migration)
}

@Test func automaticJoinRequiresKnownNetworkAndExactGrant() {
  #expect(action() == .join)
  #expect(action(["S9-other", hotspot]) == .join)
  #expect(action([hotspot, hotspot]) == .reject)
  #expect(action(["s9-fixture"]) == .select)
  #expect(action(["S9-é"], offered: "S9-e\u{301}") != .join)
  #expect(action(known: false) == .select)
  #expect(action([], migration: hotspot) == .select)
  #expect(action(["S9-"]) == .select)
}

@Test func firstSetupAndMigrationNeedSelection() {
  #expect(action([], known: false, saved: nil, automatic: false) == .request)
  #expect(action([], automatic: false, migration: hotspot) == .migrate)
  #expect(action([], automatic: false, migration: "S9-other") == .request)
  #expect(action([], known: false, automatic: false, migration: hotspot) == .request)
  #expect(action(saved: nil) == .reject)
}

@Test func verifiedFallbackChecksRouteWithoutPromptingOrRepeatingMigration() {
  func reconnect(_ grants: [String] = [], configured: String? = hotspot,
                 verified: Bool = true, known: Bool = true,
                 automatic: Bool = true, previous: Data? = pin,
                 offered: Data = pin, change: LabBinding.Change = .none) -> AccessoryAuthorization.Action {
    AccessoryAuthorization.action(
      offeredSSID: hotspot, authorizedSSIDs: grants, knownNetwork: known,
      fingerprint: offered, previous: previous, change: change, automatic: automatic,
      migrationSSID: hotspot,
      savedHotspot: .init(configuredSSID: configured, credentialMatches: verified))
  }
  #expect(reconnect() == .checkSavedRoute)
  #expect(reconnect([hotspot]) == .join)
  #expect(reconnect([hotspot], configured: nil) == .join)
  #expect(reconnect([hotspot, hotspot]) == .reject)
  #expect(reconnect(["S9-other"]) == .checkSavedRoute)
  #expect(reconnect(configured: nil) == .select)
  #expect(reconnect(configured: "s9-fixture") == .select)
  #expect(reconnect(verified: false) == .reject)
  #expect(reconnect([hotspot], verified: false) == .reject)
  #expect(reconnect(known: false) == .reject)
  #expect(reconnect(automatic: false) == .reject)
  #expect(reconnect(previous: nil) == .reject)
  #expect(reconnect(offered: other) == .reject)
  #expect(reconnect(offered: other, change: .userConfirmed(previous: pin)) == .reject)
  #expect(reconnect(offered: other, change: .verifiedRenewal(previous: pin)) == .checkSavedRoute)
  #expect(reconnect(offered: other, change: .verifiedRenewal(previous: other)) == .reject)
}

@Test func savedRouteRecoveryRechecksLiveOwnershipBeforePresentingPicker() {
  let saved = AccessoryAuthorization.SavedHotspot(configuredSSID: hotspot, credentialMatches: true)
  func resolve(_ value: AccessoryAuthorization.SavedHotspot, grants: [String] = [],
               known: Bool = true, fingerprint: Data = pin) -> AccessoryAuthorization.Action {
    AccessoryAuthorization.action(offeredSSID: hotspot, authorizedSSIDs: grants, knownNetwork: known,
      fingerprint: fingerprint, previous: pin, change: .none, automatic: true,
      migrationSSID: hotspot, savedHotspot: value)
  }
  let selected = saved.requestingSetup(configuredSSID: hotspot)
  #expect(resolve(selected) == .request)
  #expect(resolve(saved) == .checkSavedRoute)
  #expect(resolve(selected, grants: [hotspot]) == .join)
  #expect(resolve(selected, grants: [hotspot, hotspot]) == .reject)
  #expect(resolve(selected, fingerprint: other) == .reject)
  #expect(resolve(selected, known: false) == .reject)
  #expect(resolve(saved.requestingSetup(configuredSSID: nil)) == .select)
  #expect(resolve(saved.requestingSetup(configuredSSID: "s9-fixture")) == .select)
  let invalid = AccessoryAuthorization.SavedHotspot(configuredSSID: hotspot, credentialMatches: false)
  #expect(resolve(invalid.requestingSetup(configuredSSID: hotspot)) == .reject)
}

@Test func migrationNeedsLiveAuthorizationEvenWhenSystemReportsCompletion() {
  let start = ContinuousClock.now
  var migration = AccessoryAuthorization.PickerAttempt(startedAt: start)
  migration.close(at: start)
  #expect(migration.decision(automatic: true, matchingGrants: 0, at: start) == .wait)
  #expect(migration.decision(automatic: true, matchingGrants: 1, at: start) == .authorized)
  #expect(migration.decision(automatic: true, matchingGrants: 2, at: start) == .mismatch)
  #expect(migration.decision(automatic: true, matchingGrants: 0, at: start.advanced(by: .seconds(3))) == .cancelled)
  migration.recordFailure(150, at: start)
  #expect(migration.decision(automatic: true, matchingGrants: 1, at: start) == .setupFailed)
}

@Test func noAutomaticReplacementOrInvalidNetwork() {
  #expect(action(live: other, replacement: pin) == .reject)
  #expect(action(live: other, automatic: false) == .reject)
  #expect(action(live: other, replacement: pin, automatic: false) == .join)
  #expect(action(live: nil) == .reject)
  #expect(action(live: Data()) == .reject)
  #expect(action(saved: Data()) == .reject)
  #expect(action([""], offered: "") == .reject)
  #expect(action(["S9-x\0suffix"], offered: "S9-x\0suffix") == .reject)
  #expect(action(["DC-S5"], offered: "DC-S5") == .reject)
}

@Test func credentialRenewalNeedsTheBoundGrantAndExactOldLeaf() {
  func decision(_ names: [String], known: Bool = true, old: Data = pin, automatic: Bool = true)
    -> AccessoryAuthorization.Action {
    AccessoryAuthorization.action(offeredSSID: hotspot, authorizedSSIDs: names,
      knownNetwork: known, fingerprint: other, previous: pin, change: .verifiedRenewal(previous: old),
      automatic: automatic, migrationSSID: hotspot)
  }
  #expect(decision([hotspot]) == .join)
  #expect(decision([hotspot], old: other) == .reject)
  #expect(decision([hotspot], known: false) == .reject)
  #expect(decision([hotspot, hotspot]) == .reject)
  #expect(decision([]) == .reject)
  #expect(decision(["S9-another"], automatic: false) == .reject)
}

@Test func failedSetupThenDismissalOffersRecoveryOnlyAfterExplicitSelection() {
  typealias Failure = AccessoryAuthorization.PickerFailure
  let failure = Failure.recording(150, after: nil)
  #expect(failure == .connection)
  #expect(!failure.canOfferWiFi(automatic: false, dismissed: false, matchingGrants: 0))
  let dismissed = Failure.recording(700, after: failure)
  #expect(dismissed == .connection)
  #expect(dismissed.canOfferWiFi(automatic: false, dismissed: true, matchingGrants: 0))
  #expect(!dismissed.canOfferWiFi(automatic: true, dismissed: true, matchingGrants: 0))
  for count in [1, 2] {
    #expect(!dismissed.canOfferWiFi(automatic: false, dismissed: true, matchingGrants: count))
  }
  #expect(Failure.recording(200, after: nil) == .connection)
}

@Test func cancellationRestrictionAndUnknownErrorsNeverOfferAnotherJoin() {
  typealias Failure = AccessoryAuthorization.PickerFailure
  #expect(Failure.recording(700, after: nil) == .cancelled)
  #expect(Failure.recording(750, after: .connection) == .restricted)
  #expect(Failure.recording(150, after: .cancelled) == .cancelled)
  #expect(Failure.recording(700, after: .restricted) == .restricted)
  for code: Int? in [nil, 1, 450, 500, 550, 700, 750] {
    #expect(!Failure.recording(code, after: nil)
      .canOfferWiFi(automatic: false, dismissed: true, matchingGrants: 0))
  }
}

@Test func lateSystemErrorSheetStillAllowsExplicitWiFiRecovery() {
  // Replay the first TestFlight 42 sheet without sleeping or using a camera.
  let start = ContinuousClock.now
  func time(_ ms: Int) -> ContinuousClock.Instant { start.advanced(by: .milliseconds(ms)) }
  var attempt = AccessoryAuthorization.PickerAttempt(startedAt: start)
  attempt.didPresent()
  attempt.recordFailure(150, at: time(80_611))
  #expect(attempt.decision(automatic: false, matchingGrants: 0, at: time(90_020)) == .wait)
  attempt.recordFailure(700, at: time(121_437))
  attempt.close(at: time(121_437))
  #expect(attempt.decision(automatic: false, matchingGrants: 0, at: time(123_436)) == .wait)
  let settled = time(123_500)
  #expect(attempt.decision(automatic: false, matchingGrants: 0, at: settled) == .offerWiFi)
  #expect(attempt.decision(automatic: true, matchingGrants: 0, at: settled) == .setupFailed)
  #expect(attempt.decision(automatic: false, matchingGrants: 1, at: settled) == .setupFailed)
  #expect(attempt.decision(automatic: false, matchingGrants: 2, at: settled) == .mismatch)
  attempt.recordFailure(750, at: settled)
  #expect(attempt.decision(automatic: false, matchingGrants: 0, at: settled) == .restricted)
}

@Test func pickerProgressIsBoundedAndCannotReviveAnExpiredAttempt() {
  let start = ContinuousClock.now
  func time(_ s: Int) -> ContinuousClock.Instant { start.advanced(by: .seconds(s)) }
  var attempt = AccessoryAuthorization.PickerAttempt(startedAt: start)
  attempt.didPresent()
  var idle = attempt
  idle.pairingStarted(at: time(91))
  idle.recordFailure(150, at: time(92))
  idle.close(at: time(93))
  #expect(idle.decision(automatic: false, matchingGrants: 1, at: time(95)) == .expired)
  attempt.pairingStarted(at: time(80))
  attempt.pairingStarted(at: time(119))
  #expect(attempt.decision(automatic: false, matchingGrants: 1, at: time(120)) == .wait)
  #expect(attempt.decision(automatic: false, matchingGrants: 0, at: time(140)) == .expired)
  var failed = AccessoryAuthorization.PickerAttempt(startedAt: start)
  failed.didPresent()
  failed.recordFailure(150, at: time(80))
  failed.recordFailure(150, at: time(130))
  #expect(failed.decision(automatic: false, matchingGrants: 0, at: time(140)) == .expired)
}

@Test func pickerDismissalWaitsForRealGrantAndHonorsCancellation() {
  let start = ContinuousClock.now
  let end = start.advanced(by: .milliseconds(89_950))
  var attempt = AccessoryAuthorization.PickerAttempt(startedAt: start)
  attempt.didPresent()
  #expect(attempt.decision(automatic: false, matchingGrants: 1, at: end) == .wait)
  attempt.close(at: end)
  let later = end.advanced(by: .milliseconds(2100))
  #expect(attempt.decision(automatic: false, matchingGrants: 0, at: later) == .cancelled)
  #expect(attempt.decision(automatic: false, matchingGrants: 1, at: later) == .authorized)
  attempt.recordFailure(700, at: later)
  #expect(attempt.decision(automatic: false, matchingGrants: 1, at: later) == .cancelled)
}

@Test func incompleteSetupCanOnlyOfferAManualRetryForTheSameCamera() {
  let id = UUID()
  var setup = AccessoryAuthorization.IncompleteSetup(peer: id, fingerprint: pin)
  #expect(!setup.canRetryWiFi(peer: id, fingerprint: pin, automatic: false))
  setup.choseWiFi = true
  #expect(setup.canRetryWiFi(peer: id, fingerprint: pin, automatic: false))
  #expect(!setup.canRetryWiFi(peer: id, fingerprint: pin, automatic: true))
  #expect(!setup.canRetryWiFi(peer: UUID(), fingerprint: pin, automatic: false))
  #expect(!setup.canRetryWiFi(peer: id, fingerprint: other, automatic: false))
}

@Test func systemWiFiRequiresConsentOrAnExactVerifiedConfiguration() {
  func policy(automatic: Bool = true, confirmed: Bool = false, remember: Bool = true,
              configured: String? = hotspot, offered: String = hotspot, matches: Bool = true)
    -> CameraReconnect.Hotspot? {
    AccessoryAuthorization.systemWiFi(
      automatic: automatic, confirmed: confirmed, remember: remember, configuredSSID: configured,
      offeredSSID: offered, credentialMatches: matches)
  }
  #expect(policy() == .verified)
  #expect(policy(matches: false) == nil)
  #expect(policy(remember: false) == nil)
  #expect(policy(configured: nil) == nil)
  #expect(policy(confirmed: true, configured: nil) == nil)
  #expect(policy(configured: "S9-other") == nil)
  #expect(policy(configured: "S9-é", offered: "S9-e\u{301}") == nil)
  #expect(policy(automatic: false, configured: nil, matches: false) == nil)
  #expect(policy(automatic: false, confirmed: true, configured: nil, matches: false) == .provisional)
  #expect(policy(automatic: false, confirmed: true, remember: false) == .temporary)
  #expect(policy(automatic: false, confirmed: true, offered: "S9-x\0bad") == nil)
  #expect(policy(automatic: false, confirmed: true, offered: "other") == nil)
}
