//  InstallationResetTests
//  A reset erases the secrets, then the support directory, and refuses a directory that is not
//  this server's.
//
//  Every directory here is a temporary one this suite made, and the secret eraser is
//  recorded: nothing touches the real Keychain, the real support directory or the home
//  folder, even if the guard under test were broken. The home-folder rule is tested through
//  `owns(_:home:)` with a stand-in home, never by handing a reset the real one.

import BBCore
import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("Installation reset")
struct InstallationResetTests {

  private struct Locked: Error {}

  private final class Erasures: @unchecked Sendable {
    let lock = NSLock()
    var count = 0
    var refusal: (any Error)?
    func erase() throws {
      lock.lock()
      defer { lock.unlock() }
      if let refusal { throw refusal }
      count += 1
    }
  }

  private func temporaryDirectory(holdingDatabase: Bool) throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("reset-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(
      at: url.appendingPathComponent("uploads"), withIntermediateDirectories: true)
    if holdingDatabase {
      try Data("db".utf8).write(to: url.appendingPathComponent("app.db"))
    }
    return url
  }

  @Test("The secrets are erased and the directory is removed")
  func erasesBoth() throws {
    let directory = try temporaryDirectory(holdingDatabase: true)
    let erasures = Erasures()
    try InstallationReset(directory: directory, eraseSecrets: erasures.erase).run()
    #expect(erasures.count == 1)
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test("A Keychain that refuses fails the reset before anything is deleted")
  func secretsFirst() throws {
    let directory = try temporaryDirectory(holdingDatabase: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let erasures = Erasures()
    erasures.refusal = Locked()
    #expect(throws: Locked.self) {
      try InstallationReset(directory: directory, eraseSecrets: erasures.erase).run()
    }
    #expect(
      FileManager.default.fileExists(atPath: directory.appendingPathComponent("app.db").path))
  }

  @Test("A directory with no app.db is not this server's, and nothing is erased")
  func refusesAForeignDirectory() throws {
    let directory = try temporaryDirectory(holdingDatabase: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let erasures = Erasures()
    #expect(throws: InstallationReset.NotThisServersDirectory.self) {
      try InstallationReset(directory: directory, eraseSecrets: erasures.erase).run()
    }
    #expect(erasures.count == 0)
    #expect(FileManager.default.fileExists(atPath: directory.path))
  }

  @Test("The home folder and the root are never this server's, even holding an app.db")
  func homeAndRoot() throws {
    let standIn = try temporaryDirectory(holdingDatabase: true)
    defer { try? FileManager.default.removeItem(at: standIn) }
    #expect(!InstallationReset.owns(standIn, home: standIn))
    #expect(!InstallationReset.owns(URL(fileURLWithPath: "/"), home: standIn))
    let support = standIn.appendingPathComponent("uploads/..", isDirectory: true)
    #expect(!InstallationReset.owns(support, home: standIn), "the same folder, spelled longer")
  }

  @Test("A support directory holding app.db, under the home folder, is this server's")
  func owned() throws {
    let home = try temporaryDirectory(holdingDatabase: false)
    defer { try? FileManager.default.removeItem(at: home) }
    let support = home.appendingPathComponent("support", isDirectory: true)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    try Data("db".utf8).write(to: support.appendingPathComponent("app.db"))
    #expect(InstallationReset.owns(support, home: home))
  }
}
