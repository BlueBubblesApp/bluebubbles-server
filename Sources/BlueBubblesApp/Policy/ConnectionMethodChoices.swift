//  ConnectionMethodChoices
//  The connection methods a user can pick from.
//
//  Built from the INSTALLED services in the exclusive `reverse-proxy` category rather than
//  from an enum. That is the difference that matters: a third-party tunnel appears here by
//  existing, without this file or any enum changing. It is also why the label and summary come
//  from the manifest; whoever wrote the service is the one who can describe it.
//
//  See `docs/agents/architecture.md` and `docs/EVENTS.md`.

import BBBuiltIns
import BBInterfaces
import BBServiceKit
import BlueBubblesAppCore
import BlueBubblesServerCore

enum ConnectionMethodChoices {

  /// The method to suggest to someone who has no reason to prefer another.
  ///
  /// Tailscale: a free account, a real certificate, an address that never changes, and a
  /// tailnet-only default that exposes nothing to the internet unless Funnel is chosen.
  /// A product decision, so it lives here in the app rather than on a manifest: a plugin
  /// declaring itself recommended is not something to build a field for.
  static let recommended = BuiltInManifests.ID.proxyTailscale

  static func isRecommended(_ manifest: ServiceManifest) -> Bool {
    manifest.id == recommended
  }

  /// The methods setup shows first, in this order; every other one, a third party's
  /// included, is behind "More options".
  ///
  /// Three, because three is a choice and six is a comparison. One for each answer a person
  /// setting up actually has: the recommendation, a tunnel that needs no account, and the
  /// home network. The rest want something the person already has and knows they have (a
  /// domain, an ngrok or zrok account), so someone who needs one goes looking for it.
  static let featured: [ServiceIdentifier] = [
    recommended, BuiltInManifests.ID.proxyCloudflare, BuiltInManifests.ID.proxyLAN,
  ]

  /// The installed methods split into the featured ones, in `featured` order, and the rest,
  /// in `available()` order.
  static func split(_ manifests: [ServiceManifest]) -> (
    featured: [ServiceManifest], more: [ServiceManifest]
  ) {
    let first = featured.compactMap { id in manifests.first { $0.id == id } }
    return (first, manifests.filter { !featured.contains($0.id) })
  }

  /// Whether a method reaches this Mac only from its own network. A phone set up on one
  /// stops connecting the moment it leaves home; see `OnboardingRules.connectionGate`.
  static func isLocalOnly(_ manifest: ServiceManifest) -> Bool {
    manifest.id == BuiltInManifests.ID.proxyLAN
  }

  /// The name, marked where it is the recommendation. For the places that show a bare
  /// label (a picker, a card title) and cannot carry a tag beside it.
  static func label(for manifest: ServiceManifest) -> String {
    isRecommended(manifest) ? "\(manifest.name) (Recommended)" : manifest.name
  }

  /// One entry per installed connection method: the recommendation first, then the ones
  /// needing no account, then the rest: the order someone setting up for the first time
  /// wants to read them in.
  static func available() -> [NetworkAddressChoices.Choice] {
    IntegrationCatalog.connectionMethods
      .sorted { lhs, rhs in
        let cost = { (manifest: ServiceManifest) in
          if isRecommended(manifest) { return -1 }
          return manifest.entitlements.contains(.spawnProcess) ? 1 : 0
        }
        if cost(lhs) != cost(rhs) { return cost(lhs) < cost(rhs) }
        return lhs.name < rhs.name
      }
      .map { manifest in
        NetworkAddressChoices.Choice(
          value: manifest.id.rawValue,
          label: label(for: manifest)
        )
      }
  }
}
