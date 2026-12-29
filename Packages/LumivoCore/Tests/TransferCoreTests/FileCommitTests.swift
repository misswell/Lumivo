import CameraCore
import Foundation
import Testing
import TransferCore

@Test func coordinatedExportResumesChecksAndRecoversRename() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  let target = root.appendingPathComponent("target")
  let subfolder = target.appendingPathComponent("DCIM/101")
  try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let bytes = Data(repeating: 5, count: 1_048_600)
  let file = RemoteResource(root, .originalJPEG, Int64(bytes.count), "")
  let asset = CameraAsset(id: "id", filename: "DCIM/101/Test.JPG", resources: [file])
  let camera = CameraSessionInfo(id: "demo", model: "", firmware: "", scope: "1")
  var item = Item(job: UUID(), session: camera, asset: asset, resource: file, destination: .files)
  let source = item.path(root)
  try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
  try bytes.write(to: source)
  item.sha = try digest(file: source)
  item.done = Int64(bytes.count)
  item.verifyAfterCopy = true
  let occupied = subfolder.appendingPathComponent("Test.JPG")
  try Data([1]).write(to: occupied)
  let partial = target.appendingPathComponent(".lumivo-\(item.id.uuidString).partial")
  try Data(repeating: 2, count: 1024).write(to: partial)
  let writer = FileCommit(item: item, root: root, folder: target)
  #expect(try writer.save() == "DCIM/101/Test (1).JPG")
  #expect(try writer.save() == "DCIM/101/Test (1).JPG")
  let output = subfolder.appendingPathComponent("Test (1).JPG")
  #expect(try Data(contentsOf: output) == bytes)
  #expect(try Data(contentsOf: occupied) == Data([1]))
  #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).contains { $0.contains(".partial.") })
  try Data([3]).write(to: output)
  #expect(throws: Fault.changed) { try writer.save() }
  #expect(try Data(contentsOf: output) == Data([3]))
  item.directory = "../other"
  let unsafe = FileCommit(item: item, root: root, folder: target)
  // A saved intent is authoritative. New jobs must never traverse out of the target.
  try Data("../escape.JPG".utf8).write(to: source.appendingPathExtension("intent"))
  #expect(throws: Fault.unsafeURL) { try unsafe.save() }
}

@Test func wirelessFolderExportKeepsOriginalReceiptIdentity() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  let resource = RemoteResource(root, .originalJPEG, 4, "")
  let asset = CameraAsset(id: "01400025", filename: "P1400025.JPG", resources: [resource])
  let session = CameraSessionInfo(id: "demo", model: "", firmware: "", scope: "1")
  var item = Item(job: UUID(), session: session, asset: asset, resource: resource, destination: .files)
  let legacy = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(item))
  #expect(legacy.exportDirectory == nil)
  let source = item.path(root)
  try FileManager.default.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
  try Data([1,2,3,4]).write(to: source)
  item.done = 4
  item.sha = try digest(file: source)
  let folder = root.appendingPathComponent("target")
  item.exportDirectory = "../outside"
  #expect(throws: Fault.unsafeURL) { try FileCommit(item: item, root: root, folder: folder).save() }
  item.exportDirectory = "140"
  let recorded = try JSONDecoder().decode(Item.self, from: JSONEncoder().encode(item))
  #expect(try FileCommit(item: recorded, root: root, folder: folder).save() == "140/P1400025.JPG")
  #expect(recorded.directory == legacy.directory)
  #expect(try digest(file: folder.appendingPathComponent("140/P1400025.JPG")) == item.sha)
}
