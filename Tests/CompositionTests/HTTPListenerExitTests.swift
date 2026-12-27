//  HTTPListenerExitTests
//  A listener that stops on its own has to say so.
//
//  The state this guards against is the worst one this component has, and it is invisible from
//  every direction that normally reports trouble: the process is alive, the service is
//  "started", the UI says running, and there is nothing on the port. Every client gets
//  connection refused, for ever.
//
//  Reported only through `BindingSignal.fail`, it reaches nobody at all: that resumes whoever
//  is waiting on the bind — and after `start()` has returned there is nobody waiting, so the
//  error lands in a stored property that nothing reads again. No log line, no alert, no
//  restart. `health` flips to "not listening", but nothing polls health on a headless
//  install, which is the deployment this server is built for.
//
//  So the assertions here are in two halves, and the second half is what keeps the first one
//  usable: the report must fire when nobody asked for the exit, and must NOT fire on an
//  ordinary stop or a failed bind. A notice that cries wolf on every shutdown is one people
//  learn to ignore, which is as good as no notice.

import BBAuth
import BBHTTPAPI
import BBServiceKit
import BBTestHTTP
import Foundation
import Hummingbird
import Logging
import Testing

import struct os.OSAllocatedUnfairLock

@testable import BBHTTPServer
@testable import BBHandlers
@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("HTTP listener exit reporting", .serialized)
struct HTTPListenerExitTests {

  private actor ExitReports {
    var count = 0
    var descriptions: [String] = []

    func record(_ error: (any Error)?) {
      count += 1
      descriptions.append(error.map { String(describing: $0) } ?? "<no error>")
    }
  }

  /// The health case, pinned, because two readers branch on which one it is.
  ///
  /// It answered `.degraded` until it was measured against its own readers. `.degraded` means
  /// running but not fully functional — `PrivateAPIGatedService` reports it for a Mac with no
  /// helper, which is an ordinary Tuesday — so a listener refusing every connection sat in the
  /// same bucket as a Mac working exactly as configured. `APIReachability` maps `.degraded` to
  /// `.reachable` and showed the address for a dead listener; a recovery pass cannot tell
  /// "retry this" from "leave it alone".
  ///
  /// The registry asks a service for its health only while an instance EXISTS — `performStop`
  /// clears it — so not listening here means it is supposed to be and is not.
  @Test("A listener that is not running reports failed, not degraded")
  func notListeningIsAFailure() async throws {
    let service = HTTPService(
      host: HTTPServiceHost(try await AppContextFixture.make(), handlers: HandlerRegistry()))
    #expect(await service.health == .failed(reason: "not listening"))
  }

  /// The other half of reaching somebody: the liveness poll revives a service that says it
  /// is not alive, so a listener that exited comes back without a person reading the alert.
  @Test("A listener that is not running is not alive, so the liveness poll revives it")
  func notListeningIsNotAlive() async throws {
    let service = HTTPService(
      host: HTTPServiceHost(try await AppContextFixture.make(), handlers: HandlerRegistry()))
    #expect(await service.isAlive == false)
  }

  @Test("An exit nobody asked for is reported")
  func unexpectedExitIsReported() async throws {
    let reports = ExitReports()
    let listener = HTTPListener()

    try await listener.start(
      router: try Self.router(), host: "127.0.0.1", port: 0,
      onUnexpectedExit: { await reports.record($0) })

    await listener.endRunTaskWithoutStopping()

    #expect(await reports.count == 1)
    // And the listener knows it is down, so a later `start()` is not refused as "already
    // running" by a task that has already ended.
    #expect(await !listener.isRunning)
    #expect(await listener.port == nil)
  }

  @Test("An ordinary stop is not reported as a failure")
  func stopIsNotReported() async throws {
    let reports = ExitReports()
    let listener = HTTPListener()

    try await listener.start(
      router: try Self.router(), host: "127.0.0.1", port: 0,
      onUnexpectedExit: { await reports.record($0) })
    await listener.stop()

    #expect(await reports.count == 0)
    #expect(await !listener.isRunning)
  }

  /// The log's half of the same rule: a stop is canceled, Hummingbird logs the cancellation
  /// at error, and a red line on every settings restart is a fault nobody has. See
  /// `StoppedRunLogHandler`.
  @Test("An ordinary stop logs no error")
  func stopLogsNoError() async throws {
    let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
    let listener = HTTPListener(
      logger: Logger(label: "test.http") { _ in CapturedLines(lines: lines) })

    try await listener.start(
      router: try Self.router(), host: "127.0.0.1", port: 0, onUnexpectedExit: { _ in })
    await listener.stop()

    let errors = lines.withLock { $0 }.filter { $0.hasPrefix("error") }
    #expect(errors.isEmpty, "\(errors)")
    // Kept, below the level a person reads.
    let demoted = StoppedRunLogHandler.canceledRunMessages.map { "debug: \($0)" }
    #expect(lines.withLock { $0 }.contains { demoted.contains($0) })
  }

  @Test("The same line with a real error stays an error")
  func realFailureStaysAnError() {
    let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
    let logger = StoppedRunLogHandler.wrapping(
      Logger(label: "test.http") { _ in CapturedLines(lines: lines) })

    logger.error("Waiting on child channel: \(POSIXError(.ECONNRESET))")

    #expect(lines.withLock { $0 }.allSatisfy { $0.hasPrefix("error") })
    #expect(lines.withLock { $0 }.count == 1)
  }

  @Test("A failed bind is not reported as an unexplained exit")
  func bindFailureIsNotReported() async throws {
    // The caller is told by a thrown error, which is a better report than this one: it names
    // the port and, for the common cause, says another process holds it. Reporting the run
    // task's cancellation on top of that would be a second, vaguer notice for one problem.
    //
    // The port is the one the kernel just assigned rather than a guess: a guessed port that
    // happened to be free would bind successfully and never reach the claim under test.
    let reports = ExitReports()
    try await TestHTTPServer.run(registry: TestHTTPServer.registry()) { taken in
      let listener = HTTPListener()

      await #expect(throws: (any Error).self) {
        try await listener.start(
          router: try Self.router(), host: "127.0.0.1", port: taken,
          onUnexpectedExit: { await reports.record($0) })
      }
    }

    #expect(await reports.count == 0)
  }

  @Test("Stopping after an unexpected exit does not report a second time")
  func stopAfterUnexpectedExitIsQuiet() async throws {
    // The registry stops every service on shutdown, including one that already died. Without
    // the handler being cleared, that second pass would raise the alert again on a listener
    // nobody expects to be listening.
    let reports = ExitReports()
    let listener = HTTPListener()

    try await listener.start(
      router: try Self.router(), host: "127.0.0.1", port: 0,
      onUnexpectedExit: { await reports.record($0) })

    await listener.endRunTaskWithoutStopping()
    await listener.stop()

    #expect(await reports.count == 1)
  }

  /// A router with placeholders for the base table rather than the shipping registry, on
  /// purpose: these tests bind a real port, and the real handlers act on this Mac.
  private static func router() throws -> Router<BBRequestContext> {
    try TestHTTPServer.placeholderRouter()
  }
}

private struct CapturedLines: LogHandler {
  let lines: OSAllocatedUnfairLock<[String]>
  var metadata: Logger.Metadata = [:]
  var logLevel: Logger.Level = .trace
  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { metadata[key] }
    set { metadata[key] = newValue }
  }
  func log(event: LogEvent) {
    lines.withLock { $0.append("\(event.level): \(event.message)") }
  }
}
