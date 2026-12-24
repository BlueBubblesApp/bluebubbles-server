//  PrivateAPIStatusSummary
//  What the Private API status card says: whether the helper is actually answering, as
//  opposed to switched on.
//
//  Off the view so the four answers can be asserted; they were `private var`s on
//  `PrivateAPIStatusCard`. The distinction they draw is the whole reason the card exists:
//  injection quits and relaunches somebody else's app and waits for a helper inside it to
//  call back, any of which can fail or never finish while every switch on the page still
//  reads "on".

import BBPrivateAPI

package struct PrivateAPIStatusSummary: Equatable {

  /// How the last start went, or nil when there is no runtime to ask: the server is not
  /// running, or it is and neither switch is on, so nothing was started.
  package let outcome: PrivateAPIRuntime.StartOutcome?
  package let isConnected: Bool
  /// Whether the server is up, which is what tells the two meanings of "no runtime" apart.
  package let serverIsRunning: Bool
  /// What the helper reported reading and not finding on this macOS, by name
  /// (`HelperMissingSelector`'s description). Empty on a release the helper was written for.
  package var missingSelectors: [String] = []

  package init(
    outcome: PrivateAPIRuntime.StartOutcome?, isConnected: Bool, serverIsRunning: Bool,
    missingSelectors: [String] = []
  ) {
    self.outcome = outcome
    self.isConnected = isConnected
    self.serverIsRunning = serverIsRunning
    self.missingSelectors = missingSelectors
  }

  /// Whether a connected helper is answering some reads with defaults, which is the one
  /// state where "connected" alone overstates what works.
  private var isDegraded: Bool {
    outcome == .running && isConnected && !missingSelectors.isEmpty
  }

  /// A second line naming what the helper could not read, or nothing.
  ///
  /// Named rather than counted, because the names are what someone reporting it needs and
  /// what an update to the helper is written against. A field these supply reads as its
  /// default (off, empty, unknown) instead of failing, which is why it needs saying here.
  package var missingSelectorsNote: [String] {
    guard isDegraded else { return [] }
    let shown = missingSelectors.prefix(Self.namedMisses)
    let more = missingSelectors.count - shown.count
    return [
      "This macOS does not have \(missingSelectors.count == 1 ? "a selector" : "selectors") "
        + "the helper reads, so what \(missingSelectors.count == 1 ? "it supplies" : "they supply") "
        + "reads as a default: \(shown.joined(separator: ", "))"
        + (more > 0 ? ", and \(more) more." : ".")
    ]
  }

  private static let namedMisses = 5

  package var title: String {
    switch outcome {
    case .none where serverIsRunning: "Private API is switched off"
    case .notStarted where serverIsRunning: "Private API is starting"
    case .none, .notStarted: "Private API is not running"
    case .disabled: "Private API is switched off"
    case .running:
      isConnected ? "Private API is connected" : "Private API is waiting for the helper"
    case .timedOut: "Private API did not finish starting"
    case .failed: "Private API failed to start"
    }
  }

  package var detail: String {
    switch outcome {
    case .none where serverIsRunning:
      "Turn on a switch below to inject the helper into that app."
    case .notStarted where serverIsRunning:
      "The helper is being injected. This takes a few seconds."
    case .none, .notStarted:
      "The server is not running, so nothing has been injected yet."
    case .disabled:
      "Turn on a switch below to inject the helper into that app."
    case .running:
      isConnected
        ? "The helper is injected and answering. Reactions, editing, unsending and typing "
          + "indicators are available."
        : "The helper was injected but has not called back yet. This is normal for a few "
          + "seconds after startup."
    case .timedOut:
      // Names the remedy, because the usual cause is the other app rather than this one.
      "Injection did not complete in time, so the server started without it. Everything "
        + "else works normally. Quitting and reopening Messages usually clears this."
    case .failed(let reason):
      reason
    }
  }

  package var symbol: String {
    switch outcome {
    case .running:
      isDegraded ? "exclamationmark.circle.fill" : isConnected ? "checkmark.circle.fill" : "clock"
    case .timedOut, .failed: "exclamationmark.triangle.fill"
    case .none, .disabled, .notStarted: "circle.dashed"
    }
  }

  /// What each answer MEANS, rather than a color: a helper still calling back is not a
  /// problem, and one that never will is.
  package var tone: StatusTone {
    switch outcome {
    case .running: isDegraded ? .attention : isConnected ? .good : .informational
    case .timedOut: .attention
    case .failed: .problem
    case .none, .disabled, .notStarted: .informational
    }
  }
}
