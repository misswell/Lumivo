import CameraCore
import Foundation
import PanasonicDriver
import TransferCore
import TransferStore

struct Entry: Codable { let id: String, variant: ResourceVariant, sha256: String? }
struct Report: Codable {
  let model: String, firmware: String, environment: String, date: Date
  let concurrency: Int, bytes: Int64, seconds: Double, MBps: Double, p50: Double, p95: Double
  let sha256: [String], durations: [Double], requests: [Timing], verifiedAgainstManifest: Bool
}
struct Files: Exporter {
  func save(_ originals: [Item], from root: URL) async throws -> [UUID: String] { [:] }
}
final class RangeCheck: Sink, @unchecked Sendable {
  var reply: Reply?
  func start(_ r: Reply) throws {
    reply = r
    throw Fault.limit
  }
  func write(_ data: Data) throws { throw Fault.limit }
}
@main struct Probe {
  static func main() async {
    do { try await run() } catch {
      let safe =
        (error as? Fault)?.rawValue
        ?? ((error as? URLError).map { "network \($0.errorCode)" } ?? "input or I/O")
      print("LumivoProbe: \(safe)")
      exit(1)
    }
  }
  static func run() async throws {
    let args = Array(CommandLine.arguments.dropFirst())
    func option(_ key: String) -> String? {
      guard let i = args.firstIndex(of: "--" + key), i + 1 < args.count else { return nil }
      return args[i + 1]
    }
    guard let mode = args.first,
      ["discover", "inspect", "list", "fetch", "probe-range", "benchmark"].contains(mode)
    else { throw Fault.invalidInput }
    if mode == "discover", option("host") == nil {
      let peers = try discover()
      for host in peers.sorted() { print("MediaServer candidate (unverified)", host) }
      if peers.isEmpty { print("No SSDP response. Use inspect --host <camera-ip>.") }
      return
    }
    guard let host = option("host"), let limit = Int(option("limit") ?? "50"),
      (1...500).contains(limit)
    else { throw Fault.invalidInput }
    let pair = option("concurrency") == "2"
    guard
      (option("concurrency") ?? "1") == "1"
        || (pair && mode == "benchmark" && args.contains("--allow-experimental-concurrency")
          && option("serial-evidence") != nil)
    else { throw Fault.unsupported }
    let port = Int(option("port") ?? "")
    let ep = try CameraEndpoint(
      host, control: Int(option("control") ?? "") ?? port ?? 80,
      directory: Int(option("directory") ?? "") ?? port ?? 60606,
      files: Int(option("files") ?? "") ?? port ?? 50001)
    let defaults = UserDefaults.standard
    let client = defaults.string(forKey: "LumivoClient").flatMap(UUID.init(uuidString:)) ?? UUID()
    defaults.set(client.uuidString, forKey: "LumivoClient")
    let driver = Panasonic(probeClient: client, experimentalPair: pair)
    let s = try await driver.connect(to: ep)
    print("\(s.model) fw=\(s.firmware) idSource=UDN authorization=ok S9=unverified default=1")
    if ["inspect", "discover"].contains(mode) { return }
    var manifest = [Entry]()
    if mode == "benchmark" {
      guard let path = option("manifest") else { throw Fault.invalidInput }
      manifest = try JSONDecoder().decode(
        [Entry].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
      guard !manifest.isEmpty else { throw Fault.invalidInput }
      if pair {
        let folder = URL(fileURLWithPath: option("serial-evidence")!)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard s.firmware != "unknown", manifest.count >= 2 else { throw Fault.unsupported }
        for name in ["1", "2", "3", "stress"] {
          let record = try decoder.decode(
            Report.self, from: Data(contentsOf: folder.appendingPathComponent(name + ".json")))
          guard record.concurrency == 1, record.model == s.model, record.firmware == s.firmware,
            record.verifiedAgainstManifest
          else { throw Fault.unsupported }
          if name == "stress" {
            guard record.seconds >= 1800 || record.sha256.count >= 500 else {
              throw Fault.unsupported
            }
          } else if record.sha256 != manifest.compactMap({ $0.sha256?.lowercased() })
            || record.sha256.count != manifest.count
          {
            throw Fault.unsupported
          }
        }
      }
    } else if mode != "list" {
      guard let id = option("asset-id"),
        let v = ResourceVariant(rawValue: option("variant") ?? "originalJPEG")
      else { throw Fault.invalidInput }
      manifest = [Entry(id: id, variant: v, sha256: nil)]
    }
    var catalog = [String: CameraAsset]()
    var cursor: String?
    var wanted = Set(manifest.map(\.id))
    repeat {
      let page = try await driver.listAssets(cursor: cursor, limit: limit)
      for a in page.assets {
        catalog[a.id] = a
        wanted.remove(a.id)
        if mode == "list" {
          print(
            a.id, a.filename,
            a.originals.map { $0.variant.rawValue + "=" + ($0.size.map(String.init) ?? "?") }
              .joined(separator: " "))
          if catalog.count >= limit { return }
        }
      }
      cursor = page.next
    } while cursor != nil && (mode == "list" || !wanted.isEmpty)
    if mode == "list" { return }
    guard wanted.isEmpty else { throw Fault.changed }
    let job = UUID()
    let items = try manifest.map { entry -> Item in
      guard let a = catalog[entry.id],
        let r = a.originals.first(where: { $0.variant == entry.variant })
      else { throw Fault.unsupported }
      return Item(job: job, session: s, asset: a, resource: r, destination: .files)
    }
    if mode == "probe-range" {
      let x = items[0]
      let sink = RangeCheck()
      let r = try await driver.resolveResource(assetID: x.remote, variant: x.variant)
      guard let offset = Int64(option("offset") ?? "1"), offset > 0 else {
        throw Fault.invalidInput
      }
      do { try await driver.read(r, offset: offset, validator: nil, into: sink) } catch Fault.limit
      {}
      guard let reply = sink.reply else { throw Fault.malformed }
      print(
        "HTTP", reply.status, "Content-Range", reply.range ?? "absent",
        "(headers only; integrity unverified)")
      return
    }
    let root = URL(fileURLWithPath: option("output") ?? "bench-data", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let store = try Store(root.appendingPathComponent("history.sqlite"))
    let engines = (0..<(pair ? 2 : 1)).map { _ in Engine(driver: driver, store: store, root: root) }
    var times = [Double]()
    var hashes = [String]()
    var bytes: Int64 = 0
    let start = ProcessInfo.processInfo.systemUptime
    for startIndex in stride(from: 0, to: items.count, by: engines.count) {
      let batch = Array(items.dropFirst(startIndex).prefix(engines.count))
      let results = try await withThrowingTaskGroup(
        of: (Int, Double, Int64, String, Int64, Bool).self
      ) { group in
        for (lane, item) in batch.enumerated() {
          let engine = engines[lane]
          let expected = manifest[startIndex + lane].sha256
          group.addTask {
            let t = ProcessInfo.processInfo.systemUptime
            try await engine.run([item], session: s, exporter: Files(), retries: 0)
            guard let done = try await store.item(item.id), done.state == .completed,
              let sha = done.sha, expected.map({ $0.lowercased() == sha }) ?? true
            else { throw Fault.integrity }
            return (
              lane, ProcessInfo.processInfo.systemUptime - t, engine.meter.sample().received, sha,
              done.done, done.expected != nil
            )
          }
        }
        var rows = [(Int, Double, Int64, String, Int64, Bool)]()
        for try await value in group { rows.append(value) }
        return rows.sorted { $0.0 < $1.0 }
      }
      for (lane, time, received, sha, done, known) in results {
        times.append(time)
        bytes += received
        hashes.append(sha)
        print(
          batch[lane].path(root).lastPathComponent, done, sha, known ? "length checked" : "EOF only"
        )
      }
    }
    let duration = ProcessInfo.processInfo.systemUptime - start
    let raw = times
    times.sort()
    let result = Report(
      model: s.model, firmware: s.firmware,
      environment: ProcessInfo.processInfo.operatingSystemVersionString, date: Date(),
      concurrency: engines.count, bytes: bytes, seconds: duration,
      MBps: Double(bytes) / 1e6 / duration, p50: times[(times.count - 1) / 2],
      p95: times[Int(ceil(Double(times.count) * 0.95)) - 1], sha256: hashes, durations: raw,
      requests: await driver.timings,
      verifiedAgainstManifest: manifest.allSatisfy { $0.sha256 != nil })
    print("MB/s", result.MBps, "job", job.uuidString)
    if let path = option("report") {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      encoder.dateEncodingStrategy = .iso8601
      try encoder.encode(result).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
  }
}
