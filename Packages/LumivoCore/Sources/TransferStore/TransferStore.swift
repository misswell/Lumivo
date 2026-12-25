import CSQLite
import CameraCore
import Foundation

private final class Connection {
  let db: OpaquePointer
  init(_ url: URL) throws {
    var ptr: OpaquePointer?
    guard sqlite3_open(url.path, &ptr) == SQLITE_OK, let ptr else {
      sqlite3_close(ptr)
      throw Fault.store
    }
    db = ptr
    try exec("PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL; PRAGMA busy_timeout=3000")
    let version = try prepare("PRAGMA user_version")
    defer { sqlite3_finalize(version) }
    guard sqlite3_step(version) == SQLITE_ROW else { throw Fault.store }
    let current = sqlite3_column_int(version, 0)
    sqlite3_reset(version)
    guard current <= 1 else { throw Fault.store }
    if current == 0 {
      try exec(
        """
        BEGIN IMMEDIATE;
        CREATE TABLE job_items(id TEXT PRIMARY KEY,job TEXT,device TEXT,scope TEXT,remote TEXT,variant TEXT,size INTEGER,captured TEXT,state TEXT,sha TEXT,record BLOB NOT NULL);
        CREATE INDEX media ON job_items(device,scope,remote,variant,size,captured);
        CREATE INDEX content ON job_items(sha);
        CREATE TABLE import_receipts(item TEXT,destination TEXT,status TEXT,photo_id TEXT,updated INTEGER,PRIMARY KEY(item,destination));
        PRAGMA user_version=1;
        COMMIT;
        """)
    }
  }
  deinit { sqlite3_close(db) }
  func exec(_ sql: String) throws {
    guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Fault.store }
  }
  func prepare(_ sql: String) throws -> OpaquePointer {
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
      throw Fault.store
    }
    return stmt
  }
  func bind(_ values: [String?], _ stmt: OpaquePointer) throws {
    for (i, value) in values.enumerated() {
      guard
        sqlite3_bind_text(
          stmt, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
          == SQLITE_OK
      else { throw Fault.store }
    }
  }
  func insert(_ query: String, _ values: [String?]) throws {
    let stmt = try prepare(query)
    defer { sqlite3_finalize(stmt) }
    try bind(values, stmt)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Fault.store }
  }
}
public actor Store: Ledger {
  private let c: Connection
  public init(_ url: URL) throws { c = try Connection(url) }
  public func save(_ items: [Item]) throws {
    try c.exec("BEGIN IMMEDIATE")
    do {
      for x in items {
        let record = String(decoding: try JSONEncoder().encode(x), as: UTF8.self)
        try c.insert(
          "INSERT INTO job_items VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state,size=excluded.size,sha=excluded.sha,record=excluded.record",
          [
            x.id.uuidString, x.job.uuidString, x.device, x.scope, x.remote, x.variant.rawValue,
            x.expected.map(String.init), x.date, x.state.rawValue, x.sha, record,
          ])
        if [.importing, .completed, .importUnknown, .failed].contains(x.state) {
          try c.insert(
            "INSERT OR REPLACE INTO import_receipts VALUES(?,?,?,?,unixepoch())",
            [x.id.uuidString, x.destination.rawValue, x.state.rawValue, x.photoID])
        }
      }
      try c.exec("COMMIT")
    } catch {
      try? c.exec("ROLLBACK")
      throw error
    }
  }
  public func item(_ id: UUID) throws -> Item? { try records(id).first }
  public func all() throws -> [Item] { try records(nil) }
  private func records(_ id: UUID?) throws -> [Item] {
    let stmt = try c.prepare(
      "SELECT record FROM job_items " + (id == nil ? "ORDER BY rowid" : "WHERE id=?"))
    defer { sqlite3_finalize(stmt) }
    if let id { try c.bind([id.uuidString], stmt) }
    var result = [Item]()
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_DONE: return result
      case SQLITE_ROW:
        guard let text = sqlite3_column_text(stmt, 0) else { throw Fault.store }
        result.append(try JSONDecoder().decode(Item.self, from: Data(String(cString: text).utf8)))
      default: throw Fault.store
      }
    }
  }
  public func reconcile(root: URL) throws -> [Item] {
    var items = try all()
    for i in items.indices {
      var item = items[i]
      switch item.state {
      case .importing: item.state = .importUnknown
      case .downloading, .verifying, .queued, .resolving, .paused, .readyToImport:
        let final = item.path(root)
        if let sha = item.sha, fileSize(final) > 0, try digest(file: final) == sha {
          item.done = fileSize(final)
          item.state = .readyToImport
        } else {
          item.done = fileSize(item.path(root, part: true))
          item.state = .paused
        }
      default: continue
      }
      items[i] = item
    }
    try save(items)
    return items
  }
}
