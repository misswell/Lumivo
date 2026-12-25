import CameraCore
import Foundation
import Testing
import TransferStore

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
