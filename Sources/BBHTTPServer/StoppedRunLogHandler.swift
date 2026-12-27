//  StoppedRunLogHandler
//  Hummingbird's logger, with its reports of an ordinary stop demoted from errors.
//
//  `HTTPListener.stop()` ends the run by canceling its task, for the reason `serve` gives.
//  Hummingbird logs two things at ERROR when that happens: the `CancellationError` its server
//  loop catches, and, when its shutdown handler finds the channel already closed by the
//  cancellation, "Server shutdown error: Already closed". So every restart for a settings
//  change put a red line in the log the person reads, beside an "HTTP API stopped" that says
//  all went well, and sent anyone reading for a fault after one that is not there.
//
//  Its graceful shutdown alone would not log them, and is not used: it waits for every open
//  connection to close, and a client's socket stays open, so a restart would wait on clients.
//
//  Only those exact lines are demoted, to debug. The same messages with any other error are
//  real failures, and stay errors.

import Logging
import NIOCore

struct StoppedRunLogHandler: LogHandler {

  /// What Hummingbird logs when the task running its server is canceled.
  static let canceledRunMessages: Set<String> = [
    "Waiting on child channel: \(CancellationError())",
    "Server shutdown error: \(ChannelError.alreadyClosed)",
  ]

  var base: any LogHandler

  var logLevel: Logger.Level {
    get { base.logLevel }
    set { base.logLevel = newValue }
  }

  var metadata: Logger.Metadata {
    get { base.metadata }
    set { base.metadata = newValue }
  }

  subscript(metadataKey key: String) -> Logger.Metadata.Value? {
    get { base[metadataKey: key] }
    set { base[metadataKey: key] = newValue }
  }

  func log(event: LogEvent) {
    var event = event
    if event.level >= .error, Self.canceledRunMessages.contains(event.message.description) {
      event.level = .debug
      // `Logger` checked the level before the demotion; this is the check for the new one.
      guard event.level >= base.logLevel else { return }
    }
    base.log(event: event)
  }

  /// `logger`, for handing to Hummingbird.
  static func wrapping(_ logger: Logger) -> Logger {
    Logger(label: logger.label) { _ in StoppedRunLogHandler(base: logger.handler) }
  }
}
