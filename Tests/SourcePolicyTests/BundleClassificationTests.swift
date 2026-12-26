//  BundleClassificationTests
//  Every test target is classified as OS-dependent or not, in exactly one of two lists.
//
//  A VM on an older macOS runs only the bundles `Tools/compat/os-dependent-bundles.txt` lists,
//  so a target left off it is a target no older release ever runs. That is right for a bundle
//  of pure logic and wrong for one that reaches SQLite, Foundation's encoders or the system,
//  and nothing about adding a target asks which it is. `os-independent-bundles.txt` is the
//  other answer, each line with its reason, so an unclassified target fails here when it is
//  added rather than passing on this Mac and never running on Sonoma.

import BBTestCore
import Foundation
import Testing

@Suite("Every test bundle is classified for the macOS VMs")
struct BundleClassificationTests {

  static let classified = PolicyRule(
    rule: "Every test target in `Package.swift` is listed in exactly one of "
      + "`Tools/compat/os-dependent-bundles.txt` and `Tools/compat/os-independent-bundles.txt`, "
      + "with the reason, and each line names a test target.",
    fix: "Add the target to the list it belongs in, with a one-line reason: os-dependent when its "
      + "answer comes from the OS (SQLite, Foundation's encoders, the system), os-independent "
      + "otherwise. Remove a line for a target that no longer exists.",
    home: #"docs/agents/workflow.md, "The OS-dependent subset is one list""#)

  /// The bundle each non-comment line names, with the reason after it.
  static func entries(_ path: String) throws -> [(name: String, reason: String)] {
    try Repository.read(path).split(separator: "\n").compactMap { line in
      let text = line.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
      let words = text.split(separator: " ", omittingEmptySubsequences: true)
      guard let name = words.first else { return nil }
      return (String(name), words.dropFirst().joined(separator: " "))
    }
  }

  @Test("Each test target is in exactly one list, each with a reason")
  func everyTargetIsClassified() throws {
    let manifest = try SourceScanner.file("Package.swift").code
    let declaration = try SourceScanner.regex(#"\.testTarget\(\s*name:\s*"([A-Za-z0-9]+)""#)
    let targets = Set(
      manifest.matches(of: declaration).compactMap { $0.output[1].substring.map(String.init) })
    #expect(!targets.isEmpty, "no test target was read from Package.swift")

    let dependent = try Self.entries("Tools/compat/os-dependent-bundles.txt")
    let independent = try Self.entries("Tools/compat/os-independent-bundles.txt")
    let listed = dependent.map(\.name) + independent.map(\.name)
    var offenders: [String] = []
    for target in targets.sorted() where !listed.contains(target) {
      offenders.append("\(target): in neither list")
    }
    for name in Set(listed).sorted() where listed.filter({ $0 == name }).count > 1 {
      offenders.append("\(name): listed more than once")
    }
    for entry in dependent + independent {
      if !targets.contains(entry.name) { offenders.append("\(entry.name): no such test target") }
      if entry.reason.isEmpty { offenders.append("\(entry.name): no reason") }
    }
    #expect(offenders.isEmpty, Self.classified.comment(offenders))
  }
}
