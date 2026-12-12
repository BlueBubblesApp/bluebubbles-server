//  UploadPathConfinementTests
//  A path a client named may only be a file this server handed it.
//
//  `filePath` in a JSON send body was taken verbatim, and the only check anywhere was
//  `FileManager.fileExists`. This process holds Full Disk Access, so an authenticated caller
//  with nothing but `messages:write` could name `chat.db`, a keychain, an SSH key or the
//  server's own `app.db`, have it staged into Messages' container, and have it sent to a chat
//  of their choosing — turning "holds the API password" into "holds the whole disk". The
//  refusal message was a filesystem-existence oracle over every other path besides.
//
//  Confining it breaks no client: the reference's message validator joins `part.attachment`
//  — a NAME — onto a fixed directory, and its routers only ever pass a server-derived
//  `attachmentPath`. The absolute-path door is this server's own addition.
//
//  Two halves here, and the second is the one that lasts. The behavior tests pin what
//  `confined` does; the source scan pins that every place a client's path enters actually
//  calls it, which is the half a new route would otherwise quietly skip.

import BBAppStore
import BBHandlers
import BBInterfaces
import BBMedia
import BBTestSupport
import Foundation
import Testing

@Suite("Upload path confinement")
struct UploadPathConfinementTests {

  static let confinedPaths = PolicyRule(
    rule: "A file path a client named is confined to the upload store before anything reads "
      + "it: it may only be a file this server handed the client.",
    fix: "Pass the value through `UploadStore.sendable(_:presentedAs:)`, or "
      + "`UploadStore.confined` where there is no name to give it, within a dozen lines of "
      + "reading it.",
    home: ".claude/docs/decisions/audit-passes.md, "
      + #""A client-named `filePath` is confined to the upload store""#)

  private func store() -> (UploadStore, URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-confine-\(UUID().uuidString)")
    return (UploadStore(directory: root), root)
  }

  @Test("A file inside the upload directory is accepted and returned canonical")
  func acceptsAnUploadedFile() throws {
    let (uploads, root) = store()
    let written = try uploads.write(Data("x".utf8), named: "photo.jpg")
    // The path this server actually hands a client, round-tripped back in.
    #expect(try uploads.confined(written) == UploadStore.canonical(written))
    #expect(try uploads.confined(written).hasPrefix(UploadStore.canonical(root.path)))
  }

  @Test("The relative path the upload route hands out resolves against the store")
  func acceptsTheRelativeUploadPath() throws {
    let (uploads, root) = store()
    let staged = try uploads.stage(Data("x".utf8), named: "photo.jpg")
    let handedOut = uploads.clientPath(of: staged)
    // `<uuid>/<file>`, the reference's form, and not this Mac's layout.
    #expect(!handedOut.hasPrefix("/"))
    #expect(handedOut.split(separator: "/").count == 2)
    #expect(try uploads.confined(handedOut) == UploadStore.canonical(staged))
    #expect(try uploads.confined(handedOut).hasPrefix(UploadStore.canonical(root.path)))
  }

  @Test("A relative path is confined like an absolute one")
  func refusesRelativeTraversal() throws {
    let (uploads, _) = store()
    // Resolved against the STORE, so these climb out of it; resolved against the working
    // directory they would name whatever the process happened to start in.
    for path in ["../../../../etc/passwd", "a/../../outside", "", "."] {
      #expect(throws: (any Error).self, "\(path)") { _ = try uploads.confined(path) }
    }
  }

  @Test("An absolute path elsewhere on the disk is refused")
  func refusesAnArbitraryPath() throws {
    let (uploads, _) = store()
    // The reachable primitive: a real, readable, sensitive file this process can open.
    for path in [
      "/etc/passwd",
      NSHomeDirectory() + "/Library/Messages/chat.db",
      NSHomeDirectory() + "/Library/Keychains/login.keychain-db",
    ] {
      #expect(throws: (any Error).self) { _ = try uploads.confined(path) }
    }
  }

  @Test("Traversal out of the upload directory is refused")
  func refusesTraversal() throws {
    let (uploads, root) = store()
    // The reason the comparison resolves both sides rather than testing the raw prefix: this
    // string DOES start with the upload directory.
    let escape = root.appendingPathComponent("a/../../../../etc/passwd").path
    #expect(throws: (any Error).self) { _ = try uploads.confined(escape) }
  }

  @Test("A symlink inside the upload directory pointing out of it is refused")
  func refusesSymlinkEscape() throws {
    let (uploads, root) = store()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let link = root.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(
      at: link, withDestinationURL: URL(fileURLWithPath: "/etc"))
    // Lexically under the upload directory; actually not. Only resolving symlinks catches it,
    // and a client can create one of these through any route that writes a name it chooses.
    #expect(throws: (any Error).self) {
      _ = try uploads.confined(link.appendingPathComponent("passwd").path)
    }
  }

  @Test("The refusal names the rule, not the path")
  func refusalIsNotAnOracle() throws {
    let (uploads, _) = store()
    // Two paths that differ in whether they exist must be refused identically, or the error
    // answers "is there a file here?" for anywhere on the disk.
    var messages: Set<String> = []
    for path in ["/etc/passwd", "/etc/definitely-not-a-real-file-\(UUID().uuidString)"] {
      do {
        _ = try uploads.confined(path)
        Issue.record("\(path) should have been refused")
      } catch {
        messages.insert(String(describing: error))
        #expect(!String(describing: error).contains("passwd"))
      }
    }
    #expect(messages.count == 1, "an existing and a missing path must refuse identically")
  }

  // MARK: - The rule the compiler cannot check

  @Test("Every handler that reads a client-named file path confines it")
  func everyClientPathIsConfined() throws {
    // A new route that reads `filePath` out of a request body and passes it on is the
    // regression this catches, and it is exactly the shape the original defect had. A scan
    // that finds nothing passes while looking exactly like full coverage, hence the floor.
    let files = try SourceScanner.files(
      under: ["Sources/BBHandlers"], recursive: false, minimum: 11)

    var offenses: [Offense] = []
    var confinedSites = 0

    for file in files {
      let lines = file.lines
      for (index, line) in lines.enumerated() {
        let code = line.code
        // Reading a path OUT of a request: `requireString("filePath"...)`,
        // `part["filePath"]?.stringValue`, `["attachmentPath"]`.
        let readsAPath =
          (code.contains("\"filePath\"") || code.contains("\"attachmentPath\""))
          && (code.contains("requireString") || code.contains("stringValue"))
        // `sendable` is `confined` and then the rename, as one call.
        let confines = { (code: String) in
          code.contains(".confined(") || code.contains(".sendable(")
        }
        guard readsAPath else {
          if confines(code) { confinedSites += 1 }
          continue
        }
        // The read is fine as long as the value is confined within a dozen lines: the
        // two are deliberately close together so this can be read locally. Twelve rather than
        // a handful because a `guard` rejecting the missing case sits between them.
        let window = lines[index..<min(index + 12, lines.count)].map(\.code)
        if window.contains(where: confines) {
          confinedSites += 1
        } else {
          offenses.append(Offense(file, line))
        }
      }
    }

    // Both directions. The floor is what stops this passing because the matcher stopped
    // matching, which is how a scanner silently retires.
    #expect(
      confinedSites >= 2,
      "the scan found \(confinedSites) confined sites; it is not reading the handlers")
    #expect(offenses.isEmpty, Self.confinedPaths.comment(offenses))
  }
}
