@testable import CameraCore
import Foundation
import Testing

private actor RequestOrder {
  var delivered: [Int] = []
  func record(_ value: Int) { delivered.append(value) }
}

@Test func cameraPrioritizesNavigationAndOriginalsOverQueuedThumbnails() async throws {
  let gate = Gate()
  let order = RequestOrder()
  let started = AsyncStream<Void>.makeStream()
  let release = AsyncStream<Void>.makeStream()
  let first = Task {
    try await gate.run(thumbnail: true) {
      started.continuation.finish()
      for await _ in release.stream {}
      await order.record(0)
    }
  }
  for await _ in started.stream {}
  defer { release.continuation.finish() }
  var pending: [Task<Void, Error>] = []
  for id in 1...5 {
    pending.append(Task {
      try await gate.run(file: id == 4, thumbnail: id != 3 && id != 4) { await order.record(id) }
    })
    let deadline = ContinuousClock.now + .seconds(3)
    while await gate.queuedCount < id, ContinuousClock.now < deadline { await Task.yield() }
    try #require(await gate.queuedCount == id)
  }
  pending[1].cancel()
  #expect(await order.delivered.isEmpty)
  release.continuation.finish()
  try await first.value
  for (i, task) in pending.enumerated() {
    do { try await task.value; #expect(i != 1) }
    catch is CancellationError { #expect(i == 1) }
  }
  #expect(await order.delivered == [0, 3, 4, 1, 5])
  #expect(await gate.queuedCount == 0)
}

@Test func displayCacheRequiresIndependentLiveMetadataAndNeverKeysAnOriginal() throws {
  func identity(_ scope: String, device: String = "lab:one", folder: Int? = 140,
                name: String = "P1400681.JPG", captured: String = "2026-12-27T08:12:33Z",
                size: Int64? = 100, variant: ResourceVariant = .thumbnail, large: Bool = false) throws -> Data {
    let source = RemoteResource(URL(fileURLWithPath: "/" + scope), .originalJPEG, size, "image/jpeg")
    let asset = CameraAsset(id: "01400681", filename: name, captured: captured, resources: [source])
    let session = CameraSessionInfo(id: device, model: "test", firmware: "1", scope: scope)
    return try asset.pictureIdentity(session: session, folder: folder, variant: variant, large: large)
  }
  let first = try identity("old")
  #expect(try identity("new") == first)
  #expect(try identity("new", device: "lab:other") != first)
  #expect(try identity("new", size: 101) != first)
  #expect(try identity("new", captured: "2026-12-28T08:12:33Z") != first)
  #expect(try identity("new", variant: .preview) != first)
  #expect(try identity("new", large: true) != first)
  #expect(try identity("new", size: nil) != identity("old", size: nil))
  #expect(try identity("new", captured: "") != identity("old", captured: ""))
  #expect(try identity("new", folder: nil) != identity("old", folder: nil))
  #expect(try identity("new", name: "P1400682.JPG") != identity("old", name: "P1400682.JPG"))
  #expect(try identity("new", device: "other") != identity("old", device: "other"))
  #expect(throws: Fault.invalidInput) { try identity("new", variant: .originalJPEG) }
}

@Test func counterHintIsVerifiedAndFallsBackOnMissingFiles() throws {
  let row = ["ImageId": "01400681", "FileName": "P1400681.JPG"]
  let hint = try #require(LabFolder.startHint(end: 19_673, last: row))
  #expect(hint == 18_992)
  #expect(LabFolder.startHint(end: 680, last: row) == nil)
  #expect(LabFolder.startHint(end: 19_673, last: ["ImageId": "01400681", "FileName": "P1390681.JPG"]) == nil)
  let tail = [Int?](repeating: 140, count: 20)
  var same = try #require(LabFolder.Search(end: 19_673, tail: tail))
  #expect(same.hintWindow(start: hint) == (hint - 1)..<(hint + 1))
  let mismatched = same.confirmHint(start: hint, values: [138, 140], previous: 139)
  #expect(!mismatched)
  #expect(same.range == nil)
  let verified = same.confirmHint(start: hint, values: [139, 140], previous: 139)
  #expect(verified)
  #expect(same.range == hint..<19_673)
  var shifted = try #require(LabFolder.Search(end: 19_673, tail: tail))
  let stale = shifted.confirm(start: hint, values: [139, 139])
  #expect(!stale)
  let actual = hint + 25
  while let window = shifted.boundaryWindow {
    shifted.observeBoundary(window.map { $0 < actual ? 139 : 140 })
  }
  #expect(shifted.range == actual..<19_673)
}

@Test func folderCachesOnlyItsOwnUnsyncedFiles() {
  let file = RemoteResource(URL(fileURLWithPath: "/image"), .originalJPEG, 25, "")
  let assets = (0..<1000).map { CameraAsset(id: "\($0)", filename: "P\($0).JPG", resources: [file]) }
  var catalog = MediaItem.catalog(assets)
  let original = SourceDirectory(catalog)
  #expect(original.newMedia.count == 1000)
  catalog[135].synced = true
  let updated = SourceDirectory(catalog)
  #expect(updated.newMedia.count == 999)
  #expect(!updated.newMedia.contains { $0.id == catalog[135].id })
  #expect(updated.recursive.count == 1000 && updated.media.count == 1000)
  #expect(updated.counts.count(.originalJPEG) == 1000)
  #expect(updated.recursiveCounts.count(onlyNew: true) == 999)
  #expect(updated.counts.count(.originalRAW) == 0)
  #expect(original.newMedia.count == 1000)
}

@Test func formatTotalsRespectTheActiveFolderAndSeparateRawPairs() {
  let url = URL(fileURLWithPath: "/test")
  let jpeg = RemoteResource(url, .originalJPEG, 5, "")
  let raw = RemoteResource(url, .originalRAW, 10, "")
  let video = RemoteResource(url, .originalVideo, 20, "")
  var files = MediaItem.catalog([
    CameraAsset(id: "1", filename: "A/P1.JPG", resources: [jpeg, raw]),
    CameraAsset(id: "2", filename: "A/B/P2.MOV", resources: [video]),
    CameraAsset(id: "3", filename: "C/P3.JPG", resources: [jpeg])
  ])
  files[0].synced = true
  let folder = SourceDirectory(files, path: "A")
  #expect(folder.counts.count() == 2)
  #expect(folder.counts.count(.originalJPEG, onlyNew: true) == 0)
  #expect(folder.counts.count(.originalRAW, onlyNew: true) == 1)
  #expect(folder.counts.count(.originalVideo) == 0)
  #expect(folder.recursiveCounts.count() == 3)
  #expect(folder.recursiveCounts.count(.originalJPEG) == 1)
  #expect(folder.recursiveCounts.count(.originalVideo) == 1)
}
