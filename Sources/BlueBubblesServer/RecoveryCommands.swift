//  RecoveryCommands
//  `clear-blocklist` and `check-keychain`: the two jobs that must work when the server does not.
//
//  Neither builds a server. `clear-blocklist` is what an administrator locked out by a bad
//  rule types, and a recovery path that shared every failure mode of the thing it recovers
//  would be no way back in. `check-keychain` answers a question about the BINARY (which
//  Keychain its signature lets it open), not about any server, so a running server must not
//  stop it being asked: neither takes the instance lock.

import ArgumentParser
import BBAuth
import BBCore
import BBSettings
import BlueBubblesServerCore
import Foundation

extension BlueBubblesServerCommand {

  struct ClearBlocklist: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Clear the access-control blocklist, then exit. The recovery path for a lockout.",
      discussion: """
        Restart the server afterwards if one is running: it holds the list in memory and \
        writes its own copy back.
        """)

    @OptionGroup var storage: StorageOptions

    /// Opens just enough to clear the blocklist.
    ///
    /// Goes straight at the table. Building an `AccessControlService` here would clear the
    /// blocklist of a brand new in-memory instance and report success, making the one
    /// recovery path someone reaches for during a lockout a placebo.
    func run() async throws {
      // Whether a server is running, established BEFORE the rows go, because it changes what
      // this command actually achieves and the difference is invisible otherwise.
      //
      // `AccessControlService` keeps the blocked set IN MEMORY and writes the whole set back
      // on its next change, so clearing the table under a live server buys nothing: the rows
      // come back and the client stays locked out. This command deliberately skips the
      // instance lock so it can run beside a server, which is what made the outcome silent.
      // Taking the lock is the cheapest honest test for a running one, and it is released
      // immediately either way.
      var runningPID: pid_t?
      var serverIsRunning = false
      do {
        _ = try SingleInstanceLock.acquire()
        SingleInstanceLock.release()
      } catch let running as SingleInstanceLock.AlreadyRunning {
        serverIsRunning = true
        runningPID = running.existingPID
      } catch {
        // The lock could not be taken for some other reason (a permissions problem on its
        // directory, say). Not fatal: this is a recovery command, and refusing to clear the
        // blocklist because the lock file is odd would take away the one way back in.
      }

      // The recovery storage: no log sink and no Keychain, so it can run beside a live
      // server; see `ServerComposition.prepareRecoveryStorage`. The audit log is told, when
      // it is on: a recovery path that also bypasses the record would be the one way to lift
      // a block with no trace.
      let (database, settings) = try await ServerComposition.prepareRecoveryStorage(
        options: storage.composition)
      let audit = await CommandLineAudit.begin(database: database, settings: settings)
      let cleared = try await AuditContext.with(CommandLineAudit.context) {
        let cleared = try await AccessControlStore.clearBlocklist(database: database)
        audit.blocklistCleared(count: cleared)
        return cleared
      }
      await audit.finish()
      print("Access-control blocklist cleared (\(cleared.counted("entry", "entries"))).")

      if serverIsRunning {
        let pid = runningPID.map { " (pid \($0))" } ?? ""
        print("")
        print("A server is running\(pid), and it holds the blocklist in memory.")
        print("RESTART IT for this to take effect: the running copy will otherwise write")
        print("its own copy of the list back and the client stays blocked.")
      }
    }
  }

  /// Takes no options: it opens no storage, so neither a config file nor an override could
  /// change its answer.
  struct CheckKeychain: ParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Report which Keychain this build can reach, then exit.",
      discussion: """
        Exits non-zero for the legacy one. Packaging/sign-app.sh runs it to prove a signed \
        build carries its entitlement.
        """)

    /// Reports which Keychain this binary can actually open, and fails if it is the legacy one.
    ///
    /// **It performs a real write, and that is the entire point.** `usingDataProtection` is
    /// resolved LAZILY: `KeychainSecretStore` only learns the entitlement is missing when a
    /// call returns `errSecMissingEntitlement`, so before any Keychain work has happened the
    /// property answers `true`. A check that merely read it would pass on precisely the
    /// builds it exists to catch. So this stores a probe, reads it back, deletes it, and only
    /// then asks.
    ///
    /// The probe is its own account under the real service name, so it exercises the same
    /// code path as every secret without going anywhere near one. Deleted whatever the
    /// outcome.
    ///
    /// Exit status is the interface: `Packaging/sign-app.sh` runs the nested CLI after
    /// signing and fails the build on a non-zero answer. The entitlement is a PACKAGING fact:
    /// a signature and an embedded profile, neither of which exists at `swift test` time, so
    /// this is the only place the assertion can honestly live.
    func run() throws {
      let probeKey = "diagnostics.keychain_probe"
      let store = KeychainSecretStore(service: ApplicationSupport.keychainService)
      defer { try? store.delete(probeKey) }

      let expected = UUID().uuidString
      try store.set(probeKey, value: expected)
      guard try store.get(probeKey) == expected else {
        throw KeychainCheckFailure.probeDidNotRoundTrip
      }

      guard KeychainSecretStore.usingDataProtection else {
        // Printed to stderr and thrown, so a build script sees it on both channels.
        FileHandle.standardError.write(
          Data(
            """
            The data protection Keychain is NOT in use. This build fell back to the legacy \
            Keychain, which means `keychain-access-groups` was not authorized, usually an \
            embedded provisioning profile that is missing, expired, or issued for a different \
            App ID than the one this bundle claims.

            """.utf8))
        throw KeychainCheckFailure.usingLegacyKeychain
      }

      print("Keychain: data protection (keychain-access-groups is authorized)")
    }
  }
}

/// Why `check-keychain` failed. Separate from `SettingsError` because this is a property of
/// the BUILD, not of a settings operation: the message a person needs is about signing.
enum KeychainCheckFailure: BBError, CustomStringConvertible {
  case usingLegacyKeychain
  case probeDidNotRoundTrip

  var code: String {
    switch self {
    case .usingLegacyKeychain: "keychain.legacy_only"
    case .probeDidNotRoundTrip: "keychain.probe_mismatch"
    }
  }
  var domain: Subsystem { .settings }
  var title: String { "This build cannot use the data protection Keychain" }
  /// ArgumentParser prints this, so it is the sentence.
  var description: String { body }

  var body: String {
    switch self {
    case .usingLegacyKeychain:
      "the data protection Keychain is not available to this build"
    case .probeDidNotRoundTrip:
      "the Keychain accepted a write and returned something else"
    }
  }
}
