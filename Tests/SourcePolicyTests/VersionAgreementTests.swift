//  VersionAgreementTests
//  Every spelling of the macOS floor agrees with `Package.swift`, and no document or script
//  names the CI Xcode.
//
//  The floor is declared in the manifest, and a handful of files that cannot read it spell it
//  again: SwiftLint's configuration, the app's `Info.plist`, the static compatibility check,
//  the two tool packages and the appcast's defaults. Raising the floor in the manifest alone
//  would leave the app claiming to launch where it cannot, and the floor check passing a
//  binary the manifest forbids. `Tools/ci/version-agreement.py` holds each copy to the
//  manifest, and a copy its pattern stops finding fails too. It is a Python script so the
//  pre-commit hook and the gate's Linux job run it without a build; this runs the same
//  script inside `swift test`.

import BBTestCore
import Foundation
import Testing

@Suite("Version agreement")
struct VersionAgreementTests {

  private static let script = "Tools/ci/version-agreement.py"

  @Test("Every spelling of the floor agrees with Package.swift")
  func spellingsAgree() throws {
    let run = try PythonTool.run(Self.script)
    #expect(
      run.status == 0,
      Comment(rawValue: "python3 \(Self.script) found a disagreement:\n" + run.output))
  }

  @Test("Each spelling is reported when it disagrees")
  func eachSpellingIsChecked() throws {
    let run = try PythonTool.run(Self.script, "--self-test")
    #expect(
      run.status == 0,
      Comment(rawValue: "python3 \(Self.script) --self-test failed:\n" + run.output))
  }
}
