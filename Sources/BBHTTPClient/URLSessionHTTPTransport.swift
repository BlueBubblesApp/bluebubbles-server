//  URLSessionHTTPTransport
//  The one `HTTPTransport` that reaches the network.
//
//  ONE session with ONE delegate, and each request's policy looked up by task. The redirect
//  decision, the size cap and download progress are all delegate callbacks, and a delegate is
//  set per session; the alternative of a session per request (what the webhook poster and the
//  tool downloader each did) throws away the connection pool on every call and needs
//  invalidating every time or it leaks its delegate.
//
//  The session is ephemeral with caching off. Every client here asked for a fresh answer
//  (`reloadIgnoringLocalCacheData` on each request): an update check or an entitlement served
//  from a cache is not a check. No cookies are kept: none of the services expect a session.
//
//  A download is written to its destination INSIDE `didFinishDownloadingTo`, synchronously:
//  the file at `location` is deleted the moment that method returns, so a move from a task
//  races the deletion and loses the download some of the time.

import BBCore
import Foundation

#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

package final class URLSessionHTTPTransport: HTTPTransport {

  private let session: URLSession
  private let delegate: SessionDelegate

  /// - Parameter configuration: the session's configuration. A test passes one whose
  ///   `protocolClasses` answer in-process.
  package init(configuration: URLSessionConfiguration = URLSessionHTTPTransport.configuration()) {
    let delegate = SessionDelegate()
    self.delegate = delegate
    self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
  }

  /// Finishes what is in flight and then releases the delegate, which the session otherwise
  /// holds for as long as the process runs.
  deinit { session.finishTasksAndInvalidate() }

  /// Ephemeral, uncached and cookieless; see the file header.
  package static func configuration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    return configuration
  }

  package func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    try await run(session.dataTask(with: Self.urlRequest(for: request)), request, download: nil)
  }

  package func download(
    _ request: HTTPRequest,
    to destination: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> HTTPResponse {
    try await run(
      session.downloadTask(with: Self.urlRequest(for: request)), request,
      download: TaskState.Download(destination: destination, progress: progress))
  }

  private func run(
    _ task: URLSessionTask, _ request: HTTPRequest, download: TaskState.Download?
  ) async throws -> HTTPResponse {
    let outcome = OnceContinuation<HTTPResponse>()
    delegate.track(
      task,
      TaskState(
        redirects: request.redirects,
        // A download streams to disk, so the cap that protects memory does not apply to it.
        limit: download == nil ? request.maximumResponseBytes : nil,
        timeout: request.timeout, download: download, outcome: outcome))
    return try await withTaskCancellationHandler {
      task.resume()
      return try await outcome.value()
    } onCancel: {
      task.cancel()
    }
  }

  static func urlRequest(for request: HTTPRequest) -> URLRequest {
    var urlRequest = URLRequest(url: request.url)
    urlRequest.httpMethod = request.method
    urlRequest.httpBody = request.body
    for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
    urlRequest.timeoutInterval = request.timeout.timeInterval
    urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
    return urlRequest
  }
}

// MARK: - Per-task state

/// What one task was asked for, and what has arrived for it so far.
struct TaskState: Sendable {
  struct Download: Sendable {
    let destination: URL
    let progress: @Sendable (Double) -> Void
  }

  let redirects: HTTPRequest.Redirects
  /// Nil for a download.
  let limit: Int?
  let timeout: Duration
  let download: Download?
  let outcome: OnceContinuation<HTTPResponse>
  var body = Data()
  var exceededLimit = false
  var moveError: (any Error)?
  var lastReported: Double = 0
}

/// The session's delegate: the policy of every task in flight, by task identifier.
private final class SessionDelegate: NSObject, URLSessionDataDelegate, URLSessionDownloadDelegate,
  Sendable
{
  private let tasks = Locked<[Int: TaskState]>([:])

  func track(_ task: URLSessionTask, _ state: TaskState) {
    tasks.withLock { $0[task.taskIdentifier] = state }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    let policy =
      tasks.withLock { $0[task.taskIdentifier]?.redirects } ?? .followDroppingCredentialsOffHost
    completionHandler(
      Self.redirectedRequest(
        policy: policy,
        original: task.originalRequest?.url,
        previous: response.url,
        new: request))
  }

  /// Resolves the next `URLRequest` for a 3xx redirect, or `nil` to refuse and return the 3xx.
  private static func redirectedRequest(
    policy: HTTPRequest.Redirects,
    original: URL?,
    previous: URL?,
    new request: URLRequest
  ) -> URLRequest? {
    switch policy {
    case .refuse:
      // `nil` hands the 3xx back as the task's response, so it reaches the caller as the
      // answer it is rather than being followed.
      return nil
    case .follow:
      return request
    case .followSameOriginOnly:
      return isSameOrigin(original, request.url) ? request : nil
    case .followDroppingCredentialsOffHost:
      // Never silently downgrade an `https` request to plaintext on redirect.
      if isHTTPSDowngrade(from: original, to: request.url)
        || isHTTPSDowngrade(from: previous, to: request.url)
      {
        return nil
      }
      var next = request
      if !isSameOrigin(original, next.url), !isSameHostHTTPSUpgrade(from: original, to: next.url) {
        next.setValue(nil, forHTTPHeaderField: "Authorization")
        next.setValue(nil, forHTTPHeaderField: "Proxy-Authorization")
        next.setValue(nil, forHTTPHeaderField: "Cookie")
      }
      return next
    }
  }

  private static func isHTTPSDowngrade(from source: URL?, to target: URL?) -> Bool {
    source?.scheme?.lowercased() == "https" && target?.scheme?.lowercased() != "https"
  }

  private static func isSameHostHTTPSUpgrade(from source: URL?, to target: URL?) -> Bool {
    guard source?.scheme?.lowercased() == "http",
      target?.scheme?.lowercased() == "https",
      let sourceHost = source?.host?.lowercased(),
      let targetHost = target?.host?.lowercased(),
      sourceHost == targetHost
    else { return false }
    return source?.port == nil && target?.port == nil
  }

  private static func isSameOrigin(_ lhs: URL?, _ rhs: URL?) -> Bool {
    guard let lhs, let rhs,
      let lhsScheme = lhs.scheme?.lowercased(),
      let rhsScheme = rhs.scheme?.lowercased(),
      let lhsHost = lhs.host?.lowercased(),
      let rhsHost = rhs.host?.lowercased()
    else { return false }
    return lhsScheme == rhsScheme
      && lhsHost == rhsHost
      && effectivePort(of: lhs, scheme: lhsScheme) == effectivePort(of: rhs, scheme: rhsScheme)
  }

  private static func effectivePort(of url: URL, scheme: String) -> Int? {
    if let port = url.port { return port }
    switch scheme {
    case "https": return 443
    case "http": return 80
    default: return nil
    }
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    // Refused before a byte of the body is read when the server says up front how big it is.
    let expected = response.expectedContentLength
    let tooLarge = tasks.withLock { tasks -> Bool in
      guard let limit = tasks[dataTask.taskIdentifier]?.limit, expected > limit else {
        return false
      }
      tasks[dataTask.taskIdentifier]?.exceededLimit = true
      return true
    }
    completionHandler(tooLarge ? .cancel : .allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    let tooLarge = tasks.withLock { tasks -> Bool in
      guard var state = tasks[dataTask.taskIdentifier] else { return false }
      if let limit = state.limit, state.body.count + data.count > limit {
        state.exceededLimit = true
        state.body = Data()
        tasks[dataTask.taskIdentifier] = state
        return true
      }
      state.body.append(data)
      tasks[dataTask.taskIdentifier] = state
      return false
    }
    if tooLarge { dataTask.cancel() }
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didWriteData bytesWritten: Int64,
    totalBytesWritten: Int64,
    totalBytesExpectedToWrite: Int64
  ) {
    guard totalBytesExpectedToWrite > 0 else { return }
    let fraction = min(1.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    // Stepped, because this crosses into the UI and a callback per packet is thousands of
    // hops for one download.
    let report = tasks.withLock { tasks -> (@Sendable (Double) -> Void)? in
      guard var state = tasks[downloadTask.taskIdentifier], let download = state.download,
        fraction - state.lastReported >= 0.01 || fraction >= 1.0
      else { return nil }
      state.lastReported = fraction
      tasks[downloadTask.taskIdentifier] = state
      return download.progress
    }
    report?(fraction)
  }

  func urlSession(
    _ session: URLSession,
    downloadTask: URLSessionDownloadTask,
    didFinishDownloadingTo location: URL
  ) {
    guard
      let destination = tasks.withLock({ $0[downloadTask.taskIdentifier]?.download })?
        .destination
    else { return }
    // Synchronously; see the file header.
    do {
      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: location, to: destination)
    } catch {
      tasks.withLock { $0[downloadTask.taskIdentifier]?.moveError = error }
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: (any Error)?
  ) {
    guard let state = tasks.withLock({ $0.removeValue(forKey: task.taskIdentifier) }) else {
      return
    }
    state.outcome.resume(with: Self.result(of: task, state, error))
  }

  private static func result(
    of task: URLSessionTask, _ state: TaskState, _ error: (any Error)?
  ) -> Result<HTTPResponse, any Error> {
    if state.exceededLimit, let limit = state.limit {
      return .failure(HTTPTransportError.responseTooLarge(limit: limit))
    }
    if let error {
      return .failure(translate(error, timeout: state.timeout))
    }
    if let moveError = state.moveError { return .failure(moveError) }
    guard let http = task.response as? HTTPURLResponse else {
      return .failure(HTTPTransportError.unreachable("The server's answer was not HTTP."))
    }
    var headers: [String: String] = [:]
    for (key, value) in http.allHeaderFields {
      if let key = key as? String, let value = value as? String { headers[key] = value }
    }
    return .success(HTTPResponse(status: http.statusCode, headers: headers, body: state.body))
  }

  /// The platform's failure as this module's, keeping the platform's sentence.
  ///
  /// A canceled task is the caller's cancellation (the only other cancel, the size cap, is
  /// answered above), so it is a `CancellationError` rather than a failure to report.
  private static func translate(_ error: any Error, timeout: Duration) -> any Error {
    guard let urlError = error as? URLError else {
      return HTTPTransportError.unreachable(DiagnosticText.sentence(for: error))
    }
    switch urlError.code {
    case .cancelled: return CancellationError()
    case .timedOut: return HTTPTransportError.timedOut(after: timeout)
    default: return HTTPTransportError.unreachable(DiagnosticText.sentence(for: urlError))
    }
  }
}

extension Duration {
  /// Seconds, for the Foundation APIs that take a `TimeInterval`.
  fileprivate var timeInterval: TimeInterval {
    let (seconds, attoseconds) = components
    return TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
  }
}
