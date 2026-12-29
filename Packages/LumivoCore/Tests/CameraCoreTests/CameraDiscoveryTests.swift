import CameraCore
import Foundation
import Testing

@Test func serviceUUIDRequiresExactFullMatchCaseInsensitively() {
  let cameraUUID = "054ac620-3214-11e6-ac0d-0002a5d5c51b"
  #expect(
    CameraDiscovery.matches(
      name: "WH-1000XM5", services: ["not-a-camera", cameraUUID.uppercased()], manufacturer: nil))
  #expect(
    CameraDiscovery.matches(
      name: nil,
      services: ["054Ac620-3214-11e6-AC0D-0002A5D5C51B"],
      manufacturer: Data([0x3A, 0x00])))
  for invalid in [
    "054a", "054ac620", "054ac620321411e6ac0d0002a5d5c51b",
    "054ac621-3214-11e6-ac0d-0002a5d5c51b",
    "054ac620-3214-11e6-ac0d-0002a5d5c51b ",
    "x054ac620-3214-11e6-ac0d-0002a5d5c51b",
  ] {
    #expect(!CameraDiscovery.matches(name: nil, services: [invalid], manufacturer: nil))
  }
}

@Test func cameraNamesRequireKnownPrefixesAndDelimiters() {
  let positive = [
    "S9-1234", "s9-ab-cd", "S5-30E2BA", "s5-abc_123", "DC-S9", "dc-s9-1234",
    "DC-S5", "dc-s5 1234", "LUMIX", "lumix-DC-S5", "LUMIX DC-S9", "LUMIX S5-30E2BA",
  ]
  for name in positive {
    #expect(CameraDiscovery.matches(name: name, services: [], manufacturer: nil))
  }
  let negative = [
    "", "S9", "S9-", "S90-1234", "S9ABCD", "S9_1234", "XS9-1234", "S9- 1234",
    "S5", "S5-", "S5M2-1234", "xS5-30E2BA", "DC-S90", "DC-S9X", "DC-S5M2",
    "LUMIXTURE", "LUMIX-", "LUMIX   ", "My LUMIX", "S9-1234\0", "S9-1234 ",
  ]
  for name in negative {
    #expect(!CameraDiscovery.matches(name: name, services: [], manufacturer: nil))
  }
}

@Test func manufacturerDataAloneCannotIdentifyACamera() {
  #expect(
    !CameraDiscovery.matches(
      name: nil, services: [], manufacturer: Data([0x3A, 0x00, 0x01, 0x02])))
  #expect(
    !CameraDiscovery.matches(
      name: "WH-1000XM5", services: ["1812"], manufacturer: Data([0x3A, 0x00])))
  #expect(
    !CameraDiscovery.matches(
      name: "LUMIXTURE", services: [], manufacturer: Data([0x3A, 0x00])))
  #expect(
    CameraDiscovery.matches(name: "S5-30E2BA", services: [], manufacturer: nil))
}

@Test func ssidValidatesCameraPatternAndUTF8ByteCount() {
  #expect(CameraDiscovery.ssid(Data("S9-1234".utf8)) == "S9-1234")
  #expect(CameraDiscovery.ssid(Data("s5-30e2ba".utf8)) == "s5-30e2ba")
  #expect(CameraDiscovery.ssid(Data("LUMIX DC-S5-30E2BA".utf8)) == "LUMIX DC-S5-30E2BA")
  #expect(CameraDiscovery.ssid(Data("S9-咖啡".utf8)) == "S9-咖啡")
  #expect(CameraDiscovery.ssid(Data("S9-1234\0".utf8)) == "S9-1234")

  let paddedS5 = Data(
    Array("S5-30E2BA".utf8) + [UInt8](repeating: 0, count: 32 - "S5-30E2BA".utf8.count))
  #expect(paddedS5.count == 32)
  #expect(CameraDiscovery.ssid(paddedS5) == "S5-30E2BA")

  let maximum = "S9-" + String(repeating: "A", count: 29)
  #expect(maximum.utf8.count == 32)
  #expect(CameraDiscovery.ssid(Data(maximum.utf8)) == maximum)

  let tooManyBytes = "S9-" + String(repeating: "相", count: 10)
  #expect(tooManyBytes.count < 32)
  #expect(tooManyBytes.utf8.count == 33)
  #expect(CameraDiscovery.ssid(Data(tooManyBytes.utf8)) == nil)

  for invalid: Data in [
    Data(),
    Data("WH-1000XM5".utf8),
    Data("S9-".utf8),
    Data("S9-1234 ".utf8),
    Data("S9-1234\0junk".utf8),
    Data(Array("S9-1234".utf8) + [0, 0] + Array("junk".utf8) + [UInt8](repeating: 0, count: 19)),
    Data([0x53, 0x39, 0x2D, 0xFF]),
    Data([0x00]),
    Data(repeating: 0, count: 32),
  ] {
    #expect(CameraDiscovery.ssid(invalid) == nil)
  }
}

@Test func credentialAcceptsOnlyOpenPaddingOrPrintableASCII() {
  #expect(CameraDiscovery.credential(Data(repeating: 0, count: 32)) == "")
  #expect(CameraDiscovery.credential(Data(repeating: 0, count: 64)) == "")
  #expect(CameraDiscovery.credential(Data("12345678".utf8)) == "12345678")
  #expect(CameraDiscovery.credential(Data("Passw0rd!".utf8)) == "Passw0rd!")
  #expect(
    CameraDiscovery.credential(Data([0x20, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x7E]))
      == " ABCDEF~")
  #expect(CameraDiscovery.credential(Data("Passw0rd!\0".utf8)) == "Passw0rd!")
  #expect(
    CameraDiscovery.credential(Data(Array("Passw0rd!".utf8) + [0, 0, 0, 0]))
      == "Passw0rd!")

  let maximum = Data(repeating: 0x7E, count: 63)
  #expect(CameraDiscovery.credential(maximum) == String(repeating: "~", count: 63))
  #expect(
    CameraDiscovery.credential(Data(Array(maximum) + [0]))
      == String(repeating: "~", count: 63))

  let invalid: [Data] = [
    Data(),
    Data([0]),
    Data(repeating: 0, count: 31),
    Data(repeating: 0, count: 33),
    Data(repeating: 0, count: 63),
    Data(repeating: 0, count: 65),
    Data("1234567".utf8),
    Data("1234567\0".utf8),
    Data(repeating: 0x41, count: 64),
    Data(Array(maximum) + [0, 0]),
    Data([0x0A, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47]),
    Data([0x1F, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47]),
    Data([0x80, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47]),
    Data("Pass\0word!".utf8),
    Data("Passw0rd!\0junk".utf8),
    Data(Array("Passw0rd!".utf8) + [0, 0, 1] + [UInt8](repeating: 0, count: 52)),
    Data([0x00, 0x00, 0x01]),
  ]
  for data in invalid {
    #expect(CameraDiscovery.credential(data) == nil)
  }
}

@Test func reconnectRequiresVerifiedIdentitySameUUIDAndNoManualDisconnect() {
  let candidate = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
  let sameSystemUUID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
  let otherSystemUUID = UUID(uuidString: "10000000-0000-0000-0000-000000000002")!

  #expect(
    CameraDiscovery.mayReconnect(
      candidate: candidate, saved: sameSystemUUID, hasVerifiedCamera: true,
      manualDisconnect: false))
  #expect(
    !CameraDiscovery.mayReconnect(
      candidate: candidate, saved: nil, hasVerifiedCamera: true, manualDisconnect: false))
  #expect(
    !CameraDiscovery.mayReconnect(
      candidate: candidate, saved: otherSystemUUID, hasVerifiedCamera: true,
      manualDisconnect: false))
  #expect(
    !CameraDiscovery.mayReconnect(
      candidate: candidate, saved: sameSystemUUID, hasVerifiedCamera: false,
      manualDisconnect: false))
  #expect(
    !CameraDiscovery.mayReconnect(
      candidate: candidate, saved: sameSystemUUID, hasVerifiedCamera: true,
      manualDisconnect: true))
  #expect(
    !CameraDiscovery.mayReconnect(
      candidate: candidate, saved: nil, hasVerifiedCamera: false, manualDisconnect: true))
}

@Test func s9HintIsSpecificAndNeverAuthorizesReconnect() {
  for model in ["S9-1234", "DC-S9", "dc-s9_1234", "LUMIX DC-S9", "LUMIX-S9-1234"] {
    #expect(CameraDiscovery.isS9(model))
  }
  for model in ["S9-", "S90-A", "DC-S9X", "LUMIX", "LUMIX S5-1234", "S9-abc\0"] {
    #expect(!CameraDiscovery.isS9(model))
  }
  #expect(
    !CameraDiscovery.mayReconnect(
      candidate: UUID(), saved: UUID(),
      hasVerifiedCamera: true, manualDisconnect: false))
}

@Test func stalePeripheralNeedsFreshAdvertisementUnlessAlreadyConnected() {
  #expect(CameraDiscovery.needsRefresh(connected: false, lastSeenAge: nil))
  #expect(CameraDiscovery.needsRefresh(connected: false, lastSeenAge: .seconds(6)))
  #expect(!CameraDiscovery.needsRefresh(connected: false, lastSeenAge: .seconds(2)))
  #expect(!CameraDiscovery.needsRefresh(connected: true, lastSeenAge: nil))
  #expect(CameraDiscovery.Step.networkName.deadline > CameraDiscovery.Step.link.deadline)
  #expect(CameraDiscovery.Step.networkKey.deadline == CameraDiscovery.Step.networkName.deadline)
}

@Test func labServiceTakesPriorityAndKeepsItsOwnFields() {
  typealias Profile = CameraDiscovery.Profile
  let legacy = CameraDiscovery.cameraServiceUUID
  let modern = Profile.labService.uppercased()
  #expect(Profile.select(services: [legacy, modern]) == .lab)
  #expect(Profile.select(services: [modern, legacy]) == .lab)
  #expect(Profile.select(services: [legacy]) == .legacy)
  #expect(Profile.select(services: ["1FE71B85", "180A"]) == nil)
  #expect(Profile.lab.networkName != Profile.legacy.networkName)
  #expect(Profile.lab.networkKey != Profile.legacy.networkKey)
}

@Test func incompleteDiscoveryNamesUseBetterModelHint() {
  #expect(CameraDiscovery.displayName(advertised: "", cached: "S9-ABCD") == "S9-ABCD")
  #expect(CameraDiscovery.displayName(advertised: "LUMIX", cached: "DC-S9") == "DC-S9")
  #expect(CameraDiscovery.displayName(advertised: "S9-ABCD\0\0", cached: "LUMIX") == "S9-ABCD")
  #expect(CameraDiscovery.displayName(advertised: "S9-A\0BC", cached: nil) == nil)
}

@Test func rotatedPeerSelectionRequiresSingleSavedNameAndBinding() {
  func check(
    _ name: String = "S9-fixture", same: Bool = true, verified: Bool = true, count: Int = 1,
    stopped: Bool = false, attempted: Bool = false
  ) -> Bool {
    CameraDiscovery.mayCheckRotatedPeer(
      name: name, sameAdvertisedName: same, verifiedLabBinding: verified, candidateCount: count,
      manualDisconnect: stopped, attempted: attempted)
  }
  #expect(check())
  #expect(!check("LUMIX"))
  #expect(!check("DC-S9"))
  #expect(!check("LUMIX DC-S9"))
  #expect(!check(same: false))
  #expect(!check(verified: false))
  #expect(!check(count: 2))
  #expect(!check(stopped: true))
  #expect(!check(attempted: true))
  #expect(CameraDiscovery.matches(
    name: nil, services: [CameraDiscovery.Profile.labService], manufacturer: nil))
}

@Test func lateWakeRequiresBoundCameraAndIdleScan() {
  func wait(_ verified: Bool = true, _ attempted: Bool = false, _ manual: Bool = false, _ count: Int = 0) -> Bool {
    CameraReconnect.waitForWake(verified: verified, attempted: attempted, manuallyStopped: manual, candidateCount: count)
  }
  #expect(wait())
  #expect(!wait(false))
  #expect(!wait(true, true))
  #expect(!wait(true, false, true))
  #expect(!wait(true, false, false, 2))
}

@Test func reconnectCanRetryTransportOnceButNeverConsentOrTrust() {
  func action(_ failure: CameraReconnect.Failure, verified: Bool = true, active: Bool = true,
              retry: Bool = false, saved: Bool = false) -> CameraReconnect.Action {
    CameraReconnect.action(failure, verified: verified, active: active, alreadyRetried: retry,
                           mayReuseHotspot: saved)
  }
  #expect(action(.transport) == .retry)
  #expect(action(.transport, retry: true) == .stop)
  #expect(action(.transport, verified: false) == .stop)
  #expect(action(.transport, active: false) == .stop)
  #expect(action(.routeTimeout) == .stop)
  #expect(action(.routeTimeout, saved: true) == .retry)
  #expect(action(.routeTimeout, retry: true, saved: true) == .stop)
  #expect(action(.authorization, saved: true) == .stop)
  #expect(action(.userCancelled, saved: true) == .stop)
  #expect(action(.identity, saved: true) == .manualSelection)
}

@Test func accessoryReconnectSeparatesNetworkAndGalleryBackoff() {
  func timing(auto: Bool = true, retry: Bool = false, credentials: Bool = true, leaf: Bool = true,
              bound: Bool = true, remember: Bool = true, join: Bool = false,
              gallery: Bool = false) -> CameraReconnect.Timing {
    .init(automatic: auto, alreadyRetried: retry, credentialMatches: credentials, sameLeaf: leaf,
          boundGrant: bound, remember: remember, slowJoin: join, slowGallery: gallery)
  }
  let known = timing()
  #expect(known.fastJoin && known.fastGallery && known.canRecoverRoute)
  #expect(!timing(join: true).fastJoin && timing(join: true).fastGallery)
  #expect(timing(gallery: true).fastJoin && !timing(gallery: true).fastGallery)
  #expect(!timing(remember: false).canRecoverRoute)
  for scenario in [timing(auto: false), timing(retry: true), timing(credentials: false),
                   timing(leaf: false), timing(bound: false)] {
    #expect(!scenario.fastJoin && !scenario.fastGallery && !scenario.canRecoverRoute)
  }
}

@Test func hotspotMemoryIsProductDefaultAndRespectsOptOut() {
  let pin = Data(repeating: 1, count: 32)
  #expect(CameraReconnect.rememberHotspot(preference: nil))
  #expect(!CameraReconnect.rememberHotspot(preference: false))
  for preference: Bool? in [nil, true, false] {
    let first = CameraReconnect.hotspot(preference: preference, previous: nil, offered: pin,
                                         firstSelection: true, confirmedReplacement: nil)
    let existing = CameraReconnect.hotspot(preference: preference, previous: pin, offered: pin,
                                            firstSelection: false, confirmedReplacement: nil)
    #expect(first == (preference == false ? .temporary : .provisional))
    #expect(existing == (preference == false ? .temporary : .verified))
  }
}

@Test func hotspotMemoryRequiresASelectedOrVerifiedCamera() {
  let pin = Data(repeating: 1, count: 32)
  let other = Data(repeating: 2, count: 32)
  func policy(_ previous: Data?, _ offered: Data?, replacement: Data? = nil) -> CameraReconnect.Hotspot {
    CameraReconnect.hotspot(preference: nil, previous: previous, offered: offered,
                             firstSelection: false, confirmedReplacement: replacement)
  }
  #expect(policy(nil, nil) == .temporary)
  #expect(policy(nil, pin) == .temporary)
  #expect(policy(pin, nil) == .temporary)
  #expect(policy(Data(), Data()) == .temporary)
  #expect(policy(pin, other) == .temporary)
  #expect(policy(pin, other, replacement: other) == .temporary)
  #expect(policy(pin, other, replacement: pin) == .provisional)
}

@Test func onlyVerifiedBindingsReconnectByDefault() {
  func mode(_ preference: Bool?, bound: Bool = true, select: Bool = false,
            stopped: Bool = false, active: Bool = true) -> CameraReconnect.Discovery {
    CameraReconnect.discovery(autoReconnect: preference, hasBinding: bound, needsSelection: select,
                              userStopped: stopped, active: active)
  }
  #expect(mode(nil) == .reconnect)
  #expect(mode(nil, bound: false) == .listOnly)
  #expect(mode(false) == .listOnly)
  for preference: Bool? in [nil, true, false] {
    #expect(mode(preference, select: true) == .listOnly)
    #expect(mode(preference, active: false) == .paused)
    #expect(mode(preference, stopped: true) == .paused)
    #expect(mode(preference, bound: false) == .listOnly)
  }
}

@Test func temporaryWiFiCanStillReconnectAndSavingDoesNotSelectAPeer() {
  let pin = Data(repeating: 7, count: 32)
  for automatic in [false, true] {
    for remember in [false, true] {
      let mode = CameraReconnect.discovery(autoReconnect: automatic, hasBinding: true,
        needsSelection: false, userStopped: false, active: true)
      let network = CameraReconnect.hotspot(preference: remember, previous: pin, offered: pin,
        firstSelection: false, confirmedReplacement: nil)
      #expect(mode == (automatic ? .reconnect : .listOnly))
      #expect(network == (remember ? .verified : .temporary))
    }
  }
}

@Test func verifiedRenewalOnlyRemovesIdleTime() {
  func timing(auto: Bool = true, retry: Bool = false, credentials: Bool = true,
              bound: Bool = true, remember: Bool = true, slow: Bool = false) -> CameraReconnect.Timing {
    .init(automatic: auto, alreadyRetried: retry, credentialMatches: credentials, sameLeaf: false,
          boundGrant: bound, remember: remember, slowJoin: slow, slowGallery: slow,
          verifiedAccessoryRenewal: true)
  }
  let renewed = timing()
  #expect(renewed.fastJoin && renewed.fastGallery && !renewed.canRecoverRoute)
  for t in [timing(auto: false), timing(retry: true), timing(credentials: false),
            timing(bound: false), timing(remember: false), timing(slow: true)] {
    #expect(!t.fastJoin && !t.fastGallery && !t.canRecoverRoute)
  }
}

@Test func onlyExactCameraRouteCanShortenSecondSampleDelay() {
  typealias Window = CameraReconnect.Timing
  for fast in [false, true] {
    for match in [false, true] {
      for camera in [false, true] {
        let delay = Window.routeDelay(fast: fast, matchingSSID: match, cameraGateway: camera)
        #expect(delay == .milliseconds(fast && match && camera ? 80 : 250))
      }
    }
  }
  #expect(Window.joinDelay(fast: false) == .seconds(2))
  #expect(Window.galleryDelay(fast: false) == .seconds(3))
  #expect(Window.joinDelay(fast: true) > .zero)
  #expect(Window.galleryDelay(fast: true) > .zero)
}
