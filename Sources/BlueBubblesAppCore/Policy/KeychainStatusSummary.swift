//  KeychainStatusSummary
//  What the Security tab says about where the server's secrets are kept.
//
//  The answer is a property of how THIS copy was signed: the data protection keychain needs
//  `keychain-access-groups`, which only an embedded provisioning profile authorizes, and a
//  copy whose profile is missing or has expired falls back to the legacy keychain without a
//  word. `check-keychain` catches that when a build is signed; nothing caught it on a copy
//  already installed, so the page says it.
//
//  Only a RESOLVED answer may claim the data protection keychain. Before a write proves
//  otherwise, `KeychainSecretStore.usingDataProtection` answers yes on every build, so a
//  state with no value from `KeychainSecretStore.location()` says it is checking, and a
//  failed probe says it could not tell. Off the view so both are tested.
//
//  See `Sources/BlueBubblesApp/AGENTS.md`.

import BBSettings

package enum KeychainStatusSummary {

  /// A symbol, a headline and its explanation, drawn as a notice.
  package struct Notice: Equatable, Sendable {
    package let symbol: String
    package let title: String
    package let tone: StatusTone
    package let messages: [String]
  }

  /// The notice for wherever the probe has got to.
  ///
  /// A value on screen wins over a failed refresh: the answer cannot change under a
  /// running process, so the value read once is still the truth.
  package static func notice(for state: ScreenState<SecretStorageLocation>) -> Notice {
    switch state {
    case .loaded(let location): notice(for: location)
    case .failed(let failure):
      Notice(
        symbol: "exclamationmark.triangle", title: "Could not tell where secrets are stored",
        tone: .problem, messages: [failure])
    case .idle, .loading:
      Notice(
        symbol: "key", title: "Checking where secrets are stored…", tone: .informational,
        messages: [])
    }
  }

  static func notice(for location: SecretStorageLocation) -> Notice {
    switch location {
    case .dataProtectionKeychain:
      Notice(
        symbol: "lock.shield",
        title: "Secrets are stored in the data protection keychain",
        tone: .good,
        messages: [
          "They are bound to this app's signature: other apps you run cannot read them, and "
            + "a backup cannot restore them onto another Mac."
        ])
    case .legacyKeychain:
      Notice(
        symbol: "exclamationmark.triangle",
        title: "Secrets are stored in the legacy keychain",
        tone: .attention,
        messages: [
          "Other apps you run can read them once you allow it when macOS asks, and a backup "
            + "carries them to any Mac it is restored onto.",
          "This copy of the app is not authorized to use the data protection keychain, "
            + "usually because its provisioning profile is missing or has expired. Reinstall "
            + "a correctly signed copy of BlueBubbles Server; secrets saved after that are "
            + "bound to its signature.",
        ])
    case .memory:
      Notice(
        symbol: "memorychip",
        title: "Secrets are held in memory only",
        tone: .attention,
        messages: [
          "Nothing is written to a keychain, and every secret is gone when the server stops. "
            + "Only a test build runs this way."
        ])
    }
  }
}
