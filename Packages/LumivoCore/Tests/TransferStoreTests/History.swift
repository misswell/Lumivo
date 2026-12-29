import CameraCore
import Foundation
import Testing
import TransferStore

@Test func certificateRenewalReusesOnlyTheEnrolledCamerasCacheAndReceipts() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let path = root.appendingPathComponent("db")
  let store = try Store(path)
  let pin = Data(repeating: 3, count: 32)
  let originalID = "lab:" + pin.base64EncodedString()
  let enrolled = try #require(try LabBinding.restore(deviceID: originalID, record: nil))
  let cache = Data([4, 5, 6])
  try await store.configure(device: originalID, key: "gallery.root.v1", value: cache)
  let original = CameraSessionInfo(id: originalID, model: "DC-S9", firmware: "", scope: "before")
  let resource = RemoteResource(root, .originalJPEG, 10, "")
  let asset = CameraAsset(id: "1", filename: "one.jpg", captured: "2026", resources: [resource])
  var item = Item(job: UUID(), session: original, asset: asset, resource: resource, destination: .photos)
  item.targetID = "photos"
  item.state = .completed
  item.photoID = "fixture"
  try await store.save([item])
  let nextLeaf = Data(repeating: 7, count: 32)
  let renewed = try LabBinding.propose(previous: enrolled.withNetworkTag(Data(repeating: 2, count: 32)),
    offered: nextLeaf, change: .verifiedRenewal(previous: pin), automatic: true)
  let other = try LabBinding.propose(previous: nil, offered: nextLeaf, change: .none, automatic: false)
  let reopened = try Store(path)
  let history = try await reopened.all()
  #expect(history.count == 1 && history.first?.photoID == "fixture")
  for binding in [renewed, other] {
    let session = CameraSessionInfo(id: binding.deviceID, model: "DC-S9", firmware: "", scope: "after")
    let index = ImportIndex(history, session: session, destination: .photos, onlyNew: true, targetID: "photos")
    let saved = try await reopened.configuration(device: session.id, key: "gallery.root.v1")
    #expect((saved == cache) == (binding == renewed))
    #expect(index.excludes(asset, resource) == (binding == renewed))
  }
}

@Test func crashRecovery() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let path = root.appendingPathComponent("db")
  let db = try Store(path)
  let s = CameraSessionInfo(id: "a", model: "Mock", firmware: "1", scope: "card")
  let r = RemoteResource(root, .originalRAW, 23, "", session: "secret")
  let a = CameraAsset(id: "1", filename: "X", resources: [r])
  func item() -> Item { Item(job: UUID(), session: s, asset: a, resource: r, destination: .photos) }
  var x = item()
  var y = item()
  var z = item()
  x.state = .importing
  y.state = .downloading
  z.state = .completed
  let partial = y.path(root, part: true)
  try FileManager.default.createDirectory(
    at: partial.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data(count: 8).write(to: partial)
  try await db.save([x, y, z])
  let recovered = try await Store(path).reconcile(root: root)
  #expect(recovered.map(\.state) == [.importUnknown, .paused, .completed])
  #expect(recovered[1].done == 8)
  #expect(!x.matches(.init(id: "a", model: "Mock", firmware: "1", scope: "other"), a, r, .photos))
  #expect(!String(decoding: try JSONEncoder().encode(x), as: UTF8.self).contains("secret"))
}

@Test func updateTrackingCoalescesOnlyCommittedChanges() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let store = try Store(root.appendingPathComponent("db"))
  let s = CameraSessionInfo(id: "a", model: "Mock", firmware: "1", scope: "card")
  let r = RemoteResource(root, .originalVideo, 100, "")
  let asset = CameraAsset(id: "asset", filename: "video.MOV", resources: [r])
  var a = Item(job: UUID(), session: s, asset: asset, resource: r, destination: .files)
  let b = Item(job: a.job, session: s, asset: asset, resource: r, destination: .files)
  #expect(a.path(root).pathExtension == "mov")
  let history = (0..<1_000).map { _ in
    var item = Item(job: a.job, session: s, asset: asset, resource: r, destination: .files)
    item.state = .completed
    return item
  }
  try await store.save(history + [a, b])
  let ledger: any Ledger = store
  let missing = UUID()
  let existing = try await ledger.existingItems([a.id] + history.map(\.id) + [a.id, missing])
  #expect(existing.count == 1_001)
  #expect(existing[missing] == nil && existing[b.id] == nil)
  #expect(existing[history[999].id]?.state == .completed)
  #expect(existing[a.id]?.state == a.state)
  #expect(try await ledger.existingItems([]).isEmpty)
  await store.beginTracking()
  a.state = .downloading
  try await store.save([a])
  a.done = 42
  try await store.save([a])
  let delta = await store.takeUpdates()
  #expect(delta.map(\.id) == [a.id])
  #expect(delta.first?.done == 42)
  #expect(await store.takeUpdates(finish: true).isEmpty)
  try await store.save([b])
  #expect(await store.takeUpdates().isEmpty)
  #expect(try await store.all().count == 1_002)
  await store.beginTracking()
  _ = try await store.reconcile(root: root)
  #expect(await store.takeUpdates().map(\.id) == [a.id, b.id])
  _ = try await store.reconcile(root: root)
  #expect(await store.takeUpdates(finish: true).isEmpty)
}

@Test func targetSettingsAttemptsAndClearingPreserveUnfinishedJobs() async throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let path = root.appendingPathComponent("db")
  let store = try Store(path)
  let resource = RemoteResource(root, .originalJPEG, 10, "")
  let asset = CameraAsset(id: "1", filename: "one.jpg", resources: [resource])
  func task(_ device: String, _ target: Destination = .files) -> Item {
    var item = Item(job: UUID(), session: .init(id: device, model: "", firmware: "", scope: "1"),
                    asset: asset, resource: resource, destination: target)
    item.targetID = "target"
    return item
  }
  var a = task("a"), b = task("b"), file = task("a"), photo = task("a", .photos)
  try await store.configure(device: "a", key: "target", value: Data([1,2]))
  try await store.save([a,b,file,photo])
  a.state = .failed
  try await store.save([a])
  try await store.save([a])
  #expect(try await store.interruptions(device: "a") == 1)
  a.state = .completed
  b.state = .completed
  file.state = .importing
  photo.state = .importing
  try await store.save([a,b,file,photo])
  let reopened = try Store(path)
  let result = try await reopened.reconcile(root: root)
  #expect(result.map(\.state) == [.completed, .completed, .paused, .importUnknown])
  #expect(try await reopened.interruptions(device: "a") == 3)
  try await reopened.clearHistory(device: "a")
  #expect(try await reopened.interruptions(device: "a") == 0)
  #expect(try await reopened.all().map(\.id) == [b.id, file.id, photo.id])
  #expect(try await reopened.configuration(device: "a", key: "target") == Data([1,2]))
  #expect(try await reopened.configuration(device: "b", key: "target") == nil)
  #expect(try await reopened.configurations(key: "target") == ["a": Data([1,2])])
  await #expect(throws: Fault.busy) { try await reopened.clearHistory(device: "a", removeProfile: true) }
  #expect(try await reopened.configuration(device: "a", key: "target") != nil)
  try await reopened.clearHistory(device: "b", removeProfile: true)
  #expect(try await reopened.all().map(\.id) == [file.id, photo.id])
}
