//  AlertIdentityPolicyTests
//  An alert's source, an error's domain and a dedupe key are spelled in one file.
//
//  All three reach clients: the v2 alert carries the source and the key, and its diagnostic
//  report the domain. Typed at each raise site they had split one subsystem three ways, and
//  a client filtering by source saw two names for one thing. `Subsystem` and `AlertKey` are
//  not literal-expressible, so the compiler refuses a bare string; what is left is building
//  one from a raw string, which only the identity files and the reader that restores a stored
//  row may do, and a string literal passed under one of the three labels to something that is
//  not an alert at all, which is allowed only where the file says why.
//
//  The identity files are `AlertIdentity.swift` in BBCore, for what several modules share, and
//  at most one more per module, named for it (`AlertIdentity+Proxy.swift`), for what only that
//  module and those above it raise. They are listed by name, so a new one is a decision rather
//  than a filename.

import BBTestCore
import Testing

@Suite("Alert identity is spelled once")
struct AlertIdentityPolicyTests {

  static let spelledOnce = PolicyRule(
    rule: "An alert source, an error domain and a dedupe key come from the constants in "
      + "`Sources/BBCore/AlertIdentity.swift` or a module's `AlertIdentity+<Module>.swift`, "
      + "never from a string at the raise site.",
    fix: "Use an existing `Subsystem` or `AlertKey` constant, or add one to the identity file "
      + "of the lowest module every raiser links (BBCore's when they share nothing else), with "
      + "a comment saying where the value goes. Keep any value already on the wire as it is.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  /// The files that declare the constants: BBCore's, for what several modules share, and one
  /// per module for what only it and the modules above it raise.
  private static let identityFiles: Set<String> = [
    "Sources/BBCore/AlertIdentity.swift",
    "Sources/BBAppStore/AlertIdentity+AppStore.swift",
    "Sources/BBAudit/AlertIdentity+Audit.swift",
    "Sources/BBAuth/AlertIdentity+Auth.swift",
    "Sources/BBBuiltIns/AlertIdentity+BuiltIns.swift",
    "Sources/BBCertificates/AlertIdentity+Certificates.swift",
    "Sources/BBEvents/AlertIdentity+Events.swift",
    "Sources/BBExport/AlertIdentity+Export.swift",
    "Sources/BBGenmoji/AlertIdentity+Genmoji.swift",
    "Sources/BBIMessage/AlertIdentity+IMessage.swift",
    "Sources/BBInterfaces/AlertIdentity+Interfaces.swift",
    "Sources/BBLicenseModel/AlertIdentity+License.swift",
    "Sources/BBMedia/AlertIdentity+Media.swift",
    "Sources/BBPersistence/AlertIdentity+Persistence.swift",
    "Sources/BBProxy/AlertIdentity+Proxy.swift",
    "Sources/BBSettings/AlertIdentity+Settings.swift",
    "Sources/BBTooling/AlertIdentity+Tooling.swift",
    "Sources/BBUpdates/AlertIdentity+Updates.swift",
    "Sources/BlueBubblesAppCore/AlertIdentity+App.swift",
    "Sources/BlueBubblesServerCore/AlertIdentity+ServerCore.swift",
  ]

  /// Where else a value may be built from a raw string, and why.
  private static let constructors: [String: String] = [
    "Sources/BBAppStore/AlertRepository.swift": "restores a stored row, whatever it was spelled"
  ]

  /// Where a string literal under `source:` is not an alert's.
  private static let literals: [String: String] = [
    "Sources/BlueBubblesApp/Views/APIDocsView.swift": "`WKUserScript(source:)` is a script"
  ]

  @Test("No source, domain or dedupe key is built from a raw string outside the constants")
  func valuesComeFromTheConstants() throws {
    let construction = try SourceScanner.regex(#"\b(Subsystem|AlertKey)(\.init)?\(rawValue:"#)
    let literal = try SourceScanner.regex(#"\b(source|dedupeKey|domain): ""#)
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
    var constants = 0
    var offenses: [Offense] = []
    for file in files {
      for line in file.codeLines {
        let code = line.code
        if code.contains(construction) {
          if Self.identityFiles.contains(file.path) {
            constants += 1
          } else if Self.constructors[file.path] == nil {
            offenses.append(Offense(file, line))
          }
        }
        if code.contains(literal), Self.literals[file.path] == nil {
          offenses.append(Offense(file, line))
        }
      }
    }
    #expect(constants >= 90, "found \(constants) constants; the scan has stopped reading them")
    #expect(offenses.isEmpty, Self.spelledOnce.comment(offenses))
  }

  static let oneFilePerModule = PolicyRule(
    rule: "The identity constants are declared in BBCore's `AlertIdentity.swift` and in at most "
      + "one `AlertIdentity+<Module>.swift` per module, each listed in this suite.",
    fix: "Add the constant to the module's existing identity file, or list a module's first one "
      + "in `identityFiles`. Never declare a constant in a second file of the same module.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  @Test("Every identity file is listed, one per module, and declares something")
  func identityFilesAreTheListedOnes() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
    let found = files.filter { file in
      let name = file.path.split(separator: "/").last.map(String.init) ?? ""
      return name == "AlertIdentity.swift" || name.hasPrefix("AlertIdentity+")
    }
    let unlisted = found.filter { !Self.identityFiles.contains($0.path) }
    #expect(
      unlisted.isEmpty,
      Self.oneFilePerModule.comment(
        unlisted.map { Offense(path: $0.path, line: 1, text: "an identity file not listed here") }))
    #expect(Set(found.map(\.path)) == Self.identityFiles, "a listed identity file is missing")

    let modules = Self.identityFiles.map { $0.split(separator: "/")[1] }
    #expect(Set(modules).count == modules.count, "a module has two identity files")

    for file in found {
      #expect(
        file.codeLines.contains { $0.code.contains("package static") },
        "\(file.path) declares no constant")
    }
  }
}
