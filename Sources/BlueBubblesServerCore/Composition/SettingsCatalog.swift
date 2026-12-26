//  SettingsCatalog
//  Every settings key this server knows, from every place a key is declared.
//
//  Keys are declared in four places, and no one of them is the whole list: the core registry
//  (`Settings.all`, which carries the feature flags and the reserved Electron rows), each
//  manifest's fields under its namespace, and the prepared stamp `ServiceSettingsBridge.prepare`
//  writes for each manifest. Only the composition root sees all four, so the catalog is built
//  here.
//
//  What it is for: an override that names no key. Unchecked, `--set sockt_port=1` parses, is
//  layered over the store, and is read by nothing, so the server comes up on the default port
//  with no word about why. The CLI refuses an unknown `--set` key before anything starts, the way
//  it refuses one with no `=`; the app, which cannot refuse its launch arguments, and the
//  config file, whose problems are reported rather than fatal, log each unknown key when the
//  server starts. Only the KEY is ever named: the value may be a credential.

import BBBuiltIns
import BBServiceKit
import BBSettings
import Foundation

package enum SettingsCatalog {

  /// Every key a setting can be stored or overridden under.
  package static let keys: Set<String> = Set(Settings.allKeys)
    .union(
      BuiltInManifests.all.flatMap { manifest in
        manifest.fields.map { manifest.storageKey(for: $0.key) }
      }
    )
    .union(BuiltInManifests.all.map(ServiceSettingsBridge.preparedStampKey(for:)))

  package static func knows(_ key: String) -> Bool { keys.contains(key) }

  /// The keys among `values` that name nothing, sorted so a report reads the same each time.
  package static func unknownKeys(in values: [String: String]) -> [String] {
    values.keys.filter { !knows($0) }.sorted()
  }
}
