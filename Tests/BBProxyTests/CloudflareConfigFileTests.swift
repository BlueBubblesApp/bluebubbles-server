//  CloudflareConfigFileTests
//  The empty configuration file cloudflared is pointed at instead of the person's own.

import Foundation
import Testing

@testable import BBProxy

@Suite("Cloudflare configuration file")
struct CloudflareConfigFileTests {

  @Test("It is written into a folder it creates, configures nothing, and is rewritten each time")
  func writesAndRewrites() throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudflareConfigFileTests-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }  // Cleanup only.
    let directory = root.appendingPathComponent("cloudflared")

    let path = try CloudflareConfigFile.write(in: directory)
    #expect(path == directory.appendingPathComponent("config.yml").path)
    let contents = try String(contentsOfFile: path, encoding: .utf8)
    // Every line a comment: cloudflared reads it, and must find nothing to act on.
    #expect(
      contents.split(separator: "\n").allSatisfy {
        $0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
      })

    try "tunnel: someone-elses".write(toFile: path, atomically: true, encoding: .utf8)
    _ = try CloudflareConfigFile.write(in: directory)
    #expect(try String(contentsOfFile: path, encoding: .utf8) == CloudflareConfigFile.contents)
  }

  @Test("A folder that cannot be made is an error, not a quiet fallback")
  func unwritableFolderThrows() throws {
    let blocker = FileManager.default.temporaryDirectory
      .appendingPathComponent("CloudflareConfigFileTests-\(UUID().uuidString)")
    try Data().write(to: blocker)
    defer { try? FileManager.default.removeItem(at: blocker) }  // Cleanup only.
    #expect(throws: (any Error).self) {
      _ = try CloudflareConfigFile.write(in: blocker.appendingPathComponent("cloudflared"))
    }
  }
}
