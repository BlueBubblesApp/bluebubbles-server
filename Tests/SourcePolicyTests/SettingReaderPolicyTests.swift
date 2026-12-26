//  SettingReaderPolicyTests
//  A setting the app shows a row for is read by something.
//
//  `RenderableSettingsTests` catches a presented setting that never reaches the screen. This
//  catches the opposite: a row that is on screen, takes a value, saves it, and changes
//  nothing, because no code asks for the value. Nothing else can see that. The write
//  succeeds, the settings screen re-reads what was written, and every test of the setting
//  passes, while the behavior it names was never wired up or was unwired later.
//
//  A READ is a call to one of the stores' read methods with the declaration as its argument
//  (`get(Settings.x)`, `valueOrDefault(Settings.x)`, `requireOn(Settings.x)`, `secret(…)`,
//  `resolve(…)`, `persistedValue(…)`, `hasValue(…)`), outside the registry's own files and
//  outside comments. Naming a setting to draw its row (`Settings.x.erased`), to declare an
//  entitlement (`.readSettings([Settings.x])`) or to compare a key (`Settings.x.key`) is not
//  a read, which is the point: those are exactly the references a dead row still has.

import BBTestCore
import Foundation
import Testing

@Suite("Every presented setting has a reader")
struct SettingReaderPolicyTests {

  static let presentedIsRead = PolicyRule(
    rule: "Every `Setting` declared with a `presentation:` is read somewhere outside the "
      + "registry, or its row saves a value that changes nothing.",
    fix: "Read the value where the behavior it names happens (`get`, `valueOrDefault`, "
      + "`requireOn`, `secret`), or remove the setting and its row.",
    home: #"docs/agents/database.md, "Settings storage""#)

  /// The read methods of `SettingsStore`, `ScopedSettings` and the resolver that take a
  /// declaration.
  static let readMethods = [
    "get", "valueOrDefault", "requireOn", "secret", "resolve", "persistedValue", "hasValue",
  ]

  @Test("Every setting with a row is read by something")
  func everyPresentedSettingIsRead() throws {
    let presented = try SettingDeclaration.all().filter(\.presented)
    #expect(presented.count > 20, "few presented settings were read; the scan is not reading")

    // `.simple` boundaries: under the default Unicode rules `settings.get` is one word, so a
    // boundary before `get` never matches after the dot and every read is missed.
    let calls = try SourceScanner.regex(
      #"\b(?:"# + Self.readMethods.joined(separator: "|") + #")\(\s*Settings\.(\w+)\b"#
    )
    var read: Set<String> = []
    for file in try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
    where !file.name.hasPrefix("SettingsRegistry") {
      for match in file.code.matches(of: calls) {
        if let name = match.output[1].substring { read.insert(String(name)) }
      }
    }

    let offenders = presented.filter { !read.contains($0.name) }
      .map { "\($0.at): `\($0.key)` (`Settings.\($0.name)`) has a row and nothing reads it" }
    #expect(offenders.isEmpty, Self.presentedIsRead.comment(offenders))
  }
}
