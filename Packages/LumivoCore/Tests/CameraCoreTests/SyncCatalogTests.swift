import CameraCore
import Foundation
import Testing

private let fixture = URL(fileURLWithPath: "/fixture")
private func image(_ id: String, _ filename: String, _ timestamp: String) -> CameraAsset {
  CameraAsset(id: id, filename: filename, captured: timestamp, resources: [
    RemoteResource(fixture, .thumbnail, 10, ""),
    RemoteResource(fixture, .preview, 100, ""),
    RemoteResource(fixture, .originalJPEG, 400, ""),
    RemoteResource(fixture, .originalRAW, 500, ""),
  ])
}

@Test func recursiveDirectoriesAreBoundedAndEachOriginalIsIndependent() throws {
  let a = image("a", "DCIM/100/A.JPG", "2026:10:23 07:45:10")
  let b = image("b", "DCIM/1000/B.JPG", "2026-10-22T10:00:00Z")
  let c = image("c", "../bad/../../C.JPG", "invalid")
  let catalog = MediaItem.catalog([a,b,a,c])
  #expect(catalog.count == 6)
  #expect(SourceDirectory(catalog).folders.map(\.name) == ["DCIM"])
  #expect(SourceDirectory(catalog).media.map(\.fileName) == ["C.JPG", "C.rw2"])
  let dcim = SourceDirectory(catalog, path: "DCIM")
  #expect(dcim.folders.map(\.name) == ["100","1000"])
  #expect(dcim.recursive.count == 4)
  #expect(SourceDirectory(catalog, path: "DCIM/100").recursive.map(\.relativePath) ==
            ["DCIM/100/A.JPG", "DCIM/100/A.rw2"])
  #expect(MediaItem.ordered(dcim.recursive + dcim.recursive).map(\.asset.id) == ["b","b","a","a"])
}

@Test func localMidnightIsNotARollingDay() throws {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = try #require(TimeZone(secondsFromGMT: 28800))
  let today = try #require(CaptureTime.parse("2026:12:01 00:00:00", calendar: calendar))
  let before = try #require(CaptureTime.parse("20261130235959999", calendar: calendar))
  #expect(before < calendar.startOfDay(for: today))
  #expect(CaptureTime.parse("2026-11-30T16:00:00Z") == today)
  #expect(CaptureTime.parse("2026-12-01 00:00:00.021", calendar: calendar)! > today)
  #expect(CaptureTime.parse("2026:02:29 00:00:00") == nil)
  #expect(CaptureTime.parse("") == nil)
}

@Test func targetIdentitySeparatesNewMediaAndBlocksUncertainReplays() throws {
  let old = CameraSessionInfo(id: "A", model: "Demo", firmware: "", scope: "old")
  let new = CameraSessionInfo(id: "A", model: "Demo", firmware: "", scope: "new")
  let a = image("1","DCIM/P.JPG","20261201104500")
  let jpeg = a.originals[0], raw = a.originals[1]
  var x = Item(job: UUID(), session: old, asset: a, resource: jpeg, destination: .photos)
  x.targetID = "first"
  x.state = .completed
  func index(_ target: String, newOnly: Bool = true) -> ImportIndex {
    ImportIndex([x], session: new, destination: .photos, onlyNew: newOnly, targetID: target)
  }
  #expect(index("first").excludes(a, jpeg))
  #expect(!index("first").excludes(a, raw))
  #expect(!index("other").excludes(a, jpeg))
  #expect(!index("first", newOnly: false).excludes(a, jpeg))
  #expect(!index("first").excludes(image("1","Else/P.JPG",a.captured), jpeg))
  #expect(!index("first").excludes(a, RemoteResource(fixture, .originalJPEG, 401, "")))
  #expect(!index("first").excludes(a, RemoteResource(fixture, .originalJPEG, nil, "")))
  x.state = .importUnknown
  #expect(index("first", newOnly: false).excludes(a, jpeg))
  #expect(index("other", newOnly: false).excludes(a, jpeg))
}

@Test func currentDirectoryExcludesChildrenParentsAndSiblings() {
  let files = MediaItem.catalog(["A", "100/B", "100/child/C", "101/D", "1000/E"].map {
    image($0, "DCIM/" + $0 + ".JPG", "20261201104500")
  })
  let current = SourceDirectory(files, path: "DCIM/100")
  #expect(current.folders.map(\.name) == ["child"])
  #expect(current.media.map(\.relativePath) == ["DCIM/100/B.JPG", "DCIM/100/B.rw2"])
  #expect(SourceDirectory(files, path: "DCIM/102").media.isEmpty)
}

@Test func summaryAndResumeRespectCamSyncTargetsAndBatches() {
  let session = CameraSessionInfo(id: "A", model: "test", firmware: "", scope: "1")
  let asset = image("1", "A.JPG", "20261201104500")
  func job(_ target: String?, _ stage: Stage, batch: UUID = UUID()) -> Item {
    var item = Item(job: batch, session: session, asset: asset, resource: asset.originals[0], destination: .photos)
    item.targetID = target
    item.state = stage
    return item
  }
  let old = job(nil, .completed)
  let one = job("photos:a", .completed), two = job("photos:b", .completed)
  #expect(SyncHistory.savedCount([one, old, one, two, job("photos:c", .importUnknown)]) == 2)
  #expect(SyncHistory.savedCount([old, old]) == 1)
  let batch = UUID()
  let a = job("photos:a", .paused)
  let b = job("photos:b", .readyToImport, batch: batch)
  let c = job("photos:b", .queued, batch: batch)
  let list = [a, b, c, job("photos:c", .importing), job("photos:c", .importUnknown), two]
  #expect(SyncHistory.lastPendingBatch(list).map(\.id) == [b.id, c.id])
  let scoped = SyncHistory.lastPendingBatch(list) { $0.id == a.id || $0.state == .completed }
  #expect(scoped.map(\.id) == [a.id])
}

private let countSession = CameraSessionInfo(id: "camera", model: "DC-S9", firmware: "", scope: "test")
private func countAssets(_ total: Int) -> [CameraAsset] {
  (1...total).reversed().map { i in
    let name = String(format: "140%04d", i)
    return image("0" + name, "P" + name + ".JPG", "2026-12-01T00:00:00Z")
  }
}
private func counter(_ n: Int, _ saved: Data? = nil, start: Int = 2000, history: [Item] = [],
                     target: String? = "photos") throws -> LabCountIndex {
  let index = LabCountIndex(number: 140, end: start + n, total: n, saved: saved,
    session: countSession, history: history, destination: .photos, target: target,
    hash: { bytes in
      // A deterministic stand-in for the platform digest in test fixtures only.
      var output = [UInt8](repeating: 0, count: 32)
      for (n, byte) in bytes.enumerated() { output[n % 32] &+= byte }
      return Data(output)
    })
  return try #require(index)
}

@Test func countHintReconcilesAppendsPairsAndCurrentReceipts() throws {
  let files = countAssets(28)
  var scan = try counter(25)
  scan.append(files.dropFirst(3))
  let saved = try #require(scan.completedSnapshot())
  let data = String(decoding: saved, as: UTF8.self)
  #expect(!data.contains(".JPG") && !data.contains("/fixture") && !data.contains("2026-"))
  let a = files[18]
  var record = Item(job: UUID(), session: countSession, asset: a, resource: a.originals[0], destination: .photos)
  record.targetID = "photos"
  record.state = .completed
  for target in ["photos", "different"] {
    var live = try counter(28, saved, history: [record,record], target: target)
    live.append(files.prefix(6))
    #expect(live.estimate == nil)
    live.append(files[6..<20])
    let count = try #require(live.estimate)
    #expect(count.count(.originalRAW, onlyNew: true) == 28)
    #expect(count.count(.originalJPEG, onlyNew: true) == (target == "photos" ? 27 : 28))
    #expect(live.verified.count() == 40)
    #expect(live.completedSnapshot() == nil)
    live.append(files.dropFirst(20))
    #expect(live.estimate == nil)
    #expect(live.verified.count(onlyNew: true) == count.count(onlyNew: true))
  }
}

@Test func countHintNeverSurvivesMismatchCorruptionOrShrink() throws {
  let files = countAssets(50)
  var scan = try counter(50)
  scan.append(files[...])
  let saved = try #require(scan.completedSnapshot())
  for var invalid in [try counter(50, saved, start: 1999), try counter(49, saved),
                      try counter(50, Data(saved.prefix(70)))] {
    invalid.append(files.prefix(20))
    #expect(invalid.estimate == nil)
    #expect(invalid.completedSnapshot() == nil)
  }
  var live = try counter(50, saved)
  live.append(files.prefix(20))
  #expect(live.estimate?.count(onlyNew: true) == 100)
  live.append([image(files[20].id, files[20].filename, "changed")][...])
  #expect(live.estimate == nil)
  #expect(live.verified.count() == 42)
  live.append([image("01500001", "P1500001.JPG", "other")][...])
  live.append(files.dropFirst(22))
  #expect(live.completedSnapshot() == nil)
}
