//  bb-appcast
//  The release pipeline's appcast tool.
//
//  Three jobs, each a step in `swift-release.yml`: sign an artifact, add a release to the
//  feed, and verify a feed before it is published. It exists as a real executable rather than
//  a block of shell in the workflow because every one of these fails silently: a wrong
//  signature or a malformed feed produces a release that looks fine and that no shipped
//  install will ever accept.
//
//  It deliberately does NOT talk to the network or to GitHub. It reads files and writes
//  files, so it can be run by hand against a local artifact when a release goes wrong. What
//  each command decides is `AppcastRelease`'s, in BBUpdates, where it is tested; this file
//  parses arguments and moves bytes.
//
//  NOT named main.swift: a file with that name is compiled as top-level code, which cannot
//  coexist with `@main`. `swift build` tolerates it; the Xcode build system used for the
//  universal release build does not, so the failure only appears at packaging time.

import ArgumentParser
import BBCore
import BBUpdates
import Crypto
import Foundation

@main
struct BBAppcast: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "bb-appcast",
    abstract: "Sign release artifacts and maintain the Sparkle appcast.",
    subcommands: [Sign.self, Add.self, Verify.self, PublicKey.self]
  )
}

/// Reads the signing key from the environment rather than an argument.
///
/// An argument would put the private key in the process table and in CI logs whenever a
/// command is echoed. Losing this key means shipped installs can never auto-update again,
/// so it is worth the small inconvenience.
private func loadPrivateKey() throws -> Curve25519.Signing.PrivateKey {
  guard let encoded = ProcessInfo.processInfo.environment["SPARKLE_EDDSA_PRIVATE_KEY"],
    !encoded.isEmpty
  else {
    throw ValidationError(
      "SPARKLE_EDDSA_PRIVATE_KEY is not set. It is read from the environment rather "
        + "than passed as an argument so it does not appear in the process table or in "
        + "CI logs."
    )
  }
  return try AppcastSigning.privateKey(fromBase64: encoded)
}

struct Sign: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Print the base64 Ed25519 signature for a file."
  )

  @Argument(help: "Path to the artifact, usually the DMG.")
  var path: String

  func run() throws {
    let key = try loadPrivateKey()
    let signature = try AppcastSigning.signature(forFileAt: path, privateKey: key)

    // Verified before it is printed: a key loaded from the wrong secret signs without
    // failing, and this is the last cheap place to notice.
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
      AppcastSigning.isValid(signature: signature, for: data, publicKey: key.publicKey)
    else {
      throw ValidationError("The signature did not verify against its own key.")
    }
    print(signature)
  }
}

struct Add: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Add a release to the appcast, signing the artifact."
  )

  @Option(help: "Existing appcast to extend. A new one is created if absent.")
  var appcast: String = "appcast.xml"

  @Option(help: "Marketing version, e.g. 1.2.3.")
  var shortVersion: String

  /// Required, with no fallback. Sparkle compares `sparkle:version` against the installed
  /// bundle's `CFBundleVersion`, which `build-app.sh` stamps with the commit count, and an
  /// update whose version compares as older than what is installed is never offered.
  @Option(
    help: "The build's CFBundleVersion, which Sparkle compares. Read it from the built app.")
  var version: String

  @Option(help: "Path to the DMG.")
  var artifact: String

  @Option(help: "Public download URL for the DMG.")
  var url: String

  @Option(help: "Path to a file of HTML release notes.")
  var notes: String?
  @Option(help: "URL of the full version history, for Sparkle's Version History button.")
  var fullReleaseNotesLink: String?
  @Option(
    help: "Sparkle channel, e.g. beta. Omit for a release every install should take.")
  var channel: String?

  @Option(help: "Minimum macOS version.")
  var minimumSystemVersion: String = "14.0"

  func run() throws {
    let key = try loadPrivateKey()
    guard
      let artifactData = try? Data(
        contentsOf: URL(fileURLWithPath: artifact), options: .mappedIfSafe
      )
    else {
      throw ValidationError("Could not read \(artifact)")
    }

    let entry = try AppcastRelease.entry(
      for: AppcastRelease.Listing(
        shortVersion: shortVersion,
        version: version,
        downloadURL: url,
        // A notes path that was GIVEN and cannot be read is an error, not empty notes: the
        // release would go out with a blank "what changed" section.
        releaseNotesHTML: try notes.map { try String(contentsOfFile: $0, encoding: .utf8) },
        minimumSystemVersion: minimumSystemVersion,
        fullReleaseNotesLink: fullReleaseNotesLink,
        channel: channel
      ),
      artifact: artifactData,
      signedWith: key
    )
    let feed = AppcastRelease.adding(
      entry, to: try AppcastRelease.feed(extending: URL(fileURLWithPath: appcast)))
    try AppcastRelease.rendered(feed).write(toFile: appcast, atomically: true, encoding: .utf8)
    FileHandle.standardError.write(
      Data(
        "Wrote \(appcast) with \(feed.items.count) item(s); newest is \(shortVersion).\n".utf8
      ))
  }
}

struct Verify: ParsableCommand {
  static let configuration = CommandConfiguration(
    abstract: "Check that an appcast entry's signature matches an artifact."
  )

  @Option(help: "Appcast to check.")
  var appcast: String = "appcast.xml"

  /// Named, never taken to be the newest; see `AppcastRelease.verify`.
  @Option(help: "Marketing version of the entry to check, as passed to `add`.")
  var shortVersion: String

  @Option(help: "CFBundleVersion the entry must carry, as passed to `add`.")
  var version: String?

  @Option(help: "Artifact the entry should describe.")
  var artifact: String

  @Option(help: "Base64 public key, as embedded in the app's SUPublicEDKey.")
  var publicKey: String

  func run() throws {
    let entry = try AppcastRelease.verify(
      try AppcastParser.parse(try Data(contentsOf: URL(fileURLWithPath: appcast))),
      shortVersion: shortVersion,
      version: version,
      artifact: try Data(contentsOf: URL(fileURLWithPath: artifact), options: .mappedIfSafe),
      publicKey: try AppcastSigning.publicKey(fromBase64: publicKey)
    )
    print("\(entry.shortVersion) verifies (\(entry.lengthInBytes) bytes).")
  }
}

struct PublicKey: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "public-key",
    abstract: "Print the public key for SPARKLE_EDDSA_PRIVATE_KEY, for SUPublicEDKey."
  )

  func run() throws {
    print(AppcastSigning.publicKeyBase64(for: try loadPrivateKey()))
  }
}
