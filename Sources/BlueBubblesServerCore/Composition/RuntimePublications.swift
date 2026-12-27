//  RuntimePublications
//  What services hand the container while they run, and the interfaces cached from it.
//
//  Five services construct something while they run (the Private API client and runtime,
//  the push service, the contacts ingestor, the search index's reindex hook, the MCP
//  endpoint) and publish it, so handlers, the app and the interfaces can reach it. The app
//  adds a sixth, the update installer. Each is a `RuntimeKey`: its name, its type, and what a
//  write to it does besides storing the value. Adding a published runtime is adding a key;
//  nothing else here changes.
//
//  **The cached `ServerInterfaces` are invalidated by a write to a key they were built from,
//  and only that.** `interfaces()` records the keys it reads while it builds, so the rule is
//  measured rather than declared: a stale interface is silent (one built before the helper
//  connected goes on reporting the Private API as unavailable for the life of the process,
//  which is how a working helper looks broken), and a list of inputs kept by hand beside the
//  builder is the list that misses the next one. A write the bundle never read (the MCP
//  endpoint, the update installer) leaves it alone, so a client's next request does not pay
//  for rebuilding every interface because an unrelated service restarted.
//
//  An actor of its own rather than state on the container, so the container holds
//  references and this holds the state with rules, testable without a container.
//
//  See `docs/agents/architecture.md`.

import BBContacts
import BBCore
import BBInterfaces
import BBPrivateAPI
import BBPrivateAPIContract
import BBPushKit

/// One runtime a service publishes into the container, by name and by type.
///
/// The name is the key in the store; the type is what `RuntimePublications.value(_:)` hands
/// back, so a reader cannot ask for the push service and be given the MCP endpoint.
/// `didChange` is what a write does beyond storing the value, run on the publications' actor
/// with the value it replaced; most keys do nothing.
struct RuntimeKey<Value: Sendable>: Sendable {
  let name: String
  let didChange: @Sendable (_ old: Value?, _ new: Value?, _ effects: RuntimeEffects) -> Void

  init(
    _ name: String,
    didChange: @escaping @Sendable (Value?, Value?, RuntimeEffects) -> Void = { _, _, _ in }
  ) {
    self.name = name
    self.didChange = didChange
  }
}

/// What a key's `didChange` may touch: the two things outside the store that follow a
/// publication.
struct RuntimeEffects: Sendable {
  /// Told about the push service as it comes and goes: client activity is forwarded to it,
  /// at most once a minute, for as long as it is published.
  let clientActivity: ClientActivityTracker
  /// Where a change of Private API runtime is announced; see `privateAPIRuntimeChanges()`.
  let privateAPIRuntimeChanges: Broadcaster<PrivateAPIRuntime?>
}

/// What the Private API service publishes: the connection AND the process control, as one
/// value.
///
/// One value rather than two keys, and that is a fix rather than a tidy-up. Set by two calls
/// and cleared by two more, the two clears in `stop()` sat either side of `runtime.stop()`: for
/// the length of that await the runtime was already nil while the client was still published,
/// so `isHelperConnected` could answer "yes" for a helper being torn down.
struct PrivateAPIPublication: Sendable {
  let client: any PrivateAPI
  let runtime: PrivateAPIRuntime?
  /// The helpers whose own switch is on.
  ///
  /// The service runs when EITHER switch is on, so a published client alone does not mean
  /// the Messages Private API is wanted. With only FaceTime switched on, the Messages roles
  /// must see no client at all, so every Messages route refuses and a send goes through
  /// AppleScript, even while a Messages helper injected earlier is still registered.
  /// Republished, with the same client, when a switch moves while the service runs.
  let enabledHelpers: Set<HelperHost>
}

extension RuntimeKey where Value == PrivateAPIPublication {
  /// Published by `PrivateAPIGatedService`. Nil is a normal state, not a failure: the Private
  /// API is an enhancement and AppleScript covers the send path without it.
  ///
  /// A change of runtime is announced, compared by identity: a restart of the service
  /// withdraws one runtime and publishes another, and a follower left on the old one reports
  /// a helper that is never coming back. Republishing the same runtime is not a change.
  static var privateAPI: Self {
    Self("privateAPI") { old, new, effects in
      guard new?.runtime !== old?.runtime else { return }
      effects.privateAPIRuntimeChanges.send(new?.runtime)
    }
  }
}

extension RuntimeKey where Value == PushService {
  /// Published by `PushDeliveryService` once push has started: a `PushService` (a BBPushKit
  /// type) rather than a lookup of the service, because reaching for the concrete SERVICE
  /// made the container depend on the services that depend on it.
  static var pushDelivery: Self {
    Self("pushDelivery") { _, new, effects in
      guard let push = new else {
        effects.clientActivity.setForwarder(nil)
        return
      }
      effects.clientActivity.setForwarder { await push.noteClientActivity() }
    }
  }
}

extension RuntimeKey where Value == ContactsIngestor {
  /// Published by `ContactsService` once it exists. Its own key, not a field of the Private
  /// API publication: the two have nothing to do with one another, and a value carried by
  /// another publication is one a service can leave out, after which
  /// `ContactRefresher.refresh` refuses on servers where Contacts access was granted.
  ///
  /// Not an input of the cached `ServerInterfaces`: the contact interface is outside that
  /// bundle and reads this key per call, so publishing it rebuilds nothing.
  static var contactsIngestor: Self { Self("contactsIngestor") }
}

extension RuntimeKey where Value == any MessageReindexing {
  /// Published by `MessageSearchIndexService` while it runs. Nil is the ordinary state: the
  /// feature is opt-in.
  static var messageReindexer: Self { Self("messageReindexer") }
}

extension RuntimeKey where Value == MCPRuntime {
  /// Published by `MCPService` while it runs. Nil is the ordinary state: the service ships
  /// switched off.
  static var mcpRuntime: Self { Self("mcpRuntime") }
}

extension RuntimeKey where Value == any UpdateInstalling {
  /// Supplied by the hosting application when one exists. Nil headless, which is a supported
  /// configuration rather than a failure; see `UpdateInterface`.
  static var updateInstaller: Self { Self("updateInstaller") }
}

actor RuntimePublications {

  private let factory: InterfaceFactory
  private let effects: RuntimeEffects

  private var values: [String: any Sendable] = [:]
  private var cachedInterfaces: ServerInterfaces?
  /// The keys the cached bundle was built from; see the header.
  private var interfaceInputs: Set<String> = []
  /// Set while `interfaces()` builds, so every key read meanwhile is recorded as an input.
  private var recording: Set<String>?
  /// How many times the bundle has been built, for the test that a write to a key it never
  /// read does not rebuild it.
  private(set) var interfaceBuilds = 0

  init(factory: InterfaceFactory, clientActivity: ClientActivityTracker) {
    self.factory = factory
    self.effects = RuntimeEffects(
      clientActivity: clientActivity,
      // `.latest`, because each element is the whole answer: the runtime held now.
      privateAPIRuntimeChanges: Broadcaster(.latest))
  }

  // MARK: - The store

  /// What is published under `key` now, or nil.
  func value<Value>(_ key: RuntimeKey<Value>) -> Value? {
    recording?.insert(key.name)
    return values[key.name] as? Value
  }

  /// Hands `value` to the container under `key`, replacing whatever it held.
  func publish<Value>(_ value: Value, at key: RuntimeKey<Value>) { write(value, at: key) }

  /// Clears `key`.
  func withdraw<Value>(_ key: RuntimeKey<Value>) { write(nil, at: key) }

  private func write<Value>(_ value: Value?, at key: RuntimeKey<Value>) {
    let old = values[key.name] as? Value
    values[key.name] = value
    if interfaceInputs.contains(key.name) { cachedInterfaces = nil }
    key.didChange(old, value, effects)
  }

  // MARK: - Reading

  /// The interfaces, or nil when chat.db is not readable. Built from what is published now
  /// and cached until a key it read is written; a bundle that could not be built is not
  /// cached, so a read path that opens later is picked up on the next call.
  func interfaces() -> ServerInterfaces? {
    if let cachedInterfaces { return cachedInterfaces }
    recording = []
    let built = factory.interfaces(privateAPI: privateAPIClient())
    interfaceInputs = recording ?? []
    recording = nil
    interfaceBuilds += 1
    cachedInterfaces = built
    return built
  }

  /// The Private API for everything that runs in the MESSAGES helper, when
  /// `enable_private_api` is on. Nil too when only the FaceTime Private API is switched on,
  /// which is what sends a text through AppleScript there.
  func privateAPIClient() -> (any PrivateAPI)? { client(for: .messages) }

  /// The Private API for the FaceTime helper, when `enable_ft_private_api` is on. The same
  /// client as `privateAPIClient()`; its FaceTime actions route to the FaceTime helper by
  /// their type.
  func faceTimeHelperClient() -> (any PrivateAPI)? { client(for: .faceTime) }

  private func client(for host: HelperHost) -> (any PrivateAPI)? {
    guard let published = value(.privateAPI), published.enabledHelpers.contains(host) else {
      return nil
    }
    return published.client
  }

  /// The process control published with the client.
  var privateAPIRuntime: PrivateAPIRuntime? { value(.privateAPI)?.runtime }

  /// Whether the MESSAGES helper is registered and the Messages Private API is switched on.
  ///
  /// The one answer to `server/info`'s `helper_connected` and the `requires: .privateAPI`
  /// route gate, which is a v1 client's reading of it: the Messages helper. The FaceTime
  /// helper being registered makes this no truer; its routes have their own gate.
  var isHelperConnected: Bool {
    get async { await privateAPIClient()?.isConnected(to: .messages) ?? false }
  }

  /// Whether the FaceTime helper is registered and `enable_ft_private_api` is on.
  ///
  /// Checked by `PrivateAPIStage` for FaceTime routes, so a FaceTime-only configuration
  /// admits them without the Messages helper and a dead FaceTime helper refuses them even
  /// while Messages is connected.
  var isFaceTimeHelperConnected: Bool {
    get async { await faceTimeHelperClient()?.isConnected(to: .faceTime) ?? false }
  }

  /// Every runtime published or withdrawn from now on; see
  /// `PrivateAPIRuntimeProviding.privateAPIRuntimeChanges()`.
  nonisolated func privateAPIRuntimeChanges() -> AsyncStream<PrivateAPIRuntime?> {
    effects.privateAPIRuntimeChanges.stream()
  }
}
