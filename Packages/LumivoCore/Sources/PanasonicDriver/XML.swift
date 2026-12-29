import CameraCore
import Foundation

#if canImport(FoundationXML)
  import FoundationXML
#endif
final class Node: NSObject, XMLParserDelegate {
  var tag = "", text = "", attrs = [String: String](), children = [Node](), stack = [Node]()
  var count = 0
  var value: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
  func find(_ name: String) -> [Node] { children.flatMap { $0.tag == name ? [$0] : $0.find(name) } }
  subscript(_ name: String) -> String { find(name).first?.value ?? "" }
  static func parse(_ data: Data) throws -> Node {
    guard data.count <= 2_097_152, let xml = String(data: data, encoding: .utf8),
      !xml.contains("<!DOCTYPE"), !xml.contains("<!ENTITY"), !xml.contains("\0")
    else { throw Fault.malformed }
    let root = Node()
    let p = XMLParser(data: data)
    p.delegate = root
    p.shouldResolveExternalEntities = false
    p.shouldProcessNamespaces = true
    guard p.parse(), root.stack.isEmpty, root.children.count == 1 else { throw Fault.malformed }
    return root
  }
  func parser(
    _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
    qualifiedName: String?, attributes attributeDict: [String: String]
  ) {
    count += 1
    guard stack.count < 32, count <= 12000 else {
      parser.abortParsing()
      return
    }
    let child = Node()
    child.tag = name
    child.attrs = attributeDict
    (stack.last ?? self).children.append(child)
    stack.append(child)
  }
  func parser(_ parser: XMLParser, foundCharacters string: String) {
    stack.last?.text.append(string)
  }
  func parser(_ parser: XMLParser, foundCDATA data: Data) {
    stack.last?.text.append(String(decoding: data, as: UTF8.self))
  }
  func parser(
    _ parser: XMLParser, didEndElement: String, namespaceURI: String?, qualifiedName: String?
  ) { _ = stack.popLast() }
}
struct Listing {
  var assets = [CameraAsset](), folders = [String]()
  var folderTitles = [String: String]()
  let returned: Int, total: Int?
  init(data: Data, endpoint: CameraEndpoint, session: String?) throws {
    let reply = try Node.parse(data)
    guard let result = reply.find("Result").first else { throw Fault.malformed }
    let root =
      try result.children.isEmpty && !result.value.isEmpty
      ? Node.parse(Data(result.value.utf8)) : result
    let items = root.find("item")
    let containers = root.find("container")
    returned = Int(reply["NumberReturned"]) ?? items.count + containers.count
    total = Int(reply["TotalMatches"])
    guard (0...500).contains(returned), items.count + containers.count <= 500,
      returned == 0 || !items.isEmpty || !containers.isEmpty
    else { throw Fault.limit }
    folders = containers.compactMap { $0.attrs["id"] }
    for container in containers {
      if let id = container.attrs["id"], SourcePath.valid(container["title"]) {
        folderTitles[id] = container["title"]
      }
    }
    for item in items {
      guard let id = item.attrs["id"], !id.isEmpty else { continue }
      var resources = [RemoteResource]()
      var dimensions = ""
      for r in item.find("res") where !r.value.isEmpty {
        let url = try endpoint.checked(r.value, port: endpoint.files)
        guard url.lastPathComponent.lowercased() != "cam.cgi" else { throw Fault.unsafeURL }
        let info = r.attrs["protocolInfo"] ?? ""
        let profile = info.uppercased()
        let ext = url.pathExtension.lowercased()
        let prefix = url.lastPathComponent.uppercased().prefix(2)
        let variant: ResourceVariant
        if prefix == "DT" || profile.contains("CAM_TN") || profile.contains("JPEG_TN") {
          variant = .thumbnail
        } else if prefix == "DL" || prefix == "DS"
          || ["LRGTN", "PREVIEW", "JPEG_MED", "JPEG_SM"].contains(where: { profile.contains($0) })
          || (profile.contains("JPEG_LRG") && prefix != "DO" && !profile.contains("CAM_ORG"))
        {
          variant = .preview
        } else if ["rw2", "raw", "dng"].contains(ext) {
          variant = .originalRAW
        } else if profile.contains("RAW") {
          continue
        } else if ["mov", "mp4"].contains(ext)
          || profile.contains("VIDEO/") && profile.contains("ORG")
        {
          variant = .originalVideo
        } else if profile.contains("CAM_ORG") || (["jpg", "jpeg"].contains(ext) && prefix == "DO") {
          variant = .originalJPEG
        } else {
          continue
        }
        if resources.contains(where: { $0.variant == variant }) { continue }
        let size = r.attrs["size"].flatMap(Int64.init)
        if let size, size < 0 || size > 1_000_000_000_000 { throw Fault.malformed }
        let fields = info.components(separatedBy: ":")
        resources.append(
          .init(url, variant, size, fields.count > 2 ? fields[2] : "", session: session))
        if variant.original { dimensions = r.attrs["resolution"] ?? dimensions }
      }
      let title = item["title"]
      assets.append(
        .init(
          id: id, filename: title.isEmpty ? id : title, captured: item["date"],
          dimensions: dimensions, resources: resources))
    }
  }
}
