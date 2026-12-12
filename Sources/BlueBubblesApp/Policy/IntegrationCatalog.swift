//  IntegrationCatalog
//  Which services the Integrations screen shows, and in what order.
//
//  Off the view for the same reason `AlertActionRouting` and `NetworkAddressChoices` are:
//  touching a SwiftUI `View` type from a test process traps, so policy that deserves a test
//  cannot live as a static on the view that uses it.
//
//  And this policy does deserve one. The recurring failure in this project is a component that
//  is written, valid, started, and rendered by nothing; a manifest whose category is missing
//  from `categories` is exactly that, and it is a one-line omission when adding a category.
//
//  See `docs/EVENTS.md` and `.claude/docs/architecture.md`.

import BBBuiltIns
import BBInterfaces
import BBServiceKit
import BBSettings
import BlueBubblesServerCore

enum IntegrationCatalog {

  /// Every service the server knows, manageable or not.
  ///
  /// The ONE place the app reads the built-in list. Every screen that needs a manifest (the
  /// connection row, the health strip, Home, onboarding) asks this type, so a connection
  /// method the registry loads from somewhere else is found by all of them when this line
  /// changes, and by none of them if any screen kept its own lookup. A test refuses a
  /// second one.
  private static var all: [ServiceManifest] { BuiltInManifests.all }

  /// Services with a switch of their own on the Integrations screen.
  ///
  /// Keep Awake, Start at Login, Message Search and Permissions are services without one. Three
  /// of them exist only to act on a settings row, and the fourth reports what macOS granted:
  /// a switch for them was a second one beside the real one, and the two could disagree.
  static var manageable: [ServiceManifest] {
    all.filter(\.isUserManageable)
  }

  /// How a person turns on a service that has no switch of its own.
  struct SettingControl: Sendable {
    /// The one row, drawn by the same `SettingRow` as anywhere else it appears.
    let setting: AnySetting
    /// Whether that setting's value means the service is meant to be on. A closure because
    /// not every such setting is a `Bool`: Start at Login is a picker.
    let isOn: @Sendable (SettingsStore) async -> Bool
  }

  /// The services listed with a setting as their ONLY on/off control.
  ///
  /// **The shape: switched on and not running, for a reason only a person can fix.** Message
  /// Search with no Full Disk Access is the case, and unlisted it has only a log to say so.
  /// Whether a service has a switch of its own is a matter of how many on/off states there are,
  /// and whether a person can find it is not, so these are listed and have no switch: their page
  /// draws this row, and `alwaysOn` keeps `disabled_services` from being a second state by hand.
  ///
  /// In the app rather than on the manifest because no other reader needs a field for it,
  /// the choice `NotificationDeliveryRouting` made for the same reason.
  ///
  /// Keep Awake has the same control and is deliberately absent: its `health` is always
  /// `.running`, so its page would have nothing to say that the settings row does not.
  private static let settingControls: [ServiceIdentifier: SettingControl] = [
    BuiltInManifests.ID.messageSearch: SettingControl(
      setting: Settings.searchIndexEnabled.erased,
      isOn: { await $0.get(Settings.searchIndexEnabled) }
    ),
    BuiltInManifests.ID.launchAtLogin: SettingControl(
      setting: Settings.autoStartMethod.erased,
      isOn: { store in
        switch await store.get(Settings.autoStartMethod) {
        case .none, .unset: false
        case .loginItem: true
        }
      }
    ),
  ]

  static func settingControl(for id: ServiceIdentifier) -> SettingControl? {
    settingControls[id]
  }

  /// Every setting-controlled service, for the model that follows their values.
  static var settingControlled: [(id: ServiceIdentifier, control: SettingControl)] {
    settingControls.map { (id: $0.key, control: $0.value) }
  }

  /// What the Integrations screen lists, and what can be pushed from it.
  static var listed: [ServiceManifest] {
    all.filter(isListed)
  }

  static func isListed(_ manifest: ServiceManifest) -> Bool {
    manifest.isUserManageable || settingControl(for: manifest.id) != nil
  }

  /// Every connection method, in no particular order. `ConnectionMethodChoices` orders them.
  static var connectionMethods: [ServiceManifest] {
    all.filter { $0.category == .reverseProxy }
  }

  /// Ordered as someone setting up would work through them, not alphabetically.
  ///
  /// Networking is late deliberately: the HTTP API and the socket are what the server IS
  /// rather than things anyone chooses, so they belong below the choices.
  static let categories: [ServiceCategory] = [
    .reverseProxy, .eventSink, .messaging, .messageSource, .contacts, .integration,
    .networking, .system,
  ]

  /// By name, except that the recommended connection method leads its category: the
  /// list is where someone chooses, and the suggestion belongs at the top of it.
  static func manifests(in category: ServiceCategory) -> [ServiceManifest] {
    listed.filter { $0.category == category }.sorted { lhs, rhs in
      let lhsRecommended = ConnectionMethodChoices.isRecommended(lhs)
      let rhsRecommended = ConnectionMethodChoices.isRecommended(rhs)
      if lhsRecommended != rhsRecommended { return lhsRecommended }
      return lhs.name < rhs.name
    }
  }

  /// Any known service, by id: including the ones the Integrations screen does not list,
  /// so a status row can name Keep Awake while it starts. A screen that pushes a detail
  /// page checks `isListed` itself.
  static func manifest(_ id: ServiceIdentifier) -> ServiceManifest? {
    all.first { $0.id == id }
  }

  /// What to call a service in a sentence, falling back to its identifier.
  ///
  /// The fallback is not decoration: `manifest(_:)` answers nil for a service registered
  /// without a manifest in the catalog, and a startup line reading "Starting …" with a
  /// blank in it is worse than one naming a raw id.
  static func name(of id: ServiceIdentifier) -> String {
    manifest(id)?.name ?? id.rawValue
  }

  /// The integration page to send someone to for a given external program.
  ///
  /// Alerts about a program name the TOOL, not a service: the program is what needs
  /// attention, and more than one service may declare the same one. This is where that is
  /// resolved into somewhere to navigate.
  static func manifestDeclaring(tool toolID: String) -> ServiceManifest? {
    manageable.first { $0.tools.contains { $0.id == toolID } }
  }

  /// Core services that cannot be switched off from here.
  ///
  /// Disabling the HTTP API would take the server off the network with no way to reach the
  /// screen that turns it back on, so it is not offered: better than offering it and
  /// refusing, or offering it and honoring it.
  ///
  /// Reads the SERVER's list rather than repeating it. The server enforces the same set
  /// when it decides what to start, and two copies of "which services are core" is how a
  /// screen ends up offering a switch that the thing behind it ignores.
  static func canDisable(_ manifest: ServiceManifest) -> Bool {
    !BuiltInManifests.alwaysOn.contains(manifest.id)
  }

  /// What to say before switching something off, when the consequence is not visible from
  /// the switch.
  ///
  /// Only for the ones where "off" means something stops working for someone ELSE: a
  /// client on a phone that will simply fail to connect, with nothing on this screen
  /// showing it. Everything else switches off without ceremony; a dialog on every toggle
  /// teaches people to dismiss the dialog.
  static func disableWarning(for manifest: ServiceManifest) -> String? {
    guard manifest.id == BuiltInManifests.ID.http else { return nil }
    return "Clients will not be able to reach this server: the REST API stops listening, "
      + "and any reverse proxy that depends on it stops with it. This window keeps "
      + "working, and you can switch it back on here. On a server with no screen, the "
      + "way back is `bluebubbles-server --set disabled_services=` from the command line."
  }
}
