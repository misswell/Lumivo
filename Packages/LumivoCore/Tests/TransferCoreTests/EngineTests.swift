import CameraCore
import CameraSimulator
import Foundation
import Testing
import TransferStore

@testable import TransferCore

@Test func rangeRules() throws {
  let big: Int64 = 4_294_967_312
  #expect(
    try Policy.start(
      .init(206, length: 16, range: "bytes 4294967296-4294967311/4294967312", etag: "\"a\""),
      offset: big - 16, total: big, validator: "\"a\"") == big - 16)
  #expect(try Policy.start(.init(200, length: 12), offset: 6, total: 12, validator: "\"a\"") == 0)
  #expect(
    try Policy.start(
      .init(416, range: "bytes */12", etag: "\"a\""), offset: 12, total: 12, validator: "\"a\"")
      == 12)
  for r in [
    Reply(206, range: "bytes 3-11/12", etag: "\"a\""),
    Reply(206, range: "bytes 6-11/12", etag: "\"b\""),
    Reply(416, range: "bytes */12"), Reply(500), Reply(403),
  ] {
    #expect(throws: Fault.self) { try Policy.start(r, offset: 6, total: 12, validator: "\"a\"") }
  }
}
@Test func diskAndFormat() {
  #expect(throws: Fault.disk) { try checkSpace(20_000_000, 2_000_000, 2_000_000) }
  #expect(throws: Fault.disk) { try checkSpace(Int64.max, Int64.max, Int64.max) }
  #expect(!signature(Data("<html>".utf8), .originalJPEG))
  #expect(!signature(Data([255, 216, 255]), .originalRAW))
}
private actor Output: Exporter {
  var ids = [UUID]()
  let bad: UUID?
  init(bad: UUID? = nil) { self.bad = bad }
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String] {
    if originals.contains(where: { $0.id == bad }) { throw Fault.integrity }
    ids += originals.map(\.id)
    return Dictionary(uniqueKeysWithValues: originals.map { ($0.id, $0.id.uuidString) })
  }
}
@Test func pauseResumeAndDuplicate() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let cam = MockCamera(delay: .milliseconds(15))
  let s = try await cam.connect(to: CameraEndpoint("127.0.0.1"))
  let a = try await cam.listAssets(cursor: nil, limit: 1).assets[0]
  let x = Item(job: UUID(), session: s, asset: a, resource: a.originals[0], destination: .files)
  let db = try Store(root.appendingPathComponent("db"))
  let exporter = Output()
  let engine = Engine(driver: cam, store: db, root: root)
  let t = Task { try await engine.run([x], session: s, exporter: exporter) }
  for _ in 0..<100 where engine.meter.sample().received == 0 {
    try await Task.sleep(for: .milliseconds(5))
  }
  do {
    try await engine.run([x], session: s, exporter: exporter)
    Issue.record("overlap")
  } catch Fault.busy {}
  t.cancel()
  _ = await t.result
  let partial = fileSize(x.path(root, part: true))
  #expect(partial > 0)
  let recovered = try await db.reconcile(root: root)
  try await engine.run(recovered, session: s, exporter: exporter)
  #expect(engine.meter.sample().received + partial == a.originals[0].size)
  #expect(try digest(file: x.path(root)) == digest(file: a.originals[0].url))
  try await engine.run([x], session: s, exporter: exporter)
  #expect(await exporter.ids == [x.id])
}
@Test func isolateFailure() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let cam = MockCamera(delay: .zero)
  let s = try await cam.connect(to: CameraEndpoint("127.0.0.1"))
  let items = try await cam.listAssets(cursor: nil, limit: 9).assets.map {
    Item(job: UUID(), session: s, asset: $0, resource: $0.originals[0], destination: .photos)
  }
  let db = try Store(root.appendingPathComponent("db"))
  let output = Output(bad: items[2].id)
  try await Engine(driver: cam, store: db, root: root).run(items, session: s, exporter: output)
  #expect(await output.ids.count == 8)
  #expect(try await db.all()[2].state == .failed)
}
@Test func fullPageWalk() async throws {
  let camera = MockCamera()
  _ = try await camera.connect(to: CameraEndpoint("127.0.0.1"))
  var cursor: String?
  var ids = Set<String>()
  repeat {
    let page = try await camera.listAssets(cursor: cursor, limit: 50)
    ids.formUnion(page.assets.map(\.id))
    cursor = page.next
  } while cursor != nil
  #expect(ids.count == 1050)
}
@Test func ignoreRangeTruncates() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let path = root.appendingPathComponent("partial")
  try Data(repeating: 42, count: 11).write(to: path)
  let x = Item(
    job: UUID(), session: .init(id: "1", model: "Mock", firmware: "1", scope: "test"),
    asset: .init(id: "a", filename: "a.jpg", resources: []),
    resource: .init(path, .originalJPEG, 4, "image/jpeg"), destination: .files)
  let writer = try Writer(path, x, Meter(), 11, "old")
  defer { try? writer.file.close() }
  try writer.start(Reply(200, length: 4, mime: "image/jpeg"))
  let data = Data([255, 216, 255, 0])
  try writer.write(data)
  try writer.finish()
  #expect(try Data(contentsOf: path) == data)
}

@Test func labOriginalPacketBoundariesAndDigest() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let path = root.appendingPathComponent("lab-part")
  let data = Data([255, 216, 255]) + Data((0..<280_000).map { UInt8(truncatingIfNeeded: $0) })
  let length = Int64(data.count)
  let item = Item(job: UUID(), session: .init(id: "s", model: "Test", firmware: "1", scope: "test"),
                  asset: .init(id: "i", filename: "a.jpg", resources: []),
                  resource: .init(path, .originalJPEG, length, "image/jpeg"), destination: .photos)
  for sizes in [[1, 2, 65533, 65536, 131072], [40000, 40000, 90000], [data.count]] {
    let meter = Meter()
    let writer = try Writer(path, item, meter, 0, nil)
    defer { try? writer.file.close() }
    let response = LabResponse(media: writer)
    try response.start(Reply(200, length: length, mime: "image/jpeg"))
    var i = 0
    for size in sizes {
      try response.write(data[i..<(i + size)])
      i += size
    }
    try response.write(data[i...])
    try response.finish()
    let hash = try writer.finish()
    #expect(try digest(file: path) == hash)
    #expect(try Data(contentsOf: path) == data)
    #expect(meter.sample().received == length && writer.position == length)
  }
}

@Test func labPartialAndOverrunNeverBecomeOriginals() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let path = root.appendingPathComponent("part")
  let item = Item(job: UUID(), session: .init(id: "s", model: "Test", firmware: "1", scope: "test"),
                  asset: .init(id: "i", filename: "a.jpg", resources: []),
                  resource: .init(path, .originalJPEG, 5, "image/jpeg"), destination: .files)
  let writer = try Writer(path, item, Meter(), 0, nil)
  defer { try? writer.file.close() }
  try writer.start(Reply(200, length: 5, mime: "image/jpeg"))
  let partial = Data([255, 216, 255, 1])
  try writer.write(partial)
  #expect(throws: Fault.integrity) { try writer.write(Data([2, 3])) }
  #expect(throws: Fault.transient) { try writer.finish() }
  try writer.flush()
  #expect(try Data(contentsOf: path) == partial)
  try writer.write(Data([2]))
  try writer.flush()
  try writer.file.truncate(atOffset: 4)
  #expect(throws: Fault.integrity) { try writer.finish() }
}

@Test func rejectsInvalidResumeHeaders() throws {
  for tag in ["", "abc", "W/\"abc\"", "\"a\r\nb\"", "\"x\", \"y\""] {
    #expect(Policy.strongTag(tag) == nil)
    #expect(throws: Fault.integrity) {
      try Policy.start(
        Reply(206, length: 1, range: "bytes 3-3/4", etag: tag),
        offset: 3, total: 4, validator: tag)
    }
  }
  #expect(throws: Fault.integrity) {
    try Policy.start(Reply(200, length: -1), offset: 0, total: nil, validator: nil)
  }
}

private actor UncertainPhotos: Exporter {
  let returnsPartialReceipt: Bool
  var calls = 0
  init(_ partial: Bool) { returnsPartialReceipt = partial }
  func save(_ originals: [Item], from root: URL) throws -> [UUID: String] {
    calls += 1
    if returnsPartialReceipt { return [originals[0].id: "confirmed"] }
    throw URLError(.timedOut)
  }
}

@Test(arguments: [true, false])
func uncertainPhotosAreNeverAutomaticallyReplayed(_ partial: Bool) async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let cam = MockCamera(delay: .zero)
  let session = try await cam.connect(to: CameraEndpoint("127.0.0.1"))
  let job = UUID()
  let queue = try await cam.listAssets(cursor: nil, limit: 3).assets.map {
    Item(job: job, session: session, asset: $0, resource: $0.originals[0], destination: .photos)
  }
  let db = try Store(root.appendingPathComponent("db"))
  let output = UncertainPhotos(partial)
  let engine = Engine(driver: cam, store: db, root: root)
  await #expect(throws: (any Error).self) {
    try await engine.run(queue, session: session, exporter: output)
  }
  let saved = try await db.reconcile(root: root)
  #expect(
    saved.map(\.state) == [partial ? .completed : .importUnknown, .importUnknown, .importUnknown])
  try await engine.run(queue, session: session, exporter: output)
  #expect(await output.calls == 1)
}

@Test func pauseDoesNotSubmitWaitingFiles() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let cam = MockCamera(delay: .milliseconds(15))
  let session = try await cam.connect(to: CameraEndpoint("127.0.0.1"))
  let job = UUID()
  let queue = try await cam.listAssets(cursor: nil, limit: 3).assets.map {
    Item(job: job, session: session, asset: $0, resource: $0.originals[0], destination: .files)
  }
  let store = try Store(root.appendingPathComponent("db"))
  let exporter = Output()
  let engine = Engine(driver: cam, store: store, root: root)
  let task = Task { try await engine.run(queue, session: session, exporter: exporter) }
  for _ in 0..<500 {
    if engine.meter.sample().active == queue[1].id { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  task.cancel()
  _ = await task.result
  #expect(await exporter.ids.isEmpty)
  #expect(try await store.item(queue[0].id)?.state == .readyToImport)
  try await engine.run(queue, session: session, exporter: exporter)
  #expect(await exporter.ids == queue.map(\.id))
}

private actor PendingAuthorization: Exporter {
  private(set) var waiting = false
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String] {
    waiting = true
    // The permission prompt can finish normally even after cancellation.
    try? await Task.sleep(for: .seconds(10))
    try ExportPreflight.check(free: .max, sizes: originals.map(\.done))
    Issue.record("A cancelled request reached the submission step")
    return [:]
  }
}

@Test func pauseDuringAuthorizationKeepsVerifiedOriginal() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let camera = MockCamera(delay: .zero)
  let session = try await camera.connect(to: CameraEndpoint("127.0.0.1"))
  let asset = try await camera.listAssets(cursor: nil, limit: 1).assets[0]
  let item = Item(
    job: UUID(), session: session, asset: asset, resource: asset.originals[0], destination: .photos)
  let store = try Store(root.appendingPathComponent("db"))
  let pending = PendingAuthorization()
  let engine = Engine(driver: camera, store: store, root: root)
  let run = Task { try await engine.run([item], session: session, exporter: pending) }
  for _ in 0..<500 {
    if await pending.waiting { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(await pending.waiting)
  run.cancel()
  await #expect(throws: CancellationError.self) { try await run.value }
  #expect(try await store.item(item.id)?.state == .readyToImport)
  let output = Output()
  try await engine.run([item], session: session, exporter: output)
  #expect(engine.meter.sample().received == 0)
  #expect(await output.ids == [item.id])
}

private struct FullDestination: Exporter {
  func save(_ originals: [Item], from root: URL) throws -> [UUID: String] {
    try ExportPreflight.check(free: 16_777_216 + originals[0].done, sizes: originals.map(\.done))
    Issue.record("Space for one item cannot cover the entire batch")
    return [:]
  }
}

@Test func fullDestinationAndTamperedStagingNeverSubmit() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let camera = MockCamera(delay: .zero)
  let session = try await camera.connect(to: CameraEndpoint("127.0.0.1"))
  let items = try await camera.listAssets(cursor: nil, limit: 2).assets.map {
    Item(job: UUID(), session: session, asset: $0, resource: $0.originals[0], destination: .photos)
  }
  let store = try Store(root.appendingPathComponent("db"))
  let engine = Engine(driver: camera, store: store, root: root)
  await #expect(throws: Fault.disk) {
    try await engine.run(items, session: session, exporter: FullDestination())
  }
  #expect(
    try await store.all().allSatisfy { $0.state == .paused && $0.error == Fault.disk.rawValue })
  let output = Output()
  let other = CameraSessionInfo(id: "other", model: "Mock", firmware: "1", scope: session.scope)
  await #expect(throws: Fault.changed) {
    try await engine.run(items, session: other, exporter: output)
  }
  let file = items[0].path(root)
  let corrupt = Data(repeating: 0, count: Int(fileSize(file)))
  try corrupt.write(to: file)
  await #expect(throws: Fault.integrity) {
    try await engine.run(items, session: session, exporter: output)
  }
  #expect(try Data(contentsOf: file) == corrupt)
  #expect(try await store.item(items[0].id)?.state == .failed)
  #expect(await output.ids.isEmpty)
}

private actor FolderOutput: Exporter {
  let folder: URL
  var submitted: [String] = []
  init(_ folder: URL) { self.folder = folder }
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String] {
    guard originals.count == 1, let item = originals.first else { throw Fault.invalidInput }
    submitted.append(item.filename)
    return [item.id: try FileCommit(item: item, root: root, folder: folder).save()]
  }
}

@Test func serialCameraToJournaledFolder() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let target = root.appendingPathComponent("files")
  try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let camera = MockCamera(count: 9, delay: .zero)
  let session = try await camera.connect(to: CameraEndpoint("127.0.0.1"))
  let assets = try await camera.listAssets(cursor: nil, limit: 9).assets
  let job = UUID()
  let queue = MediaItem.ordered(MediaItem.catalog(assets)).map { file in
    var item = Item(job: job, session: session, asset: file.asset, resource: file.resource, destination: .files)
    item.targetID = "folder"
    item.verifyAfterCopy = true
    return item
  }
  let db = try Store(root.appendingPathComponent("history.sqlite"))
  let engine = Engine(driver: camera, store: db, root: root)
  let exporter = FolderOutput(target)
  try await engine.run(queue, session: session, exporter: exporter, pipeline: true)
  try await engine.run(queue, session: session, exporter: exporter, pipeline: true)
  #expect(await exporter.submitted.count == 9)
  let results = try await db.all()
  #expect(results.map(\.remote) == (0...8).reversed().map(String.init))
  for item in results {
    #expect(item.state == .completed)
    #expect(item.photoID == nil)
    let name = try #require(item.fileReceipt)
    #expect(name == item.filename)
    #expect(try digest(file: target.appendingPathComponent(name)) == item.sha)
  }
}

@Test func damagedNetworkCheckpointRestartsWithoutLosingOldBytes() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let camera = MockCamera(count: 1, delay: .zero)
  let session = try await camera.connect(to: CameraEndpoint("127.0.0.1"))
  let asset = try await camera.listAssets(cursor: nil, limit: 1).assets[0]
  let resource = asset.originals[0]
  var item = Item(job: UUID(), session: session, asset: asset, resource: resource, destination: .files)
  let part = item.path(root, part: true)
  try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data(contentsOf: resource.url).prefix(900).write(to: part)
  item.prefixSHA = try digest(file: part)
  let damaged = Data(repeating: 0, count: 900)
  try damaged.write(to: part)
  try Data("\"mock-\(resource.url.lastPathComponent)\"".utf8).write(to: part.appendingPathExtension("tag"))
  let db = try Store(root.appendingPathComponent("history.sqlite"))
  let engine = Engine(driver: camera, store: db, root: root)
  try await engine.run([item], session: session, exporter: Output(), pipeline: true)
  #expect(engine.meter.sample().received == resource.size)
  #expect(try digest(file: item.path(root)) == digest(file: resource.url))
  let siblings = try FileManager.default.contentsOfDirectory(at: part.deletingLastPathComponent(), includingPropertiesForKeys: nil)
  #expect(siblings.contains { (try? Data(contentsOf: $0)) == damaged })
}
