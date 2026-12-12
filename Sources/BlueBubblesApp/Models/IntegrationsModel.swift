//  IntegrationsModel
//  Which services are on: the selected connection method, its blank required fields, and the
//  additive switches.
//
//  FOLLOWED for the life of the server, never asked for. Every write to the two keys this is
//  a view of goes through the one `SettingsStore` the server runs on, whoever makes it (the
//  Integrations page, a page's own switched-off notice, the Connection settings page,
//  onboarding, an API client, the server seeding its defaults), and the store announces each
//  one on `changes()`. So `attach` subscribes and then seeds, in that order, and nothing else
//  has to read: `refresh` is private, which is what stops a page polling it on every visit.
//  See "Live state is followed, never polled" in `Sources/BlueBubblesApp/CLAUDE.md`.

import BBBuiltIns
import BBCore
import BBServiceKit
import BBSettings
import BlueBubblesAppCore
import Foundation
import Observation

@Observable
@MainActor
final class IntegrationsModel {

  /// Which service the exclusive category has selected, and which additive ones are off.
  ///
  /// Kept as observable state rather than read per row: SwiftUI evaluates `isEnabled` for
  /// every visible service on every redraw, and an `await` per row would make the list
  /// flicker as each resolved.
  ///
  /// The connection method is an identifier, nil when none is chosen (the stored value is
  /// empty) or before the store has been read. The one copy: setup, Home and the activity
  /// strip read it here rather than mirroring it.
  private(set) var selectedConnectionMethod: ServiceIdentifier?
  private(set) var disabledServices: Set<String> = []
  /// The required fields the selected connection method has nothing in. See `missingFields`.
  private var selectedMethodMissingFields: [FieldDescriptor] = []
  /// Whether each service with a setting for its control is meant to be on. A view of that
  /// setting and never a state of its own: see `IntegrationCatalog.settingControl`.
  private(set) var onBySetting: [ServiceIdentifier: Bool] = [:]

  /// A write the store refused, with what the person was trying to do.
  var onFailure: (@MainActor (any Error, String) async -> Void)?

  private var store: SettingsStore?
  private let changesTask = OwnedTask()

  /// Whether there is a store to answer from. False before the server starts and after it
  /// stops, when `isEnabled` would answer from an empty disabled set, which reads as every
  /// service being on. The sidebar asks this before it believes an answer.
  var isAttached: Bool { store != nil }

  /// The keys this model is a view of.
  private static let watchedKeys: Set<String> = Set(
    [Settings.connectionMethod.key, Settings.disabledServices.key]
      + IntegrationCatalog.settingControlled.map(\.control.setting.key)
  )

  /// Follows the store: subscribes, then seeds.
  ///
  /// Async so the subscription exists when this returns: a write that lands between
  /// attaching and a task getting round to subscribing would otherwise be missed, and the
  /// list would show the previous choice until the next one. The seed comes AFTER the
  /// subscription for the same reason, so no write falls between the two. Without a seed the
  /// model starts with an empty disabled set, and every service renders as enabled until
  /// something writes one of the keys.
  func attach(_ store: SettingsStore) async {
    self.store = store
    // Re-read on ANY write to these keys, not only the ones made through `select` and
    // `toggle`. The Connection settings page, onboarding and the command line all write
    // `connection_method` directly, and a model refreshed only by its own methods would go
    // on showing "Use This" for the method that is already running.
    changesTask.cancel()
    let changes = await store.changes()
    changesTask.run { @MainActor [weak self] in
      for await change in changes {
        await self?.noticed(change)
      }
    }
    await refresh()
  }

  func detach() async {
    await changesTask.stop()
    store = nil
    intendedDisabled = nil
    selectedConnectionMethod = nil
    disabledServices = []
    selectedMethodMissingFields = []
    onBySetting = [:]
  }

  /// Whether a service is enabled.
  ///
  /// Three different questions behind one word, which is why this branches. In an EXCLUSIVE
  /// category "enabled" means "this is the one selected": there is a single value naming a
  /// winner. A service controlled by a setting is whatever that setting says. Everywhere else
  /// it is an independent switch with its own stored flag.
  func isEnabled(_ manifest: ServiceManifest) -> Bool {
    if IntegrationCatalog.settingControl(for: manifest.id) != nil {
      return onBySetting[manifest.id] ?? false
    }
    if manifest.category.isExclusive {
      return selectedConnectionMethod == manifest.id
    }
    // The server's own answer, so the switch on screen and the service that is running
    // agree, including for the services `alwaysOn` refuses to switch off.
    return ServiceEnablement.isEnabled(manifest.id, disabled: DisabledServices(disabledServices))
  }

  /// Whether a service is enabled, or nil when that cannot be said yet.
  ///
  /// An unattached model has read no switches, and `isEnabled` then answers from an empty
  /// list, which is "on" for every independent service. A caller that DECIDES on the answer
  /// (setup offering to switch the MCP server on) must not take that for a switch somebody
  /// set.
  func knownEnabled(_ manifest: ServiceManifest) -> Bool? {
    guard isAttached else { return nil }
    return isEnabled(manifest)
  }

  /// Puts a service's switch where `isOn` says, if it is known to be somewhere else.
  ///
  /// `toggle` flips, so it is called only when the switch is known and not already there:
  /// flipping from an unknown position could switch off what the caller meant to switch on.
  func setEnabled(_ manifest: ServiceManifest, to isOn: Bool) async {
    guard let current = knownEnabled(manifest), current != isOn else { return }
    await toggle(manifest)
  }

  /// Whether this service's OWN switch is off.
  ///
  /// NOT `isEnabled`, and the difference is the whole reason this exists. In an exclusive
  /// category `isEnabled` answers "is this the one selected", which is true of the selected
  /// connection method by construction, whatever its switch says. The registry reads the
  /// switch, so anything asking "why is the registry not running this" has to ask the same
  /// question the registry did.
  func isSwitchedOff(_ manifest: ServiceManifest) -> Bool {
    !ServiceEnablement.isEnabled(manifest.id, disabled: DisabledServices(disabledServices))
  }

  /// A service this one needs that is switched off, if there is one.
  ///
  /// DIRECT dependencies only, and that is enough here rather than a simplification: the
  /// only chains the built-in graph has are one deep once Permissions is discounted, and
  /// Permissions cannot be switched off. A deeper chain would be reported by the registry
  /// as inactive anyway; what this adds is the NAME, which the registry deliberately does
  /// not put in a sentence bound for a screen.
  func disabledDependency(of manifest: ServiceManifest) -> ServiceManifest? {
    for id in manifest.dependencies {
      guard let dependency = IntegrationCatalog.manifest(id) else { continue }
      if !isEnabled(dependency) { return dependency }
    }
    return nil
  }

  /// The required fields this method has nothing in, for the method in use.
  ///
  /// Answers for the selected method alone, because that is the only one anything is waiting
  /// on: a method not in use has nothing to report, and following every method's namespace
  /// would read every method's secrets. Read through `AppModel.connectionNeeds(of:)`.
  ///
  /// Followed here rather than read by whichever view is showing, because a read keyed on the
  /// method alone cannot see a FIELD being filled in. The form, the settings screen, the API
  /// and `--set` all write these keys, and a gate reading once went on saying "Address is
  /// required" over an address the person had just saved.
  func missingFields(of manifest: ServiceManifest) -> [FieldDescriptor] {
    manifest.id == selectedConnectionMethod ? selectedMethodMissingFields : []
  }

  /// Reads the selected method's blank fields again, for a caller that needs the answer
  /// before the change stream delivers it: setup's Continue, whose click is what blurred the
  /// field it is about to check.
  func readMissingFields() async {
    guard let store, let manifest = selectedManifest else {
      selectedMethodMissingFields = []
      return
    }
    selectedMethodMissingFields = await ServiceSettingsBridge.missingRequiredFields(
      manifest, store: store)
  }

  private var selectedManifest: ServiceManifest? {
    selectedConnectionMethod.flatMap(IntegrationCatalog.manifest)
  }

  /// One write to the store, from anywhere.
  private func noticed(_ change: SettingsChange) async {
    if change.intersects(Self.watchedKeys) {
      await refresh()
    } else if let manifest = selectedManifest {
      // Matched on the manifest's own namespace rather than a list of its fields, so a method
      // gaining a required field needs no change here.
      let namespace = manifest.id.settingsNamespace
      if change.changedKeys.contains(where: { $0.hasPrefix(namespace) }) {
        await readMissingFields()
      }
    }
  }

  /// Picks a service within an exclusive category.
  func select(_ manifest: ServiceManifest) async {
    guard manifest.category.isExclusive else { return }
    do {
      let store = try store.orServerNotRunning()
      try await asOperator {
        try await store.set(Settings.connectionMethod, to: manifest.id.rawValue)
      }
    } catch {
      await onFailure?(error, "change the connection method")
    }
    await refresh()
  }

  /// What the switches say while a write of them is in flight, ahead of the store. Nil at
  /// rest. See `toggle`.
  private var intendedDisabled: Set<String>?
  /// How many writes of `disabled_services` are in flight.
  private var togglesInFlight = 0

  /// Turns an additive service on or off.
  ///
  /// Every switch is ONE stored list, so a toggle is a read-modify-write of the whole list,
  /// and two quick toggles raced: the second read the list before the first's write had
  /// been read back, and wrote it without the first change. So a toggle starts from what the
  /// switches already say (`intendedDisabled`), not from the last read; and whichever write
  /// finishes LAST writes what the switches say if its own list is no longer it, because two
  /// writes are not promised to land in the order they were made.
  ///
  /// A service controlled by a setting has no switch here and writes nothing: its name in this
  /// list would be the second on/off state that `IntegrationCatalog.settingControl` rules out.
  func toggle(_ manifest: ServiceManifest) async {
    guard IntegrationCatalog.settingControl(for: manifest.id) == nil else { return }
    guard let store else {
      await onFailure?(ServerNotRunning(), "turn \(manifest.name) on or off")
      return
    }
    var disabled = intendedDisabled ?? disabledServices
    let turningOff = !disabled.contains(manifest.id.rawValue)
    if turningOff {
      disabled.insert(manifest.id.rawValue)
    } else {
      disabled.remove(manifest.id.rawValue)
    }
    intendedDisabled = disabled
    togglesInFlight += 1
    var written = disabled
    var failed = false
    while true {
      do {
        try await writeDisabled(written, to: store)
      } catch {
        failed = true
        await onFailure?(error, "turn \(manifest.name) \(turningOff ? "off" : "on")")
      }
      guard !failed, togglesInFlight == 1, let intended = intendedDisabled, intended != written
      else { break }
      written = intended
    }
    togglesInFlight -= 1
    // Let go once nothing is in flight: the store is the answer again, and a refused write
    // snaps the switches back to it beside the error saying why.
    if togglesInFlight == 0 { intendedDisabled = nil }
    await refresh()
  }

  private func writeDisabled(_ disabled: Set<String>, to store: SettingsStore) async throws {
    try await asOperator {
      try await store.set(Settings.disabledServices, to: DisabledServices(disabled))
    }
  }

  /// Re-reads what is enabled.
  ///
  /// Private: the change stream calls it, and `select` and `toggle` call it so their own
  /// write shows without waiting for the broadcast. A caller outside this type would be a
  /// page polling state that is already followed.
  private func refresh() async {
    guard let store else { return }
    let method = await store.get(Settings.connectionMethod)
    selectedConnectionMethod = method.isEmpty ? nil : ServiceIdentifier(method)
    // Parsed by the server's own rule, the setting's value type. A second parser here is how
    // the app and the server came to disagree about a hand-edited value with a space in it.
    disabledServices = await store.get(Settings.disabledServices).identifiers
    await readMissingFields()
    var on: [ServiceIdentifier: Bool] = [:]
    for (id, control) in IntegrationCatalog.settingControlled {
      on[id] = await control.isOn(store)
    }
    onBySetting = on
  }
}
