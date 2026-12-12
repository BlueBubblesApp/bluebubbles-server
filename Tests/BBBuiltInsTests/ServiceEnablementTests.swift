//  ServiceEnablementTests
//  Reading `disabled_services`, and the services it is not allowed to touch.
//
//  The value is reachable from the settings API and the CLI as well as from the Integrations
//  screen, so it arrives hand-typed as often as not, and a core service named in it must be
//  refused rather than honored, because honoring it is how a headless server ends up with
//  no way back onto the network.

import BBBuiltIns
import BBPersistence
import BBServiceKit
import BBSettings
import BBTestSupport
import Testing

@Suite("Service enablement")
struct ServiceEnablementTests {

  @Test("A disabled identifier is read out of the stored list")
  func parsesTheStoredValue() {
    let disabled = DisabledServices(
      rawValue: "app.bluebubbles.sink.webhooks,app.bluebubbles.sink.push"
    )
    #expect(disabled.identifiers.count == 2)
    #expect(disabled.contains(BuiltInManifests.ID.webhooks.rawValue))

    #expect(
      !ServiceEnablement.isEnabled(
        BuiltInManifests.ID.webhooks, disabled: disabled
      ))
    #expect(
      ServiceEnablement.isEnabled(
        BuiltInManifests.ID.scheduledMessages, disabled: disabled
      ))
  }

  @Test("Hand-typed spacing and empties are tolerated")
  func parsingIsForgiving() {
    // What a `--set disabled_services="a, b"` produces, and what an empty setting (the
    // overwhelmingly common case) produces.
    let spaced = DisabledServices(
      rawValue: " app.bluebubbles.sink.webhooks , app.bluebubbles.sink.push ,, "
    )
    #expect(
      spaced.identifiers == [
        BuiltInManifests.ID.webhooks.rawValue, BuiltInManifests.ID.push.rawValue,
      ])
    #expect(DisabledServices().isEmpty)
    #expect(DisabledServices(rawValue: "   ").isEmpty)
  }

  @Test("A core service stays on however the setting is written")
  func coreServicesCannotBeDisabled() {
    // The whole list, written by someone who meant it. Every one of these must still run.
    let disabled = DisabledServices(
      rawValue: BuiltInManifests.alwaysOn.map(\.rawValue).joined(separator: ",")
    )
    for id in BuiltInManifests.alwaysOn {
      #expect(
        ServiceEnablement.isEnabled(id, disabled: disabled),
        "\(id.rawValue) must stay enabled"
      )
    }
  }

  @Test("The screen offers exactly the switches the server honors")
  func catalogAgreesWithTheServer() {
    // Two lists of "which services are core" is how a screen ends up offering a switch
    // that the thing behind it ignores. This is the test that keeps them one list.
    #expect(!BuiltInManifests.alwaysOn.contains(BuiltInManifests.ID.webhooks))
    // The HTTP API is switchable ON PURPOSE: an operator may want the server to stop
    // serving, and the app keeps working because it talks to the interfaces in-process.
    #expect(!BuiltInManifests.alwaysOn.contains(BuiltInManifests.ID.http))
    // And so is the socket. It was always-on on the grounds that it is how a connected
    // client hears anything, which is true and is not a reason: a REST-only server is a
    // real deployment, and the API it depends on has always been switchable. What the
    // socket needs is an ORDER, which it declares; see `dependsOnTheListenerItShares`.
    #expect(!BuiltInManifests.alwaysOn.contains(BuiltInManifests.ID.socket))
  }

  /// Without a key the service already declines to run, so a switch gave a free install
  /// nothing; with a key, "off" was either an entitlement that outlived its token or a
  /// paying customer refused over a valid token on disk. The key is the control.
  @Test("The subscription cannot be switched off, however the setting is written")
  func subscriptionStaysOn() {
    #expect(BuiltInManifests.alwaysOn.contains(BuiltInManifests.ID.license))
    let disabled = DisabledServices(rawValue: BuiltInManifests.ID.license.rawValue)
    #expect(ServiceEnablement.isEnabled(BuiltInManifests.ID.license, disabled: disabled))
  }

  @Test("The socket depends on the listener it shares, not the other way round")
  func dependsOnTheListenerItShares() {
    // The direction is what keeps the two switches independent in the one direction that
    // makes sense. Reversed, turning the socket off would take the REST API and every
    // tunnel with it, because the registry stops a service's dependents with it.
    #expect(BuiltInManifests.socket.dependencies.contains(BuiltInManifests.ID.http))
    #expect(!BuiltInManifests.http.dependencies.contains(BuiltInManifests.ID.socket))
  }

  @Test("Switching off the socket leaves the HTTP API enabled")
  func socketCanBeDisabledAlone() {
    let disabled = DisabledServices(rawValue: BuiltInManifests.ID.socket.rawValue)
    #expect(!ServiceEnablement.isEnabled(BuiltInManifests.ID.socket, disabled: disabled))
    // The half that matters: a REST-only server is the point of this switch.
    #expect(ServiceEnablement.isEnabled(BuiltInManifests.ID.http, disabled: disabled))
  }

  @Test("Switching off the HTTP API is honored")
  func httpCanBeDisabled() {
    let disabled = DisabledServices(rawValue: BuiltInManifests.ID.http.rawValue)
    #expect(
      !ServiceEnablement.isEnabled(
        BuiltInManifests.ID.http, disabled: disabled
      ))
    // And the socket beside it is not collateral: they are separate switches.
    #expect(
      ServiceEnablement.isEnabled(
        BuiltInManifests.ID.socket, disabled: disabled
      ))
  }

  // MARK: - The seam between the app and the server

  @Test("What the Integrations screen writes is what the server reads")
  func roundTripsThroughTheStore() async throws {
    // The one seam in this feature: the app WRITES this value and the server READS it,
    // through two accessors that only agree by convention. A stored value is not a bare
    // string on disk: an encoding difference between the two sides would show up as a
    // switch that visibly moves and changes nothing, which is the exact bug this whole
    // change exists to fix.
    let store = try await TestSettings.store()
    let webhooks = BuiltInManifests.ID.webhooks

    // Untouched: every service runs. This is the state of a fresh install, and it is
    // also what an empty stored value must mean.
    #expect(await ServiceEnablement.isEnabled(webhooks, settings: store))

    // Written exactly as `AppModel.toggle` writes it.
    try await store.set(
      Settings.disabledServices,
      to: DisabledServices(rawValue: BuiltInManifests.ID.webhooks.rawValue))
    #expect(await !ServiceEnablement.isEnabled(webhooks, settings: store))

    // And switched back on, which is the half that had no reader at all.
    try await store.set(Settings.disabledServices, to: DisabledServices())
    #expect(await ServiceEnablement.isEnabled(webhooks, settings: store))
  }

  @Test("Every reverse proxy depends on the HTTP API")
  func proxiesDependOnHTTP() {
    // This is what makes switching HTTP off take the proxies down with it rather than
    // leaving a public address that resolves, connects, and fails. If a proxy ever stops
    // declaring the dependency, the registry has no way to know to stop it.
    let proxies = BuiltInManifests.all.filter { $0.category == .reverseProxy }
    #expect(!proxies.isEmpty)
    for proxy in proxies {
      #expect(
        proxy.dependencies.contains(BuiltInManifests.ID.http),
        "\(proxy.id.rawValue) must declare its dependency on the HTTP API"
      )
    }
  }
}
