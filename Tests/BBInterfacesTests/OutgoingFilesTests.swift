//  OutgoingFilesTests
//  The folder an assistant sends files from gives up the plain files in it and nothing a
//  link or a name can reach outside it. The server has Full Disk Access, so a way out of the
//  folder is a way to send anything on the Mac.

import BBCore
import BBInterfaces
import BBMedia
import Foundation
import Testing

@Suite("Outgoing files")
struct OutgoingFilesTests {

  private let root: URL
  private let folder: URL
  private let uploads: UploadStore
  private let files: OutgoingFiles

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("outgoing-\(UUID().uuidString)")
    folder = root.appendingPathComponent("outgoing")
    uploads = UploadStore(directory: root.appendingPathComponent("uploads"))
    files = OutgoingFiles(directory: folder, uploads: uploads)
    try files.prepare()
    try Data("secret".utf8).write(to: root.appendingPathComponent("secret.txt"))
  }

  private func write(_ name: String, _ text: String = "hello") throws {
    try Data(text.utf8).write(to: folder.appendingPathComponent(name))
  }

  @Test("A plain file of any type is sent as a copy under its own name, then deleted")
  func copies() async throws {
    for name in ["menu.pdf", "Caf\u{E9} 👩‍👩‍👧.webp", "no-extension"] {
      try write(name)
      #expect(try files.file(named: name).byteCount == 5)
      let sent = try await files.withCopy(of: name) { path in
        #expect(URL(fileURLWithPath: path).lastPathComponent == name)
        #expect(!path.hasPrefix(folder.path))
        let text = try String(contentsOfFile: path, encoding: .utf8)
        #expect(text == "hello")
        return path
      }
      #expect(!FileManager.default.fileExists(atPath: sent))
      #expect(
        FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path))
    }
  }

  @Test(
    "A name that is not one file's own name is refused",
    arguments: [
      "", ".", "..", ".hidden", "../secret.txt", "/etc/passwd", "a/b.txt", "photo\u{202E}gpj.exe",
      "line\nbreak.txt",
    ])
  func badNames(_ name: String) {
    #expect(throws: OutgoingFiles.Refusal.badName) { try files.file(named: name) }
  }

  @Test("A link to a file outside the folder is refused, symbolic or hard")
  func links() throws {
    let secret = root.appendingPathComponent("secret.txt")
    let manager = FileManager.default
    try manager.createSymbolicLink(
      at: folder.appendingPathComponent("soft.txt"), withDestinationURL: secret)
    try manager.linkItem(at: secret, to: folder.appendingPathComponent("hard.txt"))
    for name in ["soft.txt", "hard.txt"] {
      #expect(throws: OutgoingFiles.Refusal.notAFile, "\(name)") { try files.file(named: name) }
    }
  }

  @Test("The folder itself replaced by a link gives up nothing")
  func folderIsALink() throws {
    try FileManager.default.removeItem(at: folder)
    try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: root)
    #expect(throws: OutgoingFiles.Refusal.notAFile) { try files.file(named: "secret.txt") }
  }

  @Test("A folder, a pipe, an empty file, one too large and one not there are refused")
  func others() throws {
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("album"), withIntermediateDirectories: false)
    #expect(mkfifo(folder.appendingPathComponent("pipe").path, 0o600) == 0)
    try write("empty.txt", "")
    try write("large.mov")
    // Sparse: it has the size and takes no room.
    #expect(
      truncate(
        folder.appendingPathComponent("large.mov").path, off_t(OutgoingFiles.byteLimit + 1)) == 0)
    let expected: [(String, OutgoingFiles.Refusal)] = [
      ("album", .notAFile), ("pipe", .notAFile), ("empty.txt", .empty), ("large.mov", .tooLarge),
      ("gone.txt", .missing),
    ]
    for (name, refusal) in expected {
      #expect(throws: refusal, "\(name)") { try files.file(named: name) }
    }
  }

  // MARK: - Saving an attachment

  private func original(_ text: String = "hello") throws -> String {
    let path = root.appendingPathComponent("original-\(UUID().uuidString)")
    try Data(text.utf8).write(to: path)
    return path.path
  }

  private func isThere(_ name: String) -> Bool {
    FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
  }

  @Test("An attachment is saved whole, for one token, quarantined and not executable")
  func saves() throws {
    let path = try original()
    #expect(chmod(path, 0o755) == 0)
    let saved = try files.save(path, named: "run.command", attachment: "a", for: "one")
    let copy = folder.appendingPathComponent(saved.name).path
    #expect(saved.name == "run.command" && saved.byteCount == 5 && saved.savedFor == "one")
    #expect(try files.file(named: "run.command").savedFor == "one")
    #expect(try String(contentsOfFile: copy, encoding: .utf8) == "hello")
    #expect(
      try FileManager.default.attributesOfItem(atPath: copy)[.posixPermissions] as? Int == 0o600)
    #expect(getxattr(copy, "com.apple.quarantine", nil, 0, 0, 0) > 0)
    try write("mine.txt")
    #expect(try files.file(named: "mine.txt").savedFor == nil)
  }

  @Test("Saving again answers the same copy; another attachment, token or file gets a new name")
  func savesAgain() throws {
    let path = try original()
    func save(_ attachment: String, _ token: String) throws -> String {
      try files.save(path, named: "menu.pdf", attachment: attachment, for: token).name
    }
    #expect(try save("a", "one") == "menu.pdf")
    #expect(try save("a", "one") == "menu.pdf")
    #expect(try save("b", "one") == "menu 2.pdf")
    #expect(try save("a", "two") == "menu 3.pdf")
    try write("menu.pdf", "mine now")
    #expect(try save("a", "one") == "menu 4.pdf")
    #expect(try files.file(named: "menu.pdf").byteCount == 8)
  }

  @Test(
    "Whatever the sender called it, the copy is in the folder under a name that can be sent",
    arguments: ["../../escape.txt", ".zshrc", "...", "", "a/b.txt", "photo\u{202E}gpj.exe"])
  func hostileNames(_ name: String) throws {
    let path = try original()
    for attachment in ["a", "b"] {
      let saved = try files.save(path, named: name, attachment: attachment, for: "one")
      #expect(try files.file(named: saved.name) == saved)
    }
    let long = String(repeating: "x", count: 400) + ".pdf"
    for attachment in ["a", "b"] {
      let saved = try files.save(path, named: long, attachment: attachment, for: "one")
      #expect(try files.file(named: saved.name) == saved)
      #expect(saved.name.hasSuffix(".pdf"))
    }
  }

  @Test("A link waiting under the name is neither followed nor replaced")
  func savesPastALink() throws {
    try FileManager.default.createSymbolicLink(
      at: folder.appendingPathComponent("menu.pdf"),
      withDestinationURL: root.appendingPathComponent("secret.txt"))
    let saved = try files.save(try original(), named: "menu.pdf", attachment: "a", for: "one")
    #expect(saved.name == "menu 2.pdf")
    #expect(
      try String(contentsOf: root.appendingPathComponent("secret.txt"), encoding: .utf8)
        == "secret")
  }

  @Test("Cleaning up deletes old copies nobody changed, and nothing else")
  func cleansUp() throws {
    let day = OutgoingFiles.savedLifetime
    let now = Date()
    let path = try original()
    func save(_ name: String, at date: Date) throws {
      _ = try files.save(path, named: name, attachment: name, for: "one", now: date)
    }
    try save("old.pdf", at: now - day - 1)
    try save("new.pdf", at: now)
    try save("edited.pdf", at: now - day - 1)
    try save("asked again.pdf", at: now - day - 1)
    try save("asked again.pdf", at: now)
    try write("mine.txt")
    let handle = try FileHandle(forWritingTo: folder.appendingPathComponent("edited.pdf"))
    try handle.write(contentsOf: Data("HELLO".utf8))
    try handle.close()

    #expect(try files.discardSaved(before: now - day) == 1)
    #expect(!isThere("old.pdf"))
    #expect(try files.discardSaved(before: .distantFuture) == 2)
    #expect(!isThere("new.pdf") && !isThere("asked again.pdf"))
    #expect(isThere("edited.pdf") && isThere("mine.txt"))
    try FileManager.default.removeItem(at: folder)
    #expect(try files.discardSaved(before: .distantFuture) == 0)
  }

  @Test("An attachment over the limit or empty is refused and leaves nothing behind")
  func refusesToSave() throws {
    let large = try original()
    #expect(truncate(large, off_t(OutgoingFiles.byteLimit + 1)) == 0)
    #expect(throws: OutgoingFiles.Refusal.tooLarge) {
      try files.save(large, named: "a.mov", attachment: "a", for: "one")
    }
    #expect(throws: OutgoingFiles.Refusal.empty) {
      try files.save(try original(""), named: "a.mov", attachment: "a", for: "one")
    }
    #expect(!isThere("a.mov"))
  }
}
