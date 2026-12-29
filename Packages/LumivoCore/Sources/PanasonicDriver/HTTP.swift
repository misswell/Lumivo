import CameraCore
import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

public struct Timing: Codable, Sendable {
  public let dns: Double?, connection: Double?, ttfb: Double?, transfer: Double?, bytes: Int64
}
private final class Exchange: @unchecked Sendable {
  let sink: any Sink, continuation: CheckedContinuation<Void, Error>
  var failure: Error?
  init(_ sink: any Sink, _ continuation: CheckedContinuation<Void, Error>) {
    self.sink = sink
    self.continuation = continuation
  }
}
// Exchange callbacks run only on the serial delegate queue. Task registration uses a lock.
/// One instance per URLSession. The owning driver serializes delegate callbacks
/// and supplies its own trust policy. No response body is buffered by the router.
public final class CameraDataStream: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  public func send(_ request: URLRequest, in session: URLSession, into sink: any Sink) async throws {
    try Task.checkCancellation()
    let t = session.dataTask(with: request)
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
        lock.withLock { active[t.taskIdentifier] = Exchange(sink, c) }
        if Task.isCancelled { t.cancel() } else { t.resume() }
      }
    } onCancel: {
      // A cancellation callback must not beat registration of its continuation.
      // If registration is still pending, the synchronous check above handles it.
      if self.lookup(t) != nil { t.cancel() }
    }
  }

  fileprivate let lock = NSLock()
  private var active: [Int: Exchange] = [:]
  fileprivate var metrics: [Timing] = []
  private func lookup(_ task: URLSessionTask) -> Exchange? { lock.withLock { active[task.taskIdentifier] } }
  public func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) { completionHandler(nil) }
  public func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let e = lookup(dataTask), let r = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      return
    }
    do {
      try e.sink.start(
        Reply(
          r.statusCode, length: r.expectedContentLength < 0 ? nil : r.expectedContentLength,
          range: r.value(forHTTPHeaderField: "Content-Range"), mime: r.mimeType ?? "",
          etag: r.value(forHTTPHeaderField: "ETag"),
          modified: r.value(forHTTPHeaderField: "Last-Modified")))
      completionHandler(.allow)
    } catch {
      e.failure = error
      completionHandler(.cancel)
    }
  }
  public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard let e = lookup(dataTask), e.failure == nil else { return }
    do { try e.sink.write(data) } catch {
      e.failure = error
      dataTask.cancel()
    }
  }
  public func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting stats: URLSessionTaskMetrics
  ) {
    func interval(_ start: Date?, _ end: Date?) -> Double? {
      guard let start, let end else { return nil }
      return end.timeIntervalSince(start)
    }
    guard let t = stats.transactionMetrics.last else { return }
    lock.withLock {
      if metrics.count >= 2048 { metrics.removeFirst(256) }
      metrics.append(
        Timing(
          dns: interval(t.domainLookupStartDate, t.domainLookupEndDate),
          connection: interval(t.connectStartDate, t.connectEndDate),
          ttfb: interval(t.requestStartDate, t.responseStartDate),
          transfer: interval(t.responseStartDate, t.responseEndDate),
          bytes: task.countOfBytesReceived))
    }
  }
  public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    guard let e = lock.withLock({ active.removeValue(forKey: task.taskIdentifier) }) else { return }
    if let reason = e.failure ?? error {
      e.continuation.resume(throwing: reason)
    } else {
      e.continuation.resume()
    }
  }
}
final class SmallBody: Sink, @unchecked Sendable {
  var data = Data()
  func start(_ r: Reply) throws {
    switch r.status {
    case 200:
      if let length = r.length, length > 2_097_152 { throw Fault.limit }
    case 401, 403: throw Fault.denied
    case 429, 503: throw Fault.busy
    case 500...599: throw Fault.transient
    default: throw Fault.malformed
    }
  }
  func write(_ chunk: Data) throws {
    guard data.count + chunk.count <= 2_097_152 else { throw Fault.limit }
    data.append(chunk)
  }
}
final class HTTP: Sendable {
  private let router = CameraDataStream(), session: URLSession
  init(limit: Int = 1) {
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = nil
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.allowsCellularAccess = false
    config.timeoutIntervalForRequest = 15
    config.httpMaximumConnectionsPerHost = limit
    let q = OperationQueue()
    q.maxConcurrentOperationCount = 1
    session = URLSession(configuration: config, delegate: router, delegateQueue: q)
  }
  deinit { session.invalidateAndCancel() }
  var timings: [Timing] { router.lock.withLock { router.metrics } }
  func send(_ request: URLRequest, _ sink: any Sink) async throws {
    try await router.send(request, in: session, into: sink)
  }
  func small(_ request: URLRequest) async throws -> Data {
    let body = SmallBody()
    try await send(request, body)
    return body.data
  }
}
