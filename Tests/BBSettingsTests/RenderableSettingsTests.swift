//  RenderableSettingsTests
//
//  `Settings.renderable` is a hand-written list, because Swift cannot enumerate a type's
//  static members. That makes omission the obvious failure: someone declares a setting with a
//  presentation, forgets the list, and it silently never appears in the app, which is the
//  exact bug the generated settings screen exists to prevent.
//
//  These are what keep the list honest. The coverage check reads the registry's declarations
//  from the source rather than counting them: a pinned count had to be edited by every change
//  that added a setting, which is a number to keep in step rather than a fact being checked.

import BBSettings
import BBTestSupport
import Foundation
import Testing

@Suite("Renderable settings")
struct RenderableSettingsTests {

  @Test("every renderable setting has a real presentation")
  func presentations() {
    for setting in Settings.renderable {
      #expect(!setting.presentation.label.isEmpty, "\(setting.key) has no label")
      // The section is a `SettingSection` case, so "has no section" cannot compile; its
      // title and summary are checked by `SettingSectionTests`.
      // `.custom` means the settings screen renders it with a bespoke view rather than
      // a generated control: used where the OPTIONS are runtime data, like this
      // machine's network interfaces or the installed connection methods.
      //
      // It must still be in this list, because that is what puts it on screen at all.
      // The failure this guards against is the other one: a custom setting with no
      // bespoke renderer falls through to a read-only row, which looks like a setting
      // that cannot be changed rather than one nobody wired up. `bind_address` was in
      // exactly that state: a picker written and a setting that never appeared.
      if case .custom = setting.presentation.control {
        #expect(
          Self.customRenderers.contains(setting.key),
          "\(setting.key) is .custom but SettingsView has no bespoke view for it"
        )
      }
    }
  }

  /// Keys the settings screen renders with a bespoke view. Kept here so adding a `.custom`
  /// setting without writing its view fails loudly.
  static let customRenderers: Set<String> = [
    "bind_address", "connection_method", "ntfy_events",
  ]

  @Test("keys are unique")
  func uniqueKeys() {
    let keys = Settings.renderable.map(\.key)
    #expect(Set(keys).count == keys.count, "a setting is listed twice")
  }

  /// Every renderable key must be a real settings key. A typo here would produce a row
  /// that reads and writes a setting nothing else uses: it would look like it worked.
  @Test("every renderable key is a declared key")
  func keysAreDeclared() {
    for setting in Settings.renderable {
      #expect(
        Settings.allKeys.contains(setting.key),
        "\(setting.key) is not in Settings.allKeys"
      )
    }
  }

  static let everyDeclarationListed = PolicyRule(
    rule: "Every `Setting` the registry declares is in `Settings.all`, and every one declared "
      + "with a `presentation:` is in `Settings.renderable`, or it never appears in the app.",
    fix: "Add the setting's `.erased` to `Settings.renderable` if it has a presentation, or to "
      + "`Settings.hidden` if it is bookkeeping, in `SettingsRegistry.swift`.",
    home: #".claude/docs/database.md, "Settings storage""#)

  /// Every `static let x = Setting<…>("key", …)` in the registry's files, by key, and whether
  /// its initializer passes a `presentation:`. Swift cannot enumerate a type's static members,
  /// so the declarations are read from the source, which is the fact the lists have to hold.
  static func declarations() throws -> [(key: String, presented: Bool, at: String)] {
    let declaration = try Regex(#"static\s+let\s+\w+\s*=\s*Setting<[^>]+>\(\s*"([^"]+)""#)
    var found: [(key: String, presented: Bool, at: String)] = []
    for file in try SourceScanner.swiftFiles(under: "Sources/BBSettings", minimum: 5)
    where file.name.hasPrefix("SettingsRegistry") {
      let code = file.code
      let matches = code.matches(of: declaration)
      for (index, match) in matches.enumerated() {
        guard let key = match.output[1].substring.map(String.init) else { continue }
        // The initializer runs to the next declaration, or to the end of the file.
        let end = index + 1 < matches.count ? matches[index + 1].range.lowerBound : code.endIndex
        let line = code[..<match.range.lowerBound].split(
          separator: "\n", omittingEmptySubsequences: false
        ).count
        found.append(
          (
            key, code[match.range.upperBound..<end].contains("presentation:"),
            "\(file.path):\(line)"
          ))
      }
    }
    return found
  }

  @Test("the lists hold every declared setting, and every presented one is renderable")
  func coverage() throws {
    let declared = try Self.declarations()
    #expect(!declared.isEmpty, "no `Setting` declaration was read; the scan is not reading")
    let all = Set(Settings.allKeys)
    let renderable = Set(Settings.renderable.map(\.key))
    let offenders =
      declared.filter { !all.contains($0.key) }.map { "\($0.at): \($0.key) is in neither list" }
      + declared.filter { $0.presented && !renderable.contains($0.key) }
      .map { "\($0.at): \($0.key) has a presentation and is not in `Settings.renderable`" }
    #expect(offenders.isEmpty, Self.everyDeclarationListed.comment(offenders))
  }

  @Test("sections group in declaration order")
  func sections() {
    let sections = Settings.renderableSections
    #expect(!sections.isEmpty)

    // No section appears twice: a regrouping bug would scatter one section's rows
    // across the form.
    let names = sections.map(\.section)
    #expect(Set(names).count == names.count)

    // Every visible setting lands in exactly one section.
    let placed = sections.flatMap(\.settings).map(\.key)
    let expected = Settings.renderable
      .filter { !$0.presentation.isInternal }
      .map(\.key)
    #expect(Set(placed) == Set(expected))
  }

  /// Internal settings are excluded from the form. `ngrok_protocol` is marked internal and
  /// must not get a row.
  @Test("internal settings are not rendered")
  func internalHidden() {
    let rendered = Settings.renderableSections.flatMap(\.settings).map(\.key)
    #expect(!rendered.contains("ngrok_protocol"))
  }

  /// Secrets carry the flag, so the row renders a secure field rather than plain text.
  @Test("secret settings are marked secret")
  func secrets() {
    for setting in Settings.renderable where Settings.secretKeys.contains(setting.key) {
      #expect(setting.isSecret, "\(setting.key) is a secret key but is not marked secret")
    }
  }
}

@Suite("Setting erasure")
struct SettingErasureTests {

  /// Boxing must not lose the value. A wrong unbox would make a row read one setting and
  /// write another type into it.
  @Test("numeric boxes convert both ways")
  func numericBoxes() {
    #expect(SettingBox.int(42).intValue == 42)
    #expect(SettingBox.int(42).doubleValue == 42.0)
    #expect(SettingBox.double(1.5).doubleValue == 1.5)
    // Truncating, which is what a whole-number control needs from a Double setting.
    #expect(SettingBox.double(1.9).intValue == 1)
    #expect(SettingBox.string("no").intValue == nil)
    #expect(SettingBox.bool(true).intValue == nil)
  }

  @Test("boxes do not silently coerce across kinds")
  func noCoercion() {
    #expect(SettingBox.string("true").boolValue == nil)
    #expect(SettingBox.bool(true).stringValue == nil)
    #expect(SettingBox.int(1).stringValue == nil)
  }
}
