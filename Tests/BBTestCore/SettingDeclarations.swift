//  SettingDeclarations
//  Every `Setting` the registry declares, read from the registry's source.
//
//  Swift cannot enumerate a type's static members, so a check that has to see EVERY
//  declaration (not the ones a hand-written list remembered) reads them from the files that
//  make them. Shared by `RenderableSettingsTests`, which holds the lists to the declarations,
//  and `SettingReaderPolicyTests`, which holds every presented one to a reader.

import Foundation

/// One `static let x = Setting<…>("key", …)` in a `SettingsRegistry*.swift` file.
package struct SettingDeclaration: Sendable {
  /// The Swift name, as in `Settings.<name>`.
  package let name: String
  /// The storage key.
  package let key: String
  /// Whether the initializer passes a `presentation:`, which is what gives it a row.
  package let presented: Bool
  /// `path:line`, for a failure message.
  package let at: String

  /// Every declaration, in file order.
  package static func all() throws -> [SettingDeclaration] {
    let declaration = try SourceScanner.regex(
      #"static\s+let\s+(\w+)\s*=\s*Setting<[^>]+>\(\s*"([^"]+)""#)
    var found: [SettingDeclaration] = []
    for file in try SourceScanner.swiftFiles(under: "Sources/BBSettings", minimum: 5)
    where file.name.hasPrefix("SettingsRegistry") {
      let code = file.code
      let matches = code.matches(of: declaration)
      for (index, match) in matches.enumerated() {
        guard let name = match.output[1].substring.map(String.init),
          let key = match.output[2].substring.map(String.init)
        else { continue }
        // The initializer runs to the next declaration, or to the end of the file.
        let end = index + 1 < matches.count ? matches[index + 1].range.lowerBound : code.endIndex
        let line = code[..<match.range.lowerBound].split(
          separator: "\n", omittingEmptySubsequences: false
        ).count
        found.append(
          SettingDeclaration(
            name: name, key: key,
            presented: code[match.range.upperBound..<end].contains("presentation:"),
            at: "\(file.path):\(line)"))
      }
    }
    return found
  }
}
