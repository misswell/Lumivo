import CameraCore
import Foundation
import Testing

@Test func cameraRejectionIsDistinctFromTransportSuccess() throws {
  let body = LabResponse()
  let data = Data(#"{"Header":{"ResponseCode":403},"Data":{"Count":0}}"#.utf8)
  try body.start(.init(200, length: Int64(data.count)))
  try body.write(data.prefix(8))
  try body.write(data.dropFirst(8))
  #expect(throws: LabResponseError.rejected(403)) { _ = try body.json() }
  #expect(throws: Fault.denied) { try LabResponse().start(.init(401)) }
  #expect(throws: Fault.limit) { try LabResponse().start(.init(200, length: 2_097_153)) }
  let accepted = LabResponse()
  try accepted.start(.init(200))
  try accepted.write(Data(#"{"Header":{"ResponseCode":0},"Data":{"Count":42}}"#.utf8))
  #expect(try accepted.json()["Count"] as? Int == 42)
}

private final class MediaSink: Sink, @unchecked Sendable {
  var reply: Reply?
  var chunks = [Data]()
  func start(_ response: Reply) { reply = response }
  func write(_ data: Data) { chunks.append(data) }
}

@Test func labMediaStreamsChunksAndRejectsShortOrWrongBodies() throws {
  let sink = MediaSink()
  let stream = LabResponse(media: sink)
  #expect(throws: Fault.malformed) {
    try LabResponse(media: sink).start(.init(200, mime: "application/json"))
  }
  #expect(sink.reply == nil)
  try stream.start(.init(200, length: 6, mime: "image/jpeg", etag: "\"unused\""))
  #expect(sink.reply?.etag == nil)
  try stream.write(Data([255, 216, 255]))
  #expect(sink.chunks.count == 1)
  #expect(throws: Fault.integrity) { try stream.finish() }
  #expect(throws: Fault.integrity) { try stream.write(Data(count: 4)) }
  try stream.write(Data(count: 3))
  try stream.finish()
  #expect(sink.chunks.count == 2)
}

@Test func invalidLabPageDoesNotPolluteCatalog() throws {
  let host = "192.168.54.1"
  let a: [String: Any] = [
    "ImageId": "a", "Type": 3, "OriginalFileName": "../A.JPG",
    "Size": Int64(321), "RawSize": Int64(1234),
  ]
  let b: [String: Any] = ["ImageId": "b", "Type": 4, "FileName": "B.MOV"]
  var catalog = LabCatalog()
  #expect(throws: Fault.changed) { _ = try catalog.append([a, a], host: host) }
  #expect(throws: Fault.changed) { _ = try catalog.resource(assetID: "a", variant: .thumbnail) }
  let page = try catalog.append([a, b], host: host)
  #expect(page.map(\.id) == ["b", "a"])
  #expect(page[1].filename == "A.JPG")
  #expect(page[1].originals.map(\.size) == [321, 1234])
  let thumb = try catalog.resource(assetID: "a", variant: .thumbnail)
  #expect(catalog.request(for: thumb)?.2 == 1)
  #expect(catalog.request(for: RemoteResource(thumb.url, .originalJPEG, nil, "")) == nil)
  #expect(LabCatalog().request(for: thumb) == nil)
  let unknown = try catalog.append([["ImageId": "c", "Type": 99]], host: host)
  #expect(unknown[0].originals.isEmpty)
  #expect(throws: Fault.malformed) {
    _ = try catalog.append([["ImageId": "d", "Type": 3, "Size": Int64.max]], host: host)
  }
}

@Test func labUnknownLengthCannotExceedLimit() throws {
  let body = LabResponse()
  try body.start(.init(200))
  try body.write(Data(count: 2_097_152))
  #expect(throws: Fault.limit) { try body.write(Data(count: 1)) }
}

@Test func galleryWindowsKeepTheNextUnreadRowAcrossScanAndCancellation() throws {
  var remaining = 5_047
  var result = [Int]()
  var pages = 0
  while remaining > 0 {
    let limit = [0, 3].contains(pages) ? LabCatalog.browseLimit : LabCatalog.scanLimit
    let window = try LabCatalog.window(remaining: remaining, limit: limit)
    result.append(contentsOf: window.reversed())
    remaining = window.lowerBound
    pages += 1
  }
  #expect(result == Array((0..<5_047).reversed()))
  #expect(pages == 103)
  #expect(try LabCatalog.window(remaining: 110, limit: 500) == 60..<110)
  #expect(try LabCatalog.window(remaining: 110, limit: 20) == 90..<110)
  #expect(throws: Fault.limit) { _ = try LabCatalog.window(remaining: 0, limit: 20) }
  #expect(throws: Fault.limit) { _ = try LabCatalog.window(remaining: 20, limit: 0) }
}

@Test func scanPageValidatesEveryRowBeforePublishingAnyOriginal() throws {
  let host = "192.168.54.1"
  var catalog = LabCatalog()
  let rows: [[String: Any]] = (0..<LabCatalog.scanLimit).map { ["ImageId": String($0), "Type": 3] }
  var invalid = rows
  invalid[invalid.count - 1] = invalid[0]
  #expect(throws: Fault.changed) { _ = try catalog.append(invalid, host: host) }
  #expect(throws: Fault.limit) { _ = try catalog.append(rows + [rows[0]], host: host) }
  let page = try catalog.append(rows, host: host)
  #expect(page.count == LabCatalog.scanLimit)
  #expect(page.first?.id == "49")
  #expect(page.last?.id == "0")
  #expect(MediaItem.catalog(page).count == 2 * page.count)
  #expect(throws: Fault.changed) { _ = try catalog.append([rows[0]], host: host) }
}

@Test func folderNumberRequiresFilenameAndGalleryIDToAgree() {
  #expect(LabFolder.number(id: "01234567", filename: "P1234567.JPG") == 123)
  #expect(LabFolder.number(["ImageId": "01000001", "OriginalFileName": "_1000001.RW2"]) == 100)
  #expect(LabFolder.number(["ImageId": "09999999", "FileName": "P9999999.MOV"]) == 999)
  #expect(LabFolder.number(id: "01234567", filename: "P1244567.JPG") == nil)
  #expect(LabFolder.number(id: "01234567", filename: "ABC34567.JPG") == nil)
  #expect(LabFolder.number(id: "01000000", filename: "P1000000.JPG") == nil)
  #expect(LabFolder.number(id: "00990001", filename: "P0990001.JPG") == nil)
  #expect(LabFolder.number(id: "11234567", filename: "P1234567.JPG") == nil)
}

@Test func locateCurrentFolderWithoutPagingThroughOtherFolders() throws {
  for start in [0, 9, 18_673] {
    for count in [1, 10, 19, 20, 21, 237, 999, 1_000, 1_001] {
      let end = start + count
      func folder(_ index: Int) -> Int? { index >= start ? 132 : 131 }
      let tail = (max(0, end - 20)..<end).map(folder)
      var search = try #require(LabFolder.Search(end: end, tail: tail))
      var probes = Set<Int>()
      while let index = search.probe {
        try #require(probes.insert(index).inserted)
        #expect(index >= max(0, end - 1_001) && index < end - tail.count)
        #expect(search.range == nil)
        search.observe(folder(index))
      }
      #expect(probes.count <= 11)
      if count <= 1_000 {
        #expect(search.range == start..<end)
        #expect(search.precedingNumber == (start == 0 ? nil : 131))
      } else {
        #expect(search.range == nil)
      }
    }
  }
}

@Test func uncertainGalleryNeverExpandsToTheEntireCard() throws {
  #expect(LabFolder.Search(end: 0, tail: []) == nil)
  #expect(LabFolder.Search(end: 4_000, tail: [120, nil]) == nil)
  #expect(LabFolder.Search(end: 4_000, tail: [nil, 120]) == nil)
  #expect(LabFolder.Search(end: 4_000, tail: [120, 119, 120]) == nil)
  var search = try #require(LabFolder.Search(end: 4_000, tail: [120, 120]))
  search.observe(nil)
  #expect(search.probe == nil)
  #expect(search.range == nil)
}

@Test func rootDiscoversEveryFolderEvenWithNumberingGapsAndDeletions() throws {
  let groups = [(100, 1), (101, 347), (109, 999), (121, 5), (138, 1000), (139, 1000), (140, 681)]
  let rows = groups.flatMap { Array(repeating: $0.0, count: $0.1) }
  var directory = LabFolder.Directory()
  let active = try directory.record(rows.count - 681..<rows.count, number: 140, preceding: 139)
  var probes = 0
  while var search = try directory.nextSearch() {
    var batch = 0
    while let index = search.probe {
      search.observe(rows[index])
      probes += 1
      batch += 1
    }
    let range = try #require(search.range)
    if range.count == 1000 { #expect(batch == 2) }
    try directory.record(range, number: search.number, preceding: search.precedingNumber)
  }
  #expect(directory.isComplete)
  #expect(directory.entries.compactMap(\.number) == groups.map(\.0))
  #expect(directory.entries.last == active)
  #expect(probes <= 11 * (groups.count - 1))
  let entries = directory.entries
  try directory.record(rows.count - 681..<rows.count, number: 140, preceding: 139)
  #expect(directory.entries == entries)
  #expect(try directory.nextSearch() == nil)
}

@Test func cancelledOrInconsistentRootLookupPreservesKnownFolders() throws {
  var directory = LabFolder.Directory()
  try directory.record(1800..<2000, number: 140, preceding: 139)
  let saved = directory.entries
  var interrupted = try #require(try directory.nextSearch())
  interrupted.observe(138)
  #expect(interrupted.range == nil)
  #expect(directory.entries == saved)
  #expect(try directory.nextSearch()?.end == 1800)
  #expect(throws: Fault.changed) { try directory.record(1000..<1800, number: 139, preceding: 140) }
  #expect(throws: Fault.changed) { try directory.record(1799..<2000, number: 140, preceding: 139) }
  #expect(directory.entries == saved)
  try directory.record(1000..<1800, number: 139, preceding: 138)
  try directory.record(0..<1000, number: 138, preceding: nil)
  #expect(directory.isComplete)
}

@Test func directoryWindowsCoverEveryPossibleBoundary() throws {
  for start in [0, 1, 17, 18_673] {
    for count in 1...1001 {
      let end = start + count
      var search = try #require(LabFolder.Search(end: end, tail: [140]))
      var calls = 0
      while let window = search.boundaryWindow {
        try #require(window.lowerBound >= 0 && window.upperBound < end && (1...17).contains(window.count))
        try #require(calls < 10)
        search.observeBoundary(window.map { $0 >= start ? 140 : 137 })
        calls += 1
      }
      if count <= 1000 {
        #expect(search.range == start..<end)
        #expect(search.precedingNumber == (start > 0 ? 137 : nil))
        if count >= 985 { #expect(calls == 1) }
      } else {
        #expect(search.range == nil)
      }
    }
  }
}

@Test func cachedFolderCannotChangeTheLiveBounds() throws {
  var search = try #require(LabFolder.Search(end: 19673, tail: Array(repeating: 140, count: 20)))
  #expect(search.hintWindow(start: 18992) == 18991..<18993)
  #expect(search.hintWindow(start: 18672) == nil)
  #expect(search.hintWindow(start: 19673) == nil)
  let inside = search.confirm(start: 18992, values: [140, 140])
  #expect(!inside)
  let unknown = search.confirm(start: 18992, values: [nil, 140])
  #expect(!unknown)
  let wrong = search.confirm(start: 18992, values: [138, 139])
  #expect(!wrong)
  #expect(search.range == nil)
  let confirmed = search.confirm(start: 18992, values: [139, 140])
  #expect(confirmed)
  #expect(search.range == 18992..<19673)
  #expect(search.precedingNumber == 139)
  var malformed = try #require(LabFolder.Search(end: 1300, tail: [130]))
  malformed.observeBoundary([130])
  #expect(!malformed.valid)
  var mixed = try #require(LabFolder.Search(end: 1300, tail: [130]))
  mixed.observeBoundary([129, 130, 129] + Array(repeating: 130, count: 14))
  #expect(!mixed.valid)
}

@Test func cachedRootValidatesBothEndsAndJoinsFreshFolders() throws {
  // Synthetic 19,673-row card. The two short folders are deliberately not
  // multiples of 1,000. No camera names, metadata, or photos are fixtures.
  let rows = (121...140).flatMap { number in
    Array(repeating: number, count: number == 140 ? 681 : [127, 137].contains(number) ? 996 : 1000)
  }
  var fresh = LabFolder.Directory()
  try fresh.record(18992..<19673, number: 140, preceding: 139)
  let head = Data(repeating: 1, count: 32), tail = Data(repeating: 2, count: 32)
  #expect(LabFolder.Snapshot(directory: fresh, first: head, last: tail) == nil)
  var directory = fresh
  var requests = 0, samples = 0
  while var search = try directory.nextSearch() {
    while let window = search.boundaryWindow {
      search.observeBoundary(window.map { rows[$0] })
      requests += 1
      samples += window.count
    }
    try directory.record(try #require(search.range), number: search.number, preceding: search.precedingNumber)
  }
  #expect(requests == 19)
  #expect(samples <= 19 * 17)
  #expect(directory.entries.compactMap(\.number) == Array(121...140))
  let original = try #require(LabFolder.Snapshot(directory: directory, first: head, last: tail))
  let data = try JSONEncoder().encode(original)
  let saved = try JSONDecoder().decode(LabFolder.Snapshot.self, from: data)
  #expect(saved.total == 19673)
  #expect(saved.suggestedStart(end: 19673, number: 140, tail: tail) == 18992)
  #expect(saved.suggestedStart(end: 19673, number: 140, tail: head) == nil)
  #expect(saved.restoring(fresh, head: tail, oldTail: tail) == nil)
  #expect(saved.restoring(fresh, head: head, oldTail: head) == nil)
  let restored = try #require(saved.restoring(fresh, head: head, oldTail: tail))
  #expect(restored.entries == directory.entries)
  #expect(try restored.nextSearch() == nil)
  var appended = LabFolder.Directory()
  try appended.record(18992..<19678, number: 140, preceding: 139)
  #expect(saved.restoring(appended, head: head, oldTail: tail)?.entries.last?.id == 19678)
  var rolled = LabFolder.Directory()
  try rolled.record(19673..<19680, number: 142, preceding: 140)
  #expect(saved.restoring(rolled, head: head, oldTail: tail)?.entries.count == 21)
  var deleted = LabFolder.Directory()
  try deleted.record(18990..<19671, number: 140, preceding: 139)
  #expect(saved.restoring(deleted, head: head, oldTail: tail) == nil)
  var changed = LabFolder.Directory()
  try changed.record(18991..<19673, number: 140, preceding: 139)
  #expect(saved.restoring(changed, head: head, oldTail: tail) == nil)
  var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
  object["entries"] = [["id": Int.max, "number": 100]]
  let invalid = try JSONDecoder().decode(LabFolder.Snapshot.self, from: JSONSerialization.data(withJSONObject: object))
  #expect(invalid.total == nil)
  #expect(invalid.restoring(fresh, head: head, oldTail: tail) == nil)
}
