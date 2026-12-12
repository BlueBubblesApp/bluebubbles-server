//  HTTPListenerSummary
//  The sentence under Configure HTTP Settings, describing where the server listens.
//
//  Three bind values mean "everything" and two mean "this Mac only", and the difference is
//  the whole point of the setting: someone reading this line is deciding whether their
//  server is reachable from the network. Which is which is `AddressSelection`'s, the one
//  parser the listener uses too. Off the view, so the sentence can be tested.
//
//  See `Sources/BlueBubblesApp/CLAUDE.md`.

import BBHostInfo

package enum HTTPListenerSummary {

  /// - Parameter bindAddress: the stored value, which is EMPTY on a default install and
  ///   means the same as `0.0.0.0`: an unset bind address is not "nowhere", it is
  ///   "everywhere", and reading it as a literal address would have printed
  ///   "Listening on ".
  package static func summary(bindAddress: String, servesHTTPS: Bool) -> String {
    let listening =
      switch AddressSelection(stored: bindAddress) {
      case .everyInterface: "Listening on every network on this Mac"
      case .loopback: "Listening on loopback only"
      case .interface(let name): "Listening on \(name), wherever its address moves"
      case .address(let address): "Listening on \(address)"
      }
    return listening + ", " + (servesHTTPS ? "over HTTPS." : "over plain HTTP.")
  }

  /// What the section reads: the two settings the sentence is about, read as one value so a
  /// failure halfway cannot leave one fresh beside one stale.
  package struct Listener: Sendable, Equatable {
    package var bindAddress: String
    package var servesHTTPS: Bool

    package init(bindAddress: String, servesHTTPS: Bool) {
      self.bindAddress = bindAddress
      self.servesHTTPS = servesHTTPS
    }
  }

  /// The line the section shows, wherever its read has got to.
  ///
  /// A failure is said in place of the summary, in its own words, never as a summary of the
  /// defaults: "Listening on every network" over a read that did not happen is a claim about
  /// a setting nobody read. A refresh that fails over a value already read says so too.
  package static func line(for state: ScreenState<Listener>, problem: String?) -> String {
    if let problem { return problem }
    switch state {
    case .loaded(let listener):
      return summary(bindAddress: listener.bindAddress, servesHTTPS: listener.servesHTTPS)
    case .failed(let failure):
      return failure
    case .idle, .loading:
      return "Reading the listener's settings…"
    }
  }
}
