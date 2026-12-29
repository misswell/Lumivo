import CameraCore
import CryptoKit
import Foundation
import Security
import PanasonicDriver
import TransferStore

/// A fresh, local-only session per camera. The TLS leaf must match the fingerprint
/// acquired over the selected Bluetooth connection. Never redirect a bearer token.
private final class CameraTrust: NSObject, URLSessionDataDelegate {
  let stream = CameraDataStream()

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
    stream.urlSession(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    stream.urlSession(session, dataTask: dataTask, didReceive: data)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    stream.urlSession(session, task: task, didCompleteWithError: error)
  }

  #if DEBUG && LUMIVO_DEVICE_PROBE
  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    guard task.originalRequest?.url?.path == "/media/image", let result = metrics.transactionMetrics.last,
      let start = result.requestStartDate, let first = result.responseStartDate, let end = result.responseEndDate
    else { return }
    let latency = Int(first.timeIntervalSince(start) * 1000)
    let transfer = Int(end.timeIntervalSince(first) * 1000)
    trace("camera.original.network bytes=\(task.countOfBytesReceived) firstMs=\(latency) bodyMs=\(transfer) reused=\(result.isReusedConnection)")
  }
  #endif


  let host: String
  let fingerprint: Data

  private let trace: @Sendable (String) -> Void

  init(host: String, fingerprint: Data, trace: @escaping @Sendable (String) -> Void) {
    self.host = host
    self.fingerprint = fingerprint
    self.trace = trace
  }

  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    verify(challenge, completionHandler)
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    verify(challenge, completionHandler)
  }

  private func verify(
    _ challenge: URLAuthenticationChallenge,
    _ complete: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    let space = challenge.protectionSpace
    guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust else {
      trace("tls.otherChallenge")
      complete(.performDefaultHandling, nil)
      return
    }
    guard !space.isProxy(), space.host == host, space.port == 443,
      challenge.previousFailureCount == 0
    else {
      trace("tls.originRejected hostMatch=\(space.host == host) port=\(space.port) previous=\(challenge.previousFailureCount)")
      complete(.cancelAuthenticationChallenge, nil)
      return
    }
    guard let trust = space.serverTrust,
      let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
      let leaf = chain.first
    else {
      trace("tls.missingLeaf")
      complete(.cancelAuthenticationChallenge, nil)
      return
    }
    guard fingerprint.count == 32,
      Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)) == fingerprint
    else {
      trace("tls.pinMismatch")
      complete(.cancelAuthenticationChallenge, nil)
      return
    }
    trace("tls.pinVerified")
    complete(.useCredential, URLCredential(trust: trust))
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

actor LabCamera: CameraDriver {
  private let gate: Gate
  private let client: UUID
  private let pin: Data
  private let deviceID: String
  private let firmware: String?
  private let trace: @Sendable (String) -> Void
  private var http: URLSession?
  private var trust: CameraTrust?
  private var host = ""
  private var token: String?
  private var catalog = LabCatalog()
  private var remaining: Int?
  struct Folder: Sendable {
    typealias Entry = LabFolder.Directory.Entry
    let active: Entry
    var directory: LabFolder.Directory
    var reused = false
    var entries: [Entry] { directory.entries }
    var complete: Bool { directory.isComplete }
    var number: Int? { active.number }
  }
  private(set) var folder: Folder?
  private let store: Store
  private let indexKey = "gallery.root.v1"
  private var savedIndex: LabFolder.Snapshot?
  private var refreshHints: [Int: (number: Int, start: Int, previous: Int?)] = [:]
  private var initialDirectory = LabFolder.Directory()
  private var sampledHead = false
  private var firstMarker: Data?
  private var lastMarker: Data?
  private var bounds: Range<Int> = 0..<0
  private var scanLimit = LabCatalog.scanLimit

  init(gate: Gate, store: Store, client: UUID, binding: LabBinding, firmware: String?, trace: @escaping @Sendable (String) -> Void) {
    self.trace = trace
    self.firmware = firmware
    self.gate = gate
    self.store = store
    self.client = client
    self.pin = binding.fingerprint
    self.deviceID = binding.deviceID
  }

  #if targetEnvironment(simulator)
  private var directoryFixture = false

  init(directoryFixture gate: Gate, store: Store) {
    self.gate = gate
    self.store = store
    self.pin = Data()
    self.deviceID = "lab:"
    self.client = UUID()
    self.firmware = nil
    self.trace = { _ in }
    self.directoryFixture = true
  }

  // Synthesize only requested metadata windows, never an entire card or media.
  private func fixtureRows(_ window: Range<Int>) throws -> [[String: Any]] {
    guard window.upperBound <= 19673 else { throw Fault.changed }
    return window.map { index in
      var offset = index
      var number = 121
      while number < 140 {
        let length = number == 127 || number == 137 ? 996 : 1000
        guard offset >= length else { break }
        offset -= length
        number += 1
      }
      let suffix = String(format: "%03d%04d", number, offset + 1)
      return ["ImageId": "0" + suffix, "OriginalFileName": "P" + suffix + ".JPG",
              "Date": "2026-01-01T00:00:00Z", "Size": 1234, "Type": 2]
    }
  }
  #endif

  func capabilities() -> CameraCapabilities { CameraCapabilities() }

  func connect(to endpoint: CameraEndpoint) async throws -> CameraSessionInfo {
    #if targetEnvironment(simulator)
    if directoryFixture {
      guard endpoint.host == "127.0.0.1" else { throw Fault.unsafeURL }
      host = endpoint.host
      return CameraSessionInfo(id: deviceID, model: "模拟目录", firmware: "fixture", scope: UUID().uuidString)
    }
    #endif
    return try await gate.run { try await self.authorize(endpoint) }
  }

  func disconnect() async {
    try? await gate.run { await self.close() }
  }

  private func close() {
    http?.invalidateAndCancel()
    http = nil
    trust = nil
    token = nil
    remaining = nil
    initialDirectory = LabFolder.Directory()
    savedIndex = nil
    refreshHints.removeAll()
    firstMarker = nil
    lastMarker = nil
    bounds = 0..<0
    folder = nil
    scanLimit = LabCatalog.scanLimit
    catalog = LabCatalog()
  }

  private func authorize(_ endpoint: CameraEndpoint) async throws -> CameraSessionInfo {
    close()
    guard pin.count == 32 else { throw Fault.changed }
    host = endpoint.host
    let config = URLSessionConfiguration.ephemeral
    config.allowsCellularAccess = false
    config.waitsForConnectivity = true
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.httpMaximumConnectionsPerHost = 1
    config.timeoutIntervalForRequest = 18
    config.timeoutIntervalForResource = 300
    let delegate = CameraTrust(host: host, fingerprint: pin, trace: trace)
    trust = delegate
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = 1
    http = URLSession(configuration: config, delegate: delegate, delegateQueue: queue)
    do {
      let auth = try await json(
        "auth",
        [
          "Uuid": client.uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
          "FriendlyName": LabPairing.clientName, "AppInfo": LabPairing.compatibility,
        ])
      guard let credential = auth["AuthToken"] as? String,
        (1...4096).contains(credential.utf8.count),
        credential.utf8.allSatisfy({ (33...126).contains($0) })
      else { throw Fault.denied }
      trace("lab.authorized")
      token = credential
      return CameraSessionInfo(
        id: deviceID, model: "DC-S9", firmware: firmware ?? "unknown",
        scope: UUID().uuidString)
    } catch {
      close()
      throw error
    }
  }

  private func post(_ path: String, _ body: [String: Any], binary: Bool = false) throws
    -> URLRequest
  {
    guard let url = URL(string: "https://\(host):443/\(path)"), url.host == host else {
      throw Fault.unsafeURL
    }
    var req = URLRequest(url: url, timeoutInterval: binary ? 300 : 18)
    req.httpMethod = "POST"
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    req.setValue(
      path == "media/image" ? "application/octet-stream" : "application/json",
      forHTTPHeaderField: "Content-Type")
    req.setValue(binary ? "binary/octet-stream" : "application/json", forHTTPHeaderField: "Accept")
    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if path != "auth" {
      guard let token else { throw Fault.disconnected }
      req.setValue("'Bearer \(token)'", forHTTPHeaderField: "Authorization")
    }
    return req
  }

  private func json(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
    guard let http, let trust else { throw Fault.disconnected }
    let operation = path == "auth" ? "auth" : (path == "media/gallery/count" ? "count" : "list")
    let response = LabResponse()
    let request = try post(path, body)
    do {
      // Include waiting for the Wi-Fi route in the control deadline.
      try await withThrowingTaskGroup(of: Void.self) { group in
        group.addTask { try await trust.stream.send(request, in: http, into: response) }
        group.addTask {
          try await Task.sleep(for: .seconds(20))
          throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        _ = try await group.next()
      }
      trace("lab.\(operation) http=\(response.status ?? 0)")
      return try response.json()
    } catch LabResponseError.rejected(let code) {
      trace("lab.\(operation) code=\(code)")
      if code == 429 || code == 503 { throw Fault.busy }
      if path == "media/gallery/info", code == 400 { throw LabResponseError.rejected(code) }
      if path != "auth", code == 403 { throw LabResponseError.rejected(code) }
      throw Fault.denied
    } catch {
      if let status = response.status, status != 200 {
        trace("lab.\(operation) http=\(status)")
        if path != "auth", status == 403 { throw LabResponseError.rejected(status) }
      }
      throw error
    }
  }

  func listAssets(cursor: String?, limit: Int) async throws -> AssetPage {
    try await gate.run { try await self.page(cursor: cursor, limit: limit) }
  }

  private func page(cursor: String?, limit: Int) async throws -> AssetPage {
    guard (1...500).contains(limit) else { throw Fault.limit }
    guard let cursor else {
      let result: [String: Any]
      #if targetEnvironment(simulator)
      if directoryFixture { result = ["Count": 19673] }
      else { result = try await json("media/gallery/count", [:]) }
      #else
      result = try await json("media/gallery/count", [:])
      #endif
      guard let n = result["Count"] as? Int, (0...1_000_000).contains(n) else { throw Fault.malformed }
      if let data = try? await store.configuration(device: deviceID, key: indexKey),
         data.count <= 64 * 1024, let index = try? JSONDecoder().decode(LabFolder.Snapshot.self, from: data),
         let count = index.total, count <= n {
        savedIndex = index
      } else { savedIndex = nil }
      return try await openFolder(endingAt: n, limit: limit)
    }
    guard let end = remaining, end > bounds.lowerBound, cursor == String(end),
      let number = folder?.number else { throw Fault.changed }
    while true {
      try Task.checkCancellation()
      let window = try LabCatalog.window(remaining: end, limit: min(limit, scanLimit, end - bounds.lowerBound))
      #if targetEnvironment(simulator)
      if directoryFixture, ProcessInfo.processInfo.arguments.contains("-LumivoSlowPages") {
        try await Task.sleep(for: .milliseconds(800))
      }
      #endif
      let rows: [[String: Any]]
      do {
        rows = try await readRows(window)
      } catch LabResponseError.rejected(400) where window.count > LabCatalog.browseLimit {
        // Only an invalid list parameter can trigger this one smaller window.
        scanLimit = LabCatalog.browseLimit
        trace("camera.gallery.smallPage code=400")
        continue
      }
      if window.count > LabCatalog.browseLimit, rows.count == LabCatalog.browseLimit {
        scanLimit = LabCatalog.browseLimit
        trace("camera.gallery.capped")
        continue
      }
      guard rows.count == window.count, rows.allSatisfy({ LabFolder.number($0) == number }) else {
        throw Fault.changed
      }
      let page = try catalog.append(rows, host: host)
      remaining = window.lowerBound
      return AssetPage(page, next: window.lowerBound > bounds.lowerBound ? String(window.lowerBound) : nil, total: bounds.count)
    }
  }

  private func readRows(_ window: Range<Int>) async throws -> [[String: Any]] {
    try Task.checkCancellation()
    guard window.lowerBound >= 0, (1...LabCatalog.scanLimit).contains(window.count) else { throw Fault.limit }
    #if targetEnvironment(simulator)
    if directoryFixture { return try fixtureRows(window) }
    #endif
    let data = try await json("media/gallery/info", ["StartIndex": window.lowerBound, "Limit": window.count])
    guard let rows = data["DataList"] as? [[String: Any]] else { throw Fault.malformed }
    return rows
  }

  /// Only the root view walks folder boundaries. Yield the shared gate between
  /// boundaries so that opening an already visible folder always takes priority.
  func discoverNextFolder() async throws -> Folder {
    try await gate.run { try await self.advanceDirectory() }
  }

  // Cards can be swapped without changing the paired camera. Do not cache
  // media, file names, credential material or resource handles in this index.
  private func marker(_ row: [String: Any]?) -> Data? {
    guard let row, LabFolder.number(row) != nil,
          let id = row["ImageId"] as? String,
          let name = (row["OriginalFileName"] ?? row["FileName"]) as? String else { return nil }
    let rawDate = row["DateWithMs"] ?? row["Date"]
    let date = (rawDate as? String) ?? (rawDate as? NSNumber)?.stringValue ?? ""
    let size = (row["Size"] ?? row["FileSize"] ?? row["RawSize"]) as? Int64 ?? 0
    guard !date.isEmpty || size > 0 else { return nil }
    let fields = [id, name, date, String(size), String(row["Type"] as? Int ?? 0)]
    guard let data = try? JSONEncoder().encode(fields) else { return nil }
    return Data(SHA256.hash(data: data))
  }

  private func marker(at offset: Int) async throws -> Data? {
    let rows = try await readRows(offset..<(offset + 1))
    guard rows.count == 1 else { throw Fault.changed }
    return marker(rows.first)
  }

  private func persistDirectory(_ directory: LabFolder.Directory) async {
    guard let firstMarker, let lastMarker,
          let index = LabFolder.Snapshot(directory: directory, first: firstMarker, last: lastMarker),
          let data = try? JSONEncoder().encode(index) else { return }
    try? await store.configure(device: deviceID, key: indexKey, value: data)
  }

  func refreshDirectory(invalidate: Bool = false) async throws -> Folder {
    try await gate.run { try await self.resetDirectory(invalidate: invalidate) }
  }

  private func resetDirectory(invalidate: Bool) async throws -> Folder {
    guard var snapshot = folder else { throw Fault.disconnected }
    savedIndex = nil
    refreshHints.removeAll(keepingCapacity: true)
    if !invalidate, snapshot.complete {
      var start = 0, previous: Int?
      for entry in snapshot.entries {
        if let number = entry.number { refreshHints[entry.id] = (number, start, previous) }
        start = entry.id
        previous = entry.number
      }
    }
    snapshot.directory = initialDirectory
    snapshot.reused = false
    folder = snapshot
    // A cancelled manual refresh must not erase the last complete snapshot.
    if invalidate { try? await store.configure(device: deviceID, key: indexKey, value: Data()) }
    return snapshot
  }

  private func advanceDirectory() async throws -> Folder {
    guard var snapshot = folder else { throw Fault.disconnected }
    guard var search = try snapshot.directory.nextSearch() else { return snapshot }
    var probes = 0
    // Reading the first entry is deferred until the user opens the root.
    if lastMarker != nil && !sampledHead {
      firstMarker = try await marker(at: 0)
      sampledHead = true
      probes += 1
    }
    if let cached = savedIndex, let oldEnd = cached.total, let head = firstMarker,
       let tail = lastMarker, let total = snapshot.entries.last?.id {
      let oldTail: Data?
      if oldEnd == total { oldTail = tail }
      else { oldTail = try await marker(at: oldEnd - 1); probes += 1 }
      try Task.checkCancellation()
      savedIndex = nil
      if let oldTail, let restored = cached.restoring(snapshot.directory, head: head, oldTail: oldTail) {
        snapshot.directory = restored
        snapshot.reused = true
        folder = snapshot
        if oldEnd != total { await persistDirectory(restored) }
        trace("camera.gallery.root reused=true count=\(snapshot.entries.count) probes=\(probes) complete=true")
        return snapshot
      }
      trace("camera.gallery.root reused=false")
    }
    if let hint = refreshHints[search.end], hint.number == search.number,
       let window = search.hintWindow(start: hint.start) {
      let rows = try await readRows(window)
      probes += 1
      if !search.confirmHint(start: hint.start, values: rows.map { LabFolder.number($0) }, previous: hint.previous) {
        refreshHints.removeAll()
        try? await store.configure(device: deviceID, key: indexKey, value: Data())
      }
    }
    while let window = search.boundaryWindow {
      let rows = try await readRows(window)
      guard rows.count == window.count else { throw Fault.changed }
      search.observeBoundary(rows.map { LabFolder.number($0) })
      probes += 1
    }
    try Task.checkCancellation()
    guard let range = search.range else { throw Fault.unsupported }
    try snapshot.directory.record(range, number: search.number, preceding: search.precedingNumber)
    folder = snapshot
    if snapshot.complete {
      refreshHints.removeAll()
      await persistDirectory(snapshot.directory)
      trace("camera.gallery.root cacheable=\(firstMarker != nil && lastMarker != nil)")
    }
    trace("camera.gallery.root count=\(snapshot.entries.count) probes=\(probes) complete=\(snapshot.complete)")
    return snapshot
  }

  func switchFolder(to entry: Folder.Entry) async throws -> AssetPage {
    try await gate.run { try await self.move(to: entry) }
  }

  private func move(to entry: Folder.Entry) async throws -> AssetPage {
    guard let folder, folder.entries.contains(entry) else { throw Fault.changed }
    return try await openFolder(endingAt: entry.id, limit: LabCatalog.browseLimit, previous: folder)
  }

  /// Stage the new folder before replacing the active catalog. Boundary samples
  /// are discarded; only the requested folder's rows get resource handles.
  private func openFolder(endingAt end: Int, limit: Int, previous: Folder? = nil) async throws -> AssetPage {
    guard end > 0 else {
      bounds = 0..<0
      catalog = LabCatalog()
      remaining = 0
      folder = nil
      return AssetPage([], next: nil, total: 0)
    }
    let length = min(limit, end, LabCatalog.browseLimit)
    // A cached end may have shifted into the middle of a folder. Check the
    // immediate successor in the same request before publishing its count.
    let nextFolder = previous?.entries.first(where: { $0.id > end })
    let upper = nextFolder == nil ? end : end + 1
    var tail = try await readRows((end - length)..<upper)
    guard tail.count == upper - (end - length) else { throw Fault.changed }
    if let nextFolder {
      let successor = tail.removeLast()
      if let expected = nextFolder.number, LabFolder.number(successor) != expected { throw Fault.changed }
    }
    let numbers = tail.map { LabFolder.number($0) }
    var search = LabFolder.Search(end: end, tail: numbers)
    var probes = 0
    if previous == nil {
      lastMarker = marker(tail.last)
      firstMarker = nil
      sampledHead = false
    }
    let hint: Int?
    if let previous, let entry = previous.entries.first(where: { $0.id == end }) {
      hint = previous.directory.start(of: entry)
    } else if let lastMarker, let number = search?.number {
      hint = savedIndex?.suggestedStart(end: end, number: number, tail: lastMarker)
    } else { hint = nil }
    if let hint, let window = search?.hintWindow(start: hint) {
      let rows = try await readRows(window)
      probes += 1
      let confirmed = search?.confirm(start: hint, values: rows.map { LabFolder.number($0) }) == true
      trace("camera.gallery.boundary confirmed=\(confirmed)")
      if !confirmed && previous != nil { throw Fault.changed }
    }
    if hint == nil, let last = tail.last, let candidate = LabFolder.startHint(end: end, last: last),
       let window = search?.hintWindow(start: candidate) {
      probes += 1
      do {
        let sample = try await readRows(window)
        let verified = search?.confirm(start: candidate, values: sample.map { LabFolder.number($0) }) == true
        trace("camera.gallery.sequence confirmed=\(verified)")
      } catch LabResponseError.rejected(400) {
        search = nil
      }
    }
    while let window = search?.boundaryWindow {
      probes += 1
      do {
        let sample = try await readRows(window)
        search?.observeBoundary(sample.map { LabFolder.number($0) })
      } catch LabResponseError.rejected(400) {
        // A firmware that rejects single-item windows can still browse by page.
        search = nil
      }
    }
    // Unrecognized numbering stays page-scoped. Never turn it into a card-wide scan.
    let range = search?.range ?? ((end - length)..<end)
    let number = search?.range == nil ? nil : search?.number
    if let expected = previous?.entries.first(where: { $0.id == end })?.number,
      number != expected { throw Fault.changed }
    let rows = Array(tail.suffix(min(range.count, tail.count)))
    if let number, !rows.allSatisfy({ LabFolder.number($0) == number }) { throw Fault.changed }
    var staged = LabCatalog()
    let page = try staged.append(rows, host: host)
    try Task.checkCancellation()
    let start = end - rows.count
    var directory = previous?.directory ?? LabFolder.Directory()
    let active = try directory.record(range, number: number, preceding: search?.precedingNumber)
    bounds = range
    remaining = start
    if previous == nil { initialDirectory = directory }
    folder = Folder(active: active, directory: directory, reused: previous?.reused ?? false)
    catalog = staged
    trace("camera.gallery.folder known=\(number != nil) count=\(range.count) probes=\(probes)")
    return AssetPage(page, next: start > range.lowerBound ? String(start) : nil, total: range.count)
  }

  func resolveResource(assetID: String, variant: ResourceVariant) throws -> RemoteResource {
    try catalog.resource(assetID: assetID, variant: variant)
  }

  func read(_ resource: RemoteResource, offset: Int64, validator: String?, into sink: any Sink)
    async throws
  {
    guard offset == 0 else { throw Fault.changed }
    try await gate.run(thumbnail: resource.variant == .thumbnail) {
      try await self.receive(resource, sink)
    }
  }

  private func receive(_ resource: RemoteResource, _ sink: any Sink) async throws {
    guard let http, let trust, let (id, variant, type) = catalog.request(for: resource)
    else { throw Fault.unsafeURL }
    let req =
      variant.original
      ? try post("media/image", ["ImageId": id, "Type": type, "ImageSize": 1], binary: true)
      : try post(
        "media/gallery/thumbnail", ["ImageId": id, "ThumbnailCategory": type], binary: true)
    let response = LabResponse(media: sink)
    try await trust.stream.send(req, in: http, into: response)
    try response.finish()
  }
}
