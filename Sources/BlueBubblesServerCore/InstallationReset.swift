//  InstallationReset
//  Erases this server's configuration, so its next launch is a first launch.
//
//  Two stores hold it: the support directory (`app.db` with every setting, device, webhook,
//  token and alert; the search index; uploads; contact pictures; converted attachments; the
//  programs this app downloaded) and the Keychain items under this installation's service
//  (the secret settings and the TLS pair). Both go. The log is kept, at its own path, because
//  a reset is often what somebody tries just before asking for help, and the log is what the
//  help needs. `chat.db`, the Messages data and an Electron install's own folder are not this
//  server's and are never touched.
//
//  Secrets first: a Keychain that refuses (locked, or a prompt declined) fails the reset
//  before anything is deleted, rather than leaving a database with no password beside it.
//
//  The directory is checked before it is removed. `BB_SUPPORT_DIRECTORY` can point anywhere,
//  so a path that is the home folder or holds no `app.db` is refused rather than emptied: a
//  reset is one mistyped variable away from deleting a folder this server never owned.

import BBCore
import BBSettings
import Foundation
import Logging

package struct InstallationReset: Sendable {

  /// The support directory to remove.
  package let directory: URL
  /// Deletes every Keychain item the installation stored.
  package let eraseSecrets: @Sendable () throws -> Void

  package init(directory: URL, eraseSecrets: @escaping @Sendable () throws -> Void) {
    self.directory = directory
    self.eraseSecrets = eraseSecrets
  }

  /// This installation: the support directory and the Keychain service the composition
  /// stores secrets under, both following `BB_SUPPORT_DIRECTORY`.
  package static var live: InstallationReset {
    InstallationReset(
      directory: ApplicationSupport.directory,
      eraseSecrets: {
        #if canImport(Security)
          try KeychainSecretStore(service: ApplicationSupport.keychainService).deleteAll()
        #endif
      })
  }

  package func run() throws {
    try refuseUnlessOwned()
    try eraseSecrets()
    try FileManager.default.removeItem(at: directory)
    // The log outlives the reset by design, so it is where a support thread learns one
    // happened. No path: the support directory is under the home folder.
    Logger(label: "bluebubbles.app").notice(
      "Reset this installation: erased its Keychain items and its support directory")
  }

  /// A directory that does not look like this server's.
  package struct NotThisServersDirectory: BBError {
    package var code: String { "app.reset_refused" }
    package var domain: Subsystem { .app }
    package var title: String { "Reset refused" }
    package var body: String {
      "The data folder does not look like this server's, so nothing was erased."
    }
  }

  private func refuseUnlessOwned() throws {
    let home = URL(fileURLWithPath: ApplicationSupport.realHomeDirectory, isDirectory: true)
    guard Self.owns(directory, home: home) else {
      throw NotThisServersDirectory()
    }
  }

  /// Whether `directory` looks like a support directory this server made: not the root, not
  /// `home`, and holding an `app.db`. The home folder is a parameter so this decision is
  /// tested against a stand-in, never the real one.
  package static func owns(_ directory: URL, home: URL) -> Bool {
    let path = directory.standardizedFileURL.path
    guard path != "/", path != home.standardizedFileURL.path else { return false }
    return FileManager.default.fileExists(
      atPath: directory.appendingPathComponent("app.db").path)
  }
}
