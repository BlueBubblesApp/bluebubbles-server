//  ServiceEnablement
//  Which services the user has switched off.
//
//  `disabled_services` (`Settings.disabledServices`) is the list of service identifiers
//  the Integrations screen writes and the registry consults before it starts anything, so
//  switching Webhooks off actually stops the endpoints receiving events rather than only
//  changing the "enabled" tag beside the switch.
//
//  The parse is the value type's (`DisabledServices`); what lives here is the RULE, because
//  it is read from two processes (the server applies it, the app renders it) and two
//  spellings of "is this service on" is how the app and the server end up disagreeing about
//  what is running.
//
//  See `docs/EVENTS.md`.

import BBServiceKit
import BBSettings
import Foundation

package enum ServiceEnablement {

  /// Whether a service may run, given what the user has switched off.
  ///
  /// A core service is always enabled no matter what the list says; see
  /// `BuiltInManifests.alwaysOn`. Refusing here rather than trusting the writer means a
  /// hand-edited setting cannot take the server off the network.
  package static func isEnabled(_ id: ServiceIdentifier, disabled: DisabledServices) -> Bool {
    guard !BuiltInManifests.alwaysOn.contains(id) else {
      return true
    }
    return !disabled.contains(id.rawValue)
  }

  /// What a never-configured install's `disabled_services` should start as.
  ///
  /// Seeded rather than folded into `isEnabled`, and the difference is the whole design: the
  /// stored list means "what the user switched off", so a default applied on every read
  /// could never be switched back ON — turning ntfy on writes a list without it, and the
  /// next read would put it straight back.
  ///
  /// - Parameter skipping: services this install is evidently already using. A default is
  ///   for somebody who has not decided; an install that had ntfy publishing before it was
  ///   an integration HAS decided, and seeding it off would silently stop a working setup on
  ///   an upgrade. That is the one outcome this seed must not have.
  package static func seed(skipping inUse: Set<ServiceIdentifier>) -> DisabledServices {
    DisabledServices(Set(BuiltInManifests.disabledByDefault.subtracting(inUse).map(\.rawValue)))
  }

  package static func isEnabled(_ id: ServiceIdentifier, settings: SettingsStore) async -> Bool {
    isEnabled(id, disabled: await settings.get(Settings.disabledServices))
  }
}
