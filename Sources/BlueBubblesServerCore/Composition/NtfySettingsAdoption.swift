//  NtfySettingsAdoption
//  Moving an existing install's ntfy configuration into the ntfy integration, once.
//
//  An existing install may hold ntfy's configuration as four core settings (`ntfy_topic`,
//  `ntfy_server`, `ntfy_events`, `ntfy_token`); the integration reads four manifest fields
//  in its own namespace. An install that had ntfy working must not come up silently
//  publishing nothing because its topic moved.
//
//  ## Why the composition root runs it, and not the service
//
//  `NtfyDeliveryService` cannot do it: the old keys are core settings and the old token is a
//  core SECRET, which no manifest may declare, so a service doing this has to hold the raw
//  store, and no service is handed one (`ScopedSettingsProviding`). Moving core settings
//  into a namespace is the host's work, so it runs in
//  `ServerComposition.prepareServiceSettings`, before any service reads its settings, and as
//  ntfy in the audit log because it is ntfy's data.
//
//  See `NtfySettingsAdoptionTests`, and `Sources/BlueBubblesApp/AGENTS.md`.

import BBBuiltIns
import BBServiceKit
import BBSettings
import Foundation

enum NtfySettingsAdoption {

  /// Adopts the legacy configuration if there is one and the integration has none.
  ///
  /// Guarded on the TOPIC, on both sides. A topic is what makes an ntfy configuration exist
  /// at all, so "the integration has none and the old key has one" is exactly the state that
  /// needs adopting; and a topic already in the new namespace is the person's own, which an
  /// adoption must fill a gap around rather than overwrite.
  ///
  /// The old keys are read and cleared through their declarations, and the new ones are the
  /// manifest's fields named by `NtfyFields`, the handles the service reads them by: a typo
  /// on either side would read as "not configured" rather than as an error, which is the
  /// quietest way for this to break.
  ///
  /// - Returns: whether anything was moved, so the caller can log it.
  @discardableResult
  static func run(store: SettingsStore, manifest: ServiceManifest) async throws -> Bool {
    func key(_ field: KeyPath<NtfyFields, ManifestField<String>>) -> String {
      manifest.storageKey(for: field)
    }

    let existing = await store.string(forKey: key(\.topic)) ?? ""
    guard existing.isEmpty else { return false }

    let legacyTopic = await store.get(Settings.ntfyTopic)
    guard !legacyTopic.trimmingCharacters(in: .whitespaces).isEmpty else { return false }

    // Read before the write, because the batch body cannot await.
    let server = await store.get(Settings.ntfyServer)
    let events = await store.get(Settings.ntfyEvents)
    // `nil` means the Keychain could not be read (an unset secret returns an empty
    // `SecureString`). Collapsing `nil` to `""` would migrate the topic without the token
    // and then clear the legacy keys, losing the credential on the next start.
    guard let secretToken = await store.secret(Settings.ntfyToken) else {
      throw SettingsError.keychainUnavailable(key: Settings.ntfyToken.key, status: -1)
    }
    let token = secretToken.unsafeStringValue()

    // ONE batch: the new fields and the clearing of the old ones commit together or not at
    // all. Written one at a time, the topic landed first, and the guard above reads exactly
    // that topic: a failure on any later write (the token's Keychain write is the likely one)
    // left an adoption that could never be retried, with the server, the events and the
    // credential stranded under keys nothing reads any more.
    try await store.write { batch in
      batch.setDynamic(legacyTopic, forKey: key(\.topic), isSecret: false)
      if !server.isEmpty {
        batch.setDynamic(server, forKey: key(\.server), isSecret: false)
      }
      if !events.isEmpty {
        batch.setDynamic(events, forKey: key(\.events), isSecret: false)
      }
      // Written AS A SECRET. Carried across as a plain row it would be a downgrade in storage
      // nobody asked for, and the same failure `LegacyConfigMigration` exists to avoid.
      if !token.isEmpty {
        batch.setDynamic(token, forKey: key(\.token), isSecret: true)
      }
      // Cleared in the same batch, so the old configuration is gone exactly when the new one
      // exists, and a batch that fails leaves both as they were for the next start to retry.
      // Through the declarations, so each clear is checked as a write of that setting is.
      try batch.set(Settings.ntfyTopic, to: "")
      try batch.set(Settings.ntfyToken, to: "")
    }
    return true
  }
}
