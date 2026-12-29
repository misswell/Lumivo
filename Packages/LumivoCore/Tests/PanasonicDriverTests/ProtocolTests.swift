import CameraCore
import Foundation
import Testing

@testable import PanasonicDriver

@Test func boundedXML() {
  for xml in [
    "<!DOCTYPE a [<!ENTITY x SYSTEM 'file:///etc/passwd'>]><a>&x;</a>",
    String(repeating: "<z>", count: 40) + String(repeating: "</z>", count: 40),
    String(repeating: "x", count: 2_097_153),
  ] {
    #expect(throws: Fault.self) { try Node.parse(Data(xml.utf8)) }
  }
}
@Test func didl() throws {
  let ep = try CameraEndpoint("10.0.1.1")
  let xml = """
    <root><Result><DIDL-Lite xmlns:dc="urn:title"><container id="a"><dc:title>DCIM</dc:title></container><item id="b"><dc:title>A</dc:title>
    <res protocolInfo="http-get:*:image/jpeg:CAM_TN">/tn.jpg</res>
    <res>/DL1.jpg</res><res>/unknown.jpg</res><res>/a.rw2</res><res>/a.rw2</res><res size="4294967299">/DO1.jpg</res></item>
    </DIDL-Lite></Result><NumberReturned>2</NumberReturned><TotalMatches>30</TotalMatches></root>
    """
  let list = try Listing(data: Data(xml.utf8), endpoint: ep, session: nil)
  #expect(
    list.assets.first?.resources.map(\.variant) == [
      .thumbnail, .preview, .originalRAW, .originalJPEG,
    ])
  #expect(list.folderTitles["a"] == "DCIM")
  #expect(list.folders == ["a"] && list.total == 30 && list.returned == 2)
  #expect(list.assets.first?.originals.map(\.variant) == [.originalRAW, .originalJPEG])
  #expect(list.assets.first?.originals.first?.size == nil)
  #expect(list.assets.first?.originals.last?.size == 4_294_967_299)
  #expect(throws: Fault.unsafeURL) {
    try Listing(
      data: Data(xml.replacingOccurrences(of: "/tn.jpg", with: "http://1.1.1.1/a").utf8),
      endpoint: ep, session: nil)
  }
}
@Test func bodyLimit() throws {
  let s = SmallBody()
  #expect(throws: Fault.limit) { try s.write(Data(count: 2_097_153)) }
  #expect(throws: Fault.busy) { try s.start(Reply(503)) }
}
