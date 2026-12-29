import CameraCore
import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public actor Panasonic: CameraDriver {
  private let gate: Gate, http: HTTP, client: String, pinnedID: String?
  private var endpoint: CameraEndpoint?, controlURL: URL?, token: String?
  private struct Position: Sendable { let folder: String, start: Int, count: Int }
  private var directories = [String: String]()
  private var locations = [String: Position](), catalog = [String: CameraAsset]()
  private var pending = [Position](), seen = Set<String>(), continuation: String?
  public init(client: UUID = UUID(), pinnedID: String? = nil, gate: Gate = Gate()) {
    self.client = client.uuidString
    self.pinnedID = pinnedID
    self.gate = gate
    http = HTTP()
  }
  #if !os(iOS)
    package init(probeClient: UUID, experimentalPair: Bool) {
      client = probeClient.uuidString
      pinnedID = nil
      gate = Gate(experimentalPair: experimentalPair)
      http = HTTP(limit: experimentalPair ? 2 : 1)
    }
  #endif
  public var timings: [Timing] { http.timings }
  public func capabilities() -> CameraCapabilities { CameraCapabilities() }
  public func connect(to endpoint: CameraEndpoint) async throws -> CameraSessionInfo {
    try await gate.run { try await self.login(endpoint) }
  }
  private func clear() {
    endpoint = nil
    controlURL = nil
    token = nil
    locations = [:]
    directories = [:]
    catalog = [:]
    pending = []
    seen = []
    continuation = nil
  }
  public func disconnect() async { try? await gate.run { await self.clear() } }
  private func login(_ ep: CameraEndpoint) async throws -> CameraSessionInfo {
    clear()
    let d = try Node.parse(
      await http.small(URLRequest(url: ep.checked("/Lumix/Server0/ddd", port: ep.directory))))
    let model = d["modelName"]
    let id = d["UDN"]
    guard !id.isEmpty, pinnedID == nil || id == pinnedID,
      ["DC-S9", "DC-S5"].contains(model.uppercased())
        || model == "Mock Camera" && ep.host == "127.0.0.1"
    else { throw Fault.changed }
    guard !d["X_CamCapability"].hasSuffix("1"),
      let cds = d.find("service").first(where: { $0["serviceType"].contains(":ContentDirectory:") }
      ), !cds["controlURL"].isEmpty
    else { throw Fault.unsupported }
    let url = try ep.checked(cds["controlURL"], port: ep.directory)
    guard url.query == nil, url.lastPathComponent.lowercased() != "cam.cgi" else {
      throw Fault.unsafeURL
    }
    for attempt in 0..<12 {
      if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
      let access = try ep.checked(
        "/cam.cgi?mode=accctrl&type=req_acc&value=\(client)&value2=Lumivo", port: ep.control)
      let data = try await http.small(URLRequest(url: access))
      let fields = String(decoding: data, as: UTF8.self).trimmingCharacters(
        in: .whitespacesAndNewlines
      ).components(separatedBy: ",")
      switch fields[0] {
      case "ok_under_research", "ok_under_research_no_msg": continue
      case "err_busy": throw Fault.busy
      case "ok":
        if fields.count >= 5 {
          guard fields[4].utf8.allSatisfy({ (33...126).contains($0) }) else { throw Fault.denied }
          token = fields[4]
        }
        endpoint = ep
        controlURL = url
        return .init(
          id: id, model: model,
          firmware: d["firmwareVersion"].isEmpty ? "unknown" : d["firmwareVersion"],
          scope: UUID().uuidString)
      default: throw Fault.denied
      }
    }
    throw Fault.denied
  }
  private func browse(_ p: Position) async throws -> Listing {
    guard let ep = endpoint, let url = controlURL else { throw Fault.disconnected }
    let folder = p.folder.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(
      of: "<", with: "&lt;"
    ).replacingOccurrences(of: ">", with: "&gt;")
    let service = "urn:schemas-upnp-org:service:ContentDirectory:1"
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue(token, forHTTPHeaderField: "X-SESSION_ID")
    req.setValue("text/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
    req.setValue("\"\(service)#Browse\"", forHTTPHeaderField: "SOAPAction")
    req.httpBody = Data(
      """
      <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" xmlns:pana="urn:schemas-panasonic-com:pana">
      <s:Body><u:Browse xmlns:u="\(service)"><ObjectID>\(folder)</ObjectID><BrowseFlag>BrowseDirectChildren</BrowseFlag>
      <Filter>*</Filter><StartingIndex>\(p.start)</StartingIndex><RequestedCount>\(p.count)</RequestedCount>
      <SortCriteria/><pana:X_FromCP>LumixLink2.0</pana:X_FromCP></u:Browse></s:Body></s:Envelope>
      """.utf8)
    return try Listing(data: await http.small(req), endpoint: ep, session: token)
  }
  public func listAssets(cursor: String?, limit: Int) async throws -> AssetPage {
    try await gate.run { try await self.page(cursor, limit) }
  }
  private func page(_ cursor: String?, _ limit: Int) async throws -> AssetPage {
    guard (1...500).contains(limit) else { throw Fault.limit }
    if cursor == nil {
      pending = [Position(folder: "0", start: 0, count: limit)]
      seen = ["0"]
      directories = [:]
      catalog = [:]
      locations = [:]
    } else if cursor != continuation {
      throw Fault.changed
    }
    guard let first = pending.first, seen.count <= 10000, first.start < 1_000_000 else {
      throw Fault.limit
    }
    let p = Position(folder: first.folder, start: first.start, count: limit)
    let result = try await browse(p)
    pending.removeFirst()
    let end = p.start + result.returned
    if result.returned > 0 && (result.total.map { end < $0 } ?? (result.returned >= limit)) {
      pending.insert(.init(folder: p.folder, start: end, count: limit), at: 0)
    }
    let parent = directories[p.folder] ?? ""
    for id in result.folders where seen.insert(id).inserted {
      let path = [parent, result.folderTitles[id] ?? ""].filter { !$0.isEmpty }.joined(separator: "/")
      guard path.utf8.count <= 2048, path.split(separator: "/").count <= 16 else { throw Fault.limit }
      directories[id] = path
      pending.append(.init(folder: id, start: 0, count: limit))
    }
    var fresh = [CameraAsset]()
    for a in result.assets where catalog[a.id] == nil {
      locations[a.id] = p
      catalog[a.id] = a
      if parent.isEmpty || !a.directory.isEmpty {
        fresh.append(a)
      } else {
        fresh.append(CameraAsset(id: a.id, filename: parent + "/" + a.filename,
          captured: a.captured, dimensions: a.dimensions, resources: a.resources))
      }
    }
    continuation = pending.isEmpty ? nil : UUID().uuidString
    return AssetPage(fresh, next: continuation, total: result.total)
  }
  public func resolveResource(assetID: String, variant: ResourceVariant) async throws
    -> RemoteResource
  {
    try await gate.run(thumbnail: variant == .thumbnail) { try await self.resolve(assetID, variant) }
  }
  private func resolve(_ id: String, _ variant: ResourceVariant) async throws -> RemoteResource {
    guard let pos = locations[id], let old = catalog[id] else { throw Fault.changed }
    if variant.original {
      guard let current = try await browse(pos).assets.first(where: { $0.id == id }),
        current.captured == old.captured, current.filename == old.filename
      else { throw Fault.changed }
      catalog[id] = current
    }
    guard let r = catalog[id]?.resources.first(where: { $0.variant == variant }) else {
      throw Fault.unsupported
    }
    return RemoteResource(
      r.url, variant, r.size, r.mime, etag: r.etag, modified: r.modified, session: r.session,
      sourceDate: old.captured, sourceName: old.filename)
  }
  public func read(
    _ resource: RemoteResource, offset: Int64, validator: String?, into sink: any Sink
  ) async throws {
    try await gate.run(file: resource.variant.original, thumbnail: resource.variant == .thumbnail) {
      try await self.stream(resource, offset, validator, sink)
    }
  }
  private func stream(_ r: RemoteResource, _ offset: Int64, _ validator: String?, _ sink: any Sink)
    async throws
  {
    guard let ep = endpoint, r.session == token,
      try ep.checked(r.url.absoluteString, port: ep.files) == r.url,
      catalog.values.contains(where: {
        $0.resources.contains(where: { $0.url == r.url && $0.variant == r.variant })
      })
    else { throw Fault.unsafeURL }
    var req = URLRequest(url: r.url)
    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    req.setValue(token, forHTTPHeaderField: "X-SESSION_ID")
    if offset > 0 {
      req.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range")
      req.setValue(validator, forHTTPHeaderField: "If-Range")
    }
    try await http.send(req, sink)
  }
}
