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
    guard current <= 2 else { throw Fault.store }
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
    if current < 2 {
      try exec(
        """
        BEGIN IMMEDIATE;
        CREATE TABLE preferences(device TEXT, key TEXT, value TEXT NOT NULL, PRIMARY KEY(device,key));
        CREATE TABLE attempts(device TEXT, item TEXT, state TEXT, reason TEXT, at INTEGER);
        CREATE INDEX attempt_device ON attempts(device);
        INSERT INTO attempts SELECT device,id,state,NULL,unixepoch() FROM job_items
          WHERE state IN ('failed','paused','cancelled','importUnknown');
        CREATE TRIGGER record_attempt AFTER UPDATE OF state ON job_items
          WHEN NEW.state != OLD.state AND NEW.state IN ('failed','paused','cancelled','importUnknown')
          BEGIN
            INSERT INTO attempts VALUES(NEW.device,NEW.id,NEW.state,json_extract(NEW.record,'$.error'),unixepoch());
          END;
        PRAGMA user_version=2;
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
  func insert(_ stmt: OpaquePointer, _ values: [String?]) throws {
    defer {
      sqlite3_reset(stmt)
      sqlite3_clear_bindings(stmt)
    }
    try bind(values, stmt)
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Fault.store }
  }
}
public actor Store: Ledger {
  private let c: Connection
  public init(_ url: URL) throws { c = try Connection(url) }
  // The app has one transfer monitor. Coalesce updates per item between UI ticks.
  private var tracked: [UUID: Item]?
  private var changeOrder = [UUID]()
  public func beginTracking() {
    tracked = [:]
    changeOrder.removeAll(keepingCapacity: true)
  }
  public func takeUpdates(finish: Bool = false) -> [Item] {
    guard let changes = tracked else { return [] }
    tracked = finish ? nil : [:]
    defer { changeOrder.removeAll(keepingCapacity: !finish) }
    return changeOrder.compactMap { changes[$0] }
  }

  // Store the security-scoped bookmark once per device and destination, never in each job.
  public func configure(device: String, key: String, value: Data) throws {
    let stmt = try c.prepare("INSERT OR REPLACE INTO preferences VALUES(?,?,?)")
    defer { sqlite3_finalize(stmt) }
    try c.insert(stmt, [device, key, value.base64EncodedString()])
  }

  public func configuration(device: String, key: String) throws -> Data? {
    let stmt = try c.prepare("SELECT value FROM preferences WHERE device=? AND key=?")
    defer { sqlite3_finalize(stmt) }
    try c.bind([device, key], stmt)
    switch sqlite3_step(stmt) {
    case SQLITE_DONE: return nil
    case SQLITE_ROW:
      guard let raw = sqlite3_column_text(stmt, 0),
        let data = Data(base64Encoded: String(cString: raw)) else { throw Fault.store }
      return data
    default: throw Fault.store
    }
  }

  public func configurations(key: String) throws -> [String: Data] {
    let stmt = try c.prepare("SELECT device,value FROM preferences WHERE key=?")
    defer { sqlite3_finalize(stmt) }
    try c.bind([key], stmt)
    var result = [String: Data]()
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_DONE: return result
      case SQLITE_ROW:
        guard let device = sqlite3_column_text(stmt, 0), let raw = sqlite3_column_text(stmt, 1),
              let data = Data(base64Encoded: String(cString: raw)) else { throw Fault.store }
        result[String(cString: device)] = data
      default: throw Fault.store
      }
    }
  }

  public func interruptions(device: String) throws -> Int {
    let stmt = try c.prepare("SELECT count(*) FROM attempts WHERE device=?")
    defer { sqlite3_finalize(stmt) }
    try c.bind([device], stmt)
    guard sqlite3_step(stmt) == SQLITE_ROW else { throw Fault.store }
    return Int(sqlite3_column_int64(stmt, 0))
  }

  public func clearHistory(device: String, removeProfile: Bool = false) throws {
    guard tracked == nil else { throw Fault.busy }
    try c.exec("BEGIN IMMEDIATE")
    do {
      if removeProfile {
        let check = try c.prepare("SELECT count(*) FROM job_items WHERE device=? AND state NOT IN ('completed','cancelled')")
        defer { sqlite3_finalize(check) }
        try c.bind([device], check)
        guard sqlite3_step(check) == SQLITE_ROW, sqlite3_column_int64(check, 0) == 0 else { throw Fault.busy }
        let remove = try c.prepare("DELETE FROM preferences WHERE device=?")
        defer { sqlite3_finalize(remove) }
        try c.insert(remove, [device])
      }
      let finished = "SELECT id FROM job_items WHERE device=? AND state IN ('completed','cancelled')"
      for sql in [
        "DELETE FROM import_receipts WHERE item IN (\(finished))",
        "DELETE FROM attempts WHERE device=?",
        "DELETE FROM job_items WHERE id IN (\(finished))"
      ] {
        let stmt = try c.prepare(sql)
        defer { sqlite3_finalize(stmt) }
        try c.insert(stmt, [device])
      }
      try c.exec("COMMIT")
    } catch {
      try? c.exec("ROLLBACK")
      throw error
    }
  }

  public func save(_ items: [Item]) throws {
    guard !items.isEmpty else { return }
    try c.exec("BEGIN IMMEDIATE")
    do {
      let job = try c.prepare(
        "INSERT INTO job_items VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET state=excluded.state,size=excluded.size,sha=excluded.sha,record=excluded.record"
      )
      defer { sqlite3_finalize(job) }
      var receipt: OpaquePointer?
      var revision: OpaquePointer?
      defer {
        sqlite3_finalize(receipt)
        sqlite3_finalize(revision)
      }
      let encoder = JSONEncoder()
      for x in items {
        let record = String(decoding: try encoder.encode(x), as: UTF8.self)
        try c.insert(
          job,
          [
            x.id.uuidString, x.job.uuidString, x.device, x.scope, x.remote, x.variant.rawValue,
            x.expected.map(String.init), x.date, x.state.rawValue, x.sha, record,
          ])
        if [.importing, .completed, .importUnknown, .failed].contains(x.state) {
          if receipt == nil {
            receipt = try c.prepare(
              "INSERT OR REPLACE INTO import_receipts VALUES(?,?,?,?,unixepoch())")
          }
          guard let receipt else { throw Fault.store }
          try c.insert(
            receipt,
            [x.id.uuidString, x.destination.rawValue, x.state.rawValue, x.photoID])
        } else if [.readyToImport, .paused, .cancelled].contains(x.state) {
          // Keep an existing intent consistent when preflight stops the batch or
          // the user explicitly allows retry. Do not create a receipt for a download.
          if revision == nil {
            revision = try c.prepare(
              "UPDATE import_receipts SET status=?,updated=unixepoch() WHERE item=? AND destination=?"
            )
          }
          guard let revision else { throw Fault.store }
          try c.insert(revision, [x.state.rawValue, x.id.uuidString, x.destination.rawValue])
        }
      }
      try c.exec("COMMIT")
      if tracked != nil {
        for x in items {
          if tracked?[x.id] == nil { changeOrder.append(x.id) }
          tracked?[x.id] = x
        }
      }
    } catch {
      try? c.exec("ROLLBACK")
      throw error
    }
  }
  public func item(_ id: UUID) throws -> Item? { try records(id).first }
  public func all() throws -> [Item] { try records(nil) }
  public func existingItems(_ ids: [UUID]) async throws -> [UUID: Item] {
    var result: [UUID: Item] = [:]
    result.reserveCapacity(ids.count)
    // Keep the parameter count small, even when a folder includes RAW + JPEG.
    for offset in stride(from: 0, to: ids.count, by: 250) {
      try Task.checkCancellation()
      let chunk = ids[offset..<min(offset + 250, ids.count)]
      let params = Array(repeating: "?", count: chunk.count).joined(separator: ",")
      let stmt = try c.prepare("SELECT record, id FROM job_items WHERE id IN (\(params))")
      defer { sqlite3_finalize(stmt) }
      try c.bind(chunk.map(\.uuidString), stmt)
      for record in try decodeRecords(stmt) { result[record.id] = record }
    }
    return result
  }
  private func records(_ id: UUID?) throws -> [Item] {
    let stmt = try c.prepare(
      "SELECT record, id FROM job_items " + (id == nil ? "ORDER BY rowid" : "WHERE id=?"))
    defer { sqlite3_finalize(stmt) }
    if let id { try c.bind([id.uuidString], stmt) }
    return try decodeRecords(stmt)
  }
  private func decodeRecords(_ stmt: OpaquePointer) throws -> [Item] {
    var result = [Item]()
    let decoder = JSONDecoder()
    while true {
      switch sqlite3_step(stmt) {
      case SQLITE_DONE: return result
      case SQLITE_ROW:
        guard let text = sqlite3_column_text(stmt, 0), let key = sqlite3_column_text(stmt, 1)
        else { throw Fault.store }
        let record = Data(bytes: text, count: Int(sqlite3_column_bytes(stmt, 0)))
        let item = try decoder.decode(Item.self, from: record)
        guard item.id.uuidString == String(cString: key), item.done >= 0,
          item.expected.map({ $0 >= 0 }) ?? true
        else { throw Fault.store }
        result.append(item)
      default: throw Fault.store
      }
    }
  }
  public func reconcile(root: URL) throws -> [Item] {
    var items = try all()
    var changed = [Item]()
    for i in items.indices {
      var item = items[i]
      switch item.state {
      case .importing:
        // A journaled file move is idempotent. A Photos handoff requires explicit review.
        item.state = item.destination == .files && item.targetID != nil ? .paused : .importUnknown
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
      if item.state != items[i].state || item.done != items[i].done {
        items[i] = item
        changed.append(item)
      }
    }
    try save(changed)
    return items
  }
}
