//  MCPTokenSecrecyPolicyTests
//  The files that hold a new MCP access token show it and copy it, and do nothing else
//  with it.
//
//  A token is shown once: the server keeps a hash, so the copy in the app's sheet, in
//  setup's step and on the command's standard output is the only one there is. The same
//  files build the configuration an assistant is given, which has the token in it. Neither
//  may reach a log line, a preference or a debugging print, and nothing at run time would
//  say so if one did: the log would simply hold a working credential.
//
//  `MCPTokenFlowTests` records what the registry logs during a mint and finds no token in
//  it. That covers the logger those files are handed today. This covers the one somebody
//  adds tomorrow: the files name no logger and no store at all.

import BBTestCore
import Testing

@Suite("A new MCP access token is shown and copied, and nothing else")
struct MCPTokenSecrecyPolicyTests {

  static let shownOnce = PolicyRule(
    rule: "A file that holds a new MCP access token, or the configuration built from it, "
      + "names no logger, no `print` and no preference store.",
    fix: "Show the value (`CopyableValue`, `CopyableSnippet`) or hand it to the caller. Log "
      + "the token's row id where a log line is needed, which is what the registry does.",
    home: #"docs/MCP.md, "Access tokens""#)

  /// The app's files the token or its configuration passes through.
  static let appFiles = [
    "Sources/BlueBubblesAppCore/Models/MCPClientsModel.swift",
    "Sources/BlueBubblesAppCore/Models/MCPTokenCreation.swift",
    "Sources/BlueBubblesAppCore/Policy/MCPClientSnippets.swift",
    "Sources/BlueBubblesAppCore/Policy/MCPConnectSteps.swift",
    "Sources/BlueBubblesApp/Views/MCPConnectGuide.swift",
    "Sources/BlueBubblesApp/Views/MCPTokenSheet.swift",
    "Sources/BlueBubblesApp/Views/Components/CopyableSnippet.swift",
  ]

  /// The command line's, which prints: the token on standard output is its whole purpose.
  static let commandFile = "Sources/BlueBubblesServer/MCPCommands.swift"

  nonisolated(unsafe) private static let logging = try! SourceScanner.regex(
    #"\bimport\s+(Logging|os|OSLog)\b|\b[Ll]ogger\b|\bNSLog\(|\bos_log\("#)
  nonisolated(unsafe) private static let storing = try! SourceScanner.regex(
    #"\bUserDefaults\b|@AppStorage\b|@SceneStorage\b|\bPreferenceWriter\b"#)
  nonisolated(unsafe) private static let printing = try! SourceScanner.regex(
    #"\b(print|debugPrint|dump)\("#)

  private static func logs(_ code: String) -> Bool { code.contains(logging) }
  private static func stores(_ code: String) -> Bool { code.contains(storing) }
  private static func prints(_ code: String) -> Bool { code.contains(printing) }

  @Test("No file the token passes through logs, prints or stores")
  func shownAndCopiedOnly() throws {
    var offenses: [Offense] = []
    for path in Self.appFiles {
      let file = try SourceScanner.file(path)
      for line in file.codeLines
      where Self.logs(line.code) || Self.stores(line.code) || Self.prints(line.code) {
        offenses.append(Offense(file, line))
      }
    }
    let command = try SourceScanner.file(Self.commandFile)
    for line in command.codeLines where Self.logs(line.code) || Self.stores(line.code) {
      offenses.append(Offense(command, line))
    }
    #expect(offenses.isEmpty, Self.shownOnce.comment(offenses))
  }

  /// The command prints three things: the token from `create`, the list, and what `revoke`
  /// did. The token is in exactly one of them, and it is the value `creation` puts on
  /// standard output and nowhere else.
  @Test("The command line prints the token in one place")
  func commandPrintsTheTokenOnce() throws {
    let lines = try SourceScanner.file(Self.commandFile).codeLines.map(\.code)
    let tokenRead = try SourceScanner.regex(#"\.token\b"#)
    let tokenReads = lines.filter { $0.contains(tokenRead) }
    #expect(
      tokenReads.count == 1 && tokenReads[0].contains("standardOutput: minted.token"),
      Comment(
        rawValue: "\(Self.commandFile) reads the token somewhere other than the value it "
          + "writes to standard output:\n" + tokenReads.joined(separator: "\n")))
    let printsOfOutput = lines.filter { $0.contains("print(output.standardOutput)") }
    #expect(printsOfOutput.count == 1, "the token is no longer printed exactly once")
  }

  @Test("The scan recognizes each thing it refuses")
  func recognizesOffenders() {
    for line in [
      "import Logging", "let logger = Logger(label: \"x\")", "logger.info(\"minted\")",
      "NSLog(\"%@\", token)", "os_log(\"token\")", "self.logger.info(\"minted\")",
    ] {
      #expect(Self.logs(line), "missed: \(line)")
    }
    for line in ["UserDefaults.standard.set(token, forKey: \"t\")", "@AppStorage(\"t\") var t"] {
      #expect(Self.stores(line), "missed: \(line)")
    }
    for line in ["print(token)", "debugPrint(minted)", "dump(creation)"] {
      #expect(Self.prints(line), "missed: \(line)")
    }
    for line in ["CopyableValue(minted.token)", "Pasteboard.copy(text)", "let blueprint = 1"] {
      #expect(!Self.logs(line) && !Self.stores(line) && !Self.prints(line), "refused: \(line)")
    }
  }
}
