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
      .init(206, length: 16, range: "bytes 4294967296-4294967311/4294967312", etag: "a"),
      offset: big - 16, total: big, validator: "a") == big - 16)
  #expect(try Policy.start(.init(200, length: 12), offset: 6, total: 12, validator: "a") == 0)
  #expect(
    try Policy.start(
      .init(416, range: "bytes */12", etag: "a"), offset: 12, total: 12, validator: "a") == 12)
  for r in [
    Reply(206, range: "bytes 3-11/12", etag: "a"), Reply(206, range: "bytes 6-11/12", etag: "b"),
    Reply(416, range: "bytes */12"), Reply(500), Reply(403),
  ] {
    #expect(throws: Fault.self) { try Policy.start(r, offset: 6, total: 12, validator: "a") }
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
    return [:]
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
