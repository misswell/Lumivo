import CameraCore
import Foundation
import Testing

private actor Tracker {
  var current = 0, peak = 0
  func work() async throws {
    current += 1
    peak = max(peak, current)
    defer { current -= 1 }
    try await Task.sleep(for: .milliseconds(2))
  }
}
@Test func exclusiveAndCancelled() async throws {
  let gate = Gate()
  let tracker = Tracker()
  let tasks = (0..<80).map { _ in Task { try await gate.run { try await tracker.work() } } }
  for i in stride(from: 1, to: 80, by: 3) { tasks[i].cancel() }
  for t in tasks { _ = await t.result }
  try await gate.run { try await tracker.work() }
  #expect(await tracker.peak == 1)
  #expect(await tracker.current == 0)
}
@Test func privateHosts() throws {
  for host in ["example.org", "169.254.169.254", "10.2.3.04", "8.8.8.8", "172.32.0.1"] {
    #expect(throws: Fault.unsafeURL) { try CameraEndpoint(host) }
  }
  let ep = try CameraEndpoint("192.168.54.1")
  for path in [
    "//10.0.0.1:50001/file", "http://u@192.168.54.1:50001/a", "../x", "http://192.168.54.1:80/a",
    "file:///tmp/a",
  ] {
    #expect(throws: Fault.unsafeURL) { try ep.checked(path, port: ep.files) }
  }
}
@Test func safeFilename() {
  #expect(CameraAsset(id: "1", filename: "../foo\\evil.jpg", resources: []).filename == "evil.jpg")
}
@Test func pairDoesNotAdmitControl() async throws {
  let gate = Gate(experimentalPair: true)
  let tracker = Tracker()
  try await withThrowingTaskGroup(of: Void.self) { group in
    for i in 0..<25 {
      group.addTask {
        let file = i % 4 != 3
        try await gate.run(file: file) {
          if !file { #expect(await tracker.current == 0) }
          try await tracker.work()
          if !file { #expect(await tracker.current == 0) }
        }
      }
    }
    try await group.waitForAll()
  }
  #expect(await tracker.peak <= 2)
}

@Test func receiptScopeAndImportSelection() {
  let first = CameraSessionInfo(id: "camera", model: "Model", firmware: "1", scope: "a")
  let next = CameraSessionInfo(id: "camera", model: "Model", firmware: "1", scope: "b")
  let resource = RemoteResource(URL(fileURLWithPath: "/sample.jpg"), .originalJPEG, nil, "")
  let asset = CameraAsset(id: "1", filename: "sample.jpg", captured: "today", resources: [resource])
  var item = Item(job: UUID(), session: first, asset: asset, resource: resource, destination: .photos)
  item.expected = 42
  item.state = .completed
  #expect(ImportIndex([item], session: first, destination: .photos, onlyNew: true).excludes(asset, resource))
  #expect(!ImportIndex([item], session: first, destination: .photos, onlyNew: false).excludes(asset, resource))
  #expect(!ImportIndex([item], session: next, destination: .photos, onlyNew: true).excludes(asset, resource))
  item.state = .importUnknown
  #expect(ImportIndex([item], session: next, destination: .photos, onlyNew: false).excludes(asset, resource))
  #expect(!ImportIndex([item], session: next, destination: .files, onlyNew: false).excludes(asset, resource))
}
