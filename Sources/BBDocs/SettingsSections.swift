//  SettingsSections
//  The settings reference in `.claude/docs/database.md`, from `Settings.all` and the manifests.
//
//  One row per declared setting, by storage key: its type, its default, whether it is secret
//  or confidential, whether a change applies live or needs the server restarted, and which
//  built-in services declare reading or writing it. A secret's default is never printed; the
//  cell says "secret". Everything is read off the declarations, so a setting added to the
//  registry is in the table the next time `bb-docs emit` runs.

import BBBuiltIns
import BBServiceKit
import BBSettings
import Foundation

enum SettingsSections {

  static let sections = [
    GeneratedSection("settings-reference") { _ in reference() }
  ]

  static func reference() -> String {
    // Per key, each manifest that names it and how, in the order `BuiltInManifests.all` lists.
    var readers: [String: [String]] = [:]
    for manifest in BuiltInManifests.all {
      var uses: [String: [String]] = [:]
      for entitlement in manifest.entitlements {
        switch entitlement {
        case .readSettings(let keys): for key in keys { uses[key, default: []].append("reads") }
        case .writeSettings(let keys): for key in keys { uses[key, default: []].append("writes") }
        default: continue
        }
      }
      for (key, how) in uses {
        readers[key, default: []].append("\(manifest.name) (\(how.joined(separator: ", ")))")
      }
    }
    var table = MarkdownTable(
      "Key", "Label", "Type", "Default", "Secret", "A change applies", "Declared by")
    for setting in Settings.all.sorted(by: { $0.key < $1.key }) {
      // A setting with no presentation is given its key as a label; that is not a label.
      let label = setting.presentation.label == setting.key ? "" : setting.presentation.label
      let secrecy = setting.isSecret ? "secret" : setting.isConfidential ? "confidential" : ""
      let applies =
        switch setting.application {
        case .live: "live"
        case .composition: "on restart"
        }
      table.append(
        code(setting.key), label, type(of: setting), defaultText(of: setting), secrecy, applies,
        (readers[setting.key] ?? []).joined(separator: ", "))
    }
    return table.rendered
  }

  private static func type(of setting: AnySetting) -> String {
    guard case .picker(let options) = setting.presentation.control, !options.isEmpty else {
      return setting.typeTag
    }
    return "\(setting.typeTag): " + list(options.map { code($0.value) }, joiner: "or")
  }

  private static func defaultText(of setting: AnySetting) -> String {
    if setting.isSecret { return "secret" }
    switch setting.defaultValue {
    case .bool(let value): return code(String(value))
    case .int(let value): return code(String(value))
    case .double(let value): return code(String(value))
    case .string(let value): return value.isEmpty ? "empty" : code(value)
    }
  }
}
