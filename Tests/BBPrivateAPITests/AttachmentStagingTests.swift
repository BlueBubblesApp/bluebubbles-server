//  AttachmentStagingTests
//  The rules for copying an attachment into Messages' container before a send.
//
//  Scope, stated up front because the important half is not here. WHY staging exists (
//  Messages' sandbox refuses to read a file outside its own container, so a path the server
//  can open is one the send cannot) is observable only with a dylib injected into a running
//  Messages, and is recorded in `AttachmentStaging`'s own documentation rather than proven
//  by any test. What this file covers is everything downstream of that decision, all of which
//  can fail on its own: the filename survives the copy because it becomes the attachment's
//  name in the conversation, only the directory is made unique so two files called photo.jpg
//  do not collide, the original is left in place because a client may still be reading it, a
//  path already inside the container is passed through rather than copied twice, a missing
//  file is refused instead of staged empty, and the age sweep removes old copies without
//  taking live ones with it.
//
//  Every case stages into a temporary directory of its own, removed when the case ends. Only
//  where the SERVER stages is asked of Messages' container, and nothing is written there: a
//  test that wrote into another app's container left real files behind on every run.
//
//  → `docs/agents/private-api.md`

import Foundation
import Testing

@testable import BBPrivateAPI
@testable import BBPrivateAPIContract

@Suite("Attachment staging")
struct AttachmentStagingTests {

  @Test("the server stages into Messages' container, and passes the container through")
  func serverStagesIntoTheContainer() {
    let container = SocketLocation.messagesContainer
    #expect(AttachmentStaging.messages.root.hasPrefix(container + "/"))
    #expect(AttachmentStaging.messages.readable == container)
  }

  @Test("copies the file into the staging directory, keeping its name")
  func stagesIntoTheDirectory() throws {
    let scratch = try Scratch()
    let source = try scratch.makeFile("photo.jpg", bytes: "bytes")
    let staged = try scratch.staging.stage(source)

    #expect(staged.hasPrefix(scratch.staging.root + "/"))
    // The filename becomes the attachment's name in the conversation, so only the
    // directory may be made unique.
    #expect(URL(fileURLWithPath: staged).lastPathComponent == "photo.jpg")
    #expect(try String(contentsOfFile: staged, encoding: .utf8) == "bytes")
    // The original is left alone; a client may still be using it.
    #expect(FileManager.default.fileExists(atPath: source))
  }

  @Test("bytes that were never a file are written under their name")
  func stagesData() throws {
    // An app balloon's preview image arrives base64 in a request, so there is no source
    // file to copy: the bytes go straight to where the helper can read them.
    let scratch = try Scratch()
    let staged = try scratch.staging.stage(
      data: Data([0xFF, 0xD8, 0xFF]), filename: "preview.jpeg")

    #expect(staged.hasPrefix(scratch.staging.root + "/"))
    #expect(URL(fileURLWithPath: staged).lastPathComponent == "preview.jpeg")
    #expect(FileManager.default.contents(atPath: staged) == Data([0xFF, 0xD8, 0xFF]))
  }

  @Test("two files of the same name do not collide")
  func distinctDirectories() throws {
    let scratch = try Scratch()
    let first = try scratch.staging.stage(try scratch.makeFile("photo.jpg", bytes: "one"))
    let second = try scratch.staging.stage(try scratch.makeFile("photo.jpg", bytes: "two"))
    #expect(first != second)
    #expect(try String(contentsOfFile: first, encoding: .utf8) == "one")
    #expect(try String(contentsOfFile: second, encoding: .utf8) == "two")
  }

  @Test("a file already where Messages can read it is returned untouched")
  func passesThroughReadablePaths() throws {
    let scratch = try Scratch()
    let inside = scratch.staging.root + "/staging-test.txt"
    try FileManager.default.createDirectory(
      atPath: scratch.staging.root, withIntermediateDirectories: true)
    try "already here".write(toFile: inside, atomically: true, encoding: .utf8)

    #expect(try scratch.staging.stage(inside) == inside)
  }

  @Test("a traversal path or symlink escaping readable is staged instead of passed through")
  func doesNotPassThroughEscapingPaths() throws {
    let scratch = try Scratch()
    try FileManager.default.createDirectory(
      atPath: scratch.staging.root, withIntermediateDirectories: true)
    let outside = try scratch.makeFile("secret.txt", bytes: "outside")

    // A `..` path that starts with `readable + "/"` must not pass through untouched.
    let relativeEscape =
      scratch.staging.root + "/../Sources/"
      + URL(fileURLWithPath: outside).deletingLastPathComponent().lastPathComponent + "/secret.txt"
    let stagedFromTraversal = try scratch.staging.stage(relativeEscape)
    #expect(stagedFromTraversal != relativeEscape)
    #expect(stagedFromTraversal.hasPrefix(scratch.staging.root + "/"))
    #expect(!stagedFromTraversal.contains(".."))

    // A symlink inside `readable` pointing outside `readable` must not pass through untouched.
    let symlink = scratch.staging.root + "/link.txt"
    try FileManager.default.createSymbolicLink(atPath: symlink, withDestinationPath: outside)
    let stagedFromLink = try scratch.staging.stage(symlink)
    #expect(stagedFromLink != symlink)
    #expect(stagedFromLink.hasPrefix(scratch.staging.root + "/"))
  }

  @Test("stage(data:filename:) refuses path traversal and separator filenames")
  func refusesTraversalFilenamesInStageData() throws {
    let scratch = try Scratch()
    for badName in ["", ".", "..", "../escape.jpg", "sub/file.jpg", "a\\b.jpg", "bad\0name.jpg"] {
      #expect(throws: AttachmentStagingError.self) {
        _ = try scratch.staging.stage(data: Data([1, 2, 3]), filename: badName)
      }
    }
    let escaped = scratch.root.appendingPathComponent("escape.jpg").path
    #expect(!FileManager.default.fileExists(atPath: escaped))
  }

  @Test("only attachment parts are staged")
  func stagesPartsSelectively() throws {
    let scratch = try Scratch()
    let source = try scratch.makeFile("photo.jpg", bytes: "bytes")
    let parts = [
      MessagePart(text: "look at this"),
      MessagePart(attachmentPath: source),
      MessagePart(text: "@you", mention: "you"),
    ]
    let staged = try scratch.staging.stage(parts: parts)

    #expect(staged.count == 3)
    #expect(staged[0].text == "look at this")
    #expect(staged[0].attachmentPath == nil)
    #expect(staged[1].attachmentPath?.hasPrefix(scratch.staging.root + "/") == true)
    // Order and mentions decide where each part lands in the sent message.
    #expect(staged[2].mention == "you")
  }

  @Test("a missing file is refused rather than staged empty")
  func refusesMissingFile() throws {
    let scratch = try Scratch()
    #expect(throws: AttachmentStagingError.missing) {
      _ = try scratch.staging.stage("/nonexistent/nope.jpg")
    }
  }

  @Test("the sweep removes aged copies and leaves fresh ones")
  func sweepsByAge() throws {
    let scratch = try Scratch()
    let fresh = try scratch.staging.stage(try scratch.makeFile("fresh.jpg", bytes: "new"))
    let stale = try scratch.staging.stage(try scratch.makeFile("stale.jpg", bytes: "old"))
    let staleDirectory = URL(fileURLWithPath: stale).deletingLastPathComponent().path
    try FileManager.default.setAttributes(
      [.creationDate: Date().addingTimeInterval(-AttachmentStaging.maximumAge - 60)],
      ofItemAtPath: staleDirectory
    )

    scratch.staging.sweep()

    #expect(!FileManager.default.fileExists(atPath: stale))
    #expect(FileManager.default.fileExists(atPath: fresh))
  }

  /// The server's directory is inside Messages' own container, so the sweep touches only the
  /// UUID-named directories `stage` makes, however old anything else there is.
  @Test("the sweep leaves an entry it did not stage, whatever its age")
  func sweepSparesForeignEntries() throws {
    let scratch = try Scratch()
    try FileManager.default.createDirectory(
      atPath: scratch.staging.root, withIntermediateDirectories: true)
    let foreign = scratch.staging.root + "/not-staged-" + UUID().uuidString
    try "someone else's".write(toFile: foreign, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.creationDate: Date().addingTimeInterval(-AttachmentStaging.maximumAge * 100)],
      ofItemAtPath: foreign
    )

    scratch.staging.sweep()

    #expect(FileManager.default.fileExists(atPath: foreign))
    #expect(AttachmentStaging.owns(UUID().uuidString))
    #expect(!AttachmentStaging.owns("not-staged"))
  }
}

/// A staging directory and a folder of source files under one temporary root, removed when the
/// case that made it ends.
private final class Scratch {
  let root: URL
  let staging: AttachmentStaging

  init() throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("AttachmentStagingTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    staging = AttachmentStaging(directory: root.appendingPathComponent("Outgoing"))
  }

  deinit { try? FileManager.default.removeItem(at: root) }  // Cleanup only.

  func makeFile(_ name: String, bytes: String) throws -> String {
    let directory = root.appendingPathComponent("Sources/\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent(name).path
    try bytes.write(toFile: path, atomically: true, encoding: .utf8)
    return path
  }
}
