//  BlueBubblesServer
//  The entry point. Parses arguments, builds the server, and hands control to the registry.
//
//  Deliberately thin: everything it knows is in ServerComposition, and everything the
//  composition knows is declared by the services themselves.
//
//  **One subcommand per job, and `serve` is the default.** Each one-shot job (`migrate`,
//  `export`, `import`, `clear-blocklist`, `check-keychain`, `remove-legacy-credentials`,
//  and `mcp token create`, `list` and `revoke`) is a
//  subcommand that declares only the options it reads, so ArgumentParser refuses the rest:
//  one command line is one job, and a modifier such as `--dry-run` cannot reach a job it does
//  not belong to, where it would be dropped without a word. A command line naming no
//  subcommand is `serve`, so `bluebubbles-server --set key=value` starts the server.
//
//  See `docs/agents/architecture.md`.

import ArgumentParser
import BBCore
import BBSettings
import BlueBubblesServerCore
import Foundation
import Logging

@main
struct BlueBubblesServerCommand: AsyncParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "bluebubbles-server",
    abstract: "Serves iMessage to BlueBubbles clients over HTTP and Socket.IO.",
    discussion: """
      With no subcommand, runs the server (`serve`). Every other subcommand does one job \
      and exits.
      """,
    subcommands: [
      Serve.self, Migrate.self, RemoveLegacyCredentials.self, Export.self, Import.self,
      ClearBlocklist.self, CheckKeychain.self, MCP.self,
    ],
    defaultSubcommand: Serve.self
  )
}

/// Where a command's storage comes from: the config file and the `--set` overrides layered
/// over the store. Every subcommand that opens storage takes these, and only those.
struct StorageOptions: ParsableArguments {

  @Option(
    help: ArgumentHelp("Path to a config file. Defaults to ~/bluebubbles.yml.", valueName: "path"))
  var config: String?

  @Option(
    help: ArgumentHelp("Override a setting, as key=value. Repeatable.", valueName: "key=value"))
  var set: [String] = []

  /// A `--set` that names nothing is refused here, before anything starts, rather than
  /// skipped: `--set disabled_services` (the `=` forgotten) is the documented rescue for a
  /// server that has switched off its own API, and it did nothing at all.
  ///
  /// So is one that names a key this server does not have (`SettingsCatalog`): a misspelt
  /// `--set sockt_port=1` would otherwise start the server on the default port and say
  /// nothing. The keys are named, which is safe, and the values never are, which may be
  /// credentials.
  func validate() throws {
    let malformed = ServerComposition.Options.malformedOverrides(set)
    guard malformed.isEmpty else {
      throw ValidationError(
        "--set takes key=value, and \(malformed.count.counted("argument")) given to it did not")
    }
    let unknown = SettingsCatalog.unknownKeys(
      in: ServerComposition.Options.parseOverrides(set))
    guard unknown.isEmpty else {
      throw ValidationError(
        "--set names \(unknown.count == 1 ? "a setting" : "settings") this server does not "
          + "have: \(unknown.joined(separator: ", "))")
    }
  }

  /// What the composition is built from. Nothing is opened by building it.
  var composition: ServerComposition.Options {
    ServerComposition.Options(
      // Whichever way it was started: this binary links no AppKit and has no window to be
      // without.
      headless: true,
      configPath: config,
      overrides: ServerComposition.Options.parseOverrides(set)
    )
  }
}

extension BlueBubblesServerCommand {

  /// Runs the server until it is signaled. The default subcommand.
  struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Run the server until it is stopped. The default when no subcommand is named.")

    /// Accepted and ignored: this binary has no UI to run without. It is the app's flag, and
    /// a command line written for the app (`--headless --set key=value`) starts this one too.
    @Flag(help: "Has no effect: this binary never has a UI. Accepted for the app's command line.")
    var headless = false

    @OptionGroup var storage: StorageOptions

    /// Declared so the command line documents them and ArgumentParser accepts them; the
    /// service reads them back from the launch arguments, so the app, which hand-parses its
    /// own, honors the same flags. See `HelperOverride`, `UpdateFeed` and `LicenseIssuer`.
    @Option(
      name: .customLong(String(HelperOverride.messagesFlag.dropFirst(2))),
      help: ArgumentHelp(
        "Debug builds only: the Messages helper dylib to inject, an arm64e build on Apple "
          + "Silicon. A release build injects the copy in its own bundle.",
        valueName: "path"))
    var privateAPIHelper: String?

    @Option(
      name: .customLong(String(HelperOverride.faceTimeFlag.dropFirst(2))),
      help: ArgumentHelp(
        "Debug builds only: the FaceTime helper dylib to inject.", valueName: "path"))
    var faceTimeHelper: String?

    @Option(
      name: .customLong(String(UpdateFeed.flag.dropFirst(2))),
      help: ArgumentHelp(
        "Debug builds only: the appcast to check for updates. A release build reads the one in "
          + "its own bundle.",
        valueName: "url"))
    var updateFeedURL: String?

    @Option(
      name: .customLong(String(LicenseIssuer.flag.dropFirst(2))),
      help: ArgumentHelp(
        "Debug builds only: the license issuer to exchange a key with. A release build uses "
          + "the one compiled in.",
        valueName: "url"))
    var licenseEndpoint: String?

    /// A release build refuses the flags rather than starting without them: a person who
    /// passed one believes it applied. See `DebugLaunchFlags`.
    func validate() throws {
      guard !DebugLaunchFlags.isHonored else { return }
      let given = [
        (HelperOverride.messagesFlag, privateAPIHelper),
        (HelperOverride.faceTimeFlag, faceTimeHelper),
        (UpdateFeed.flag, updateFeedURL), (LicenseIssuer.flag, licenseEndpoint),
      ].compactMap { flag, value in value.map { _ in flag } }
      guard !given.isEmpty else { return }
      throw ValidationError(
        "\(given.joined(separator: " and ")) \(given.count == 1 ? "is" : "are") accepted by a "
          + "debug build only: a release build "
          + "injects the helpers in its own bundle, reads the update feed from its bundle and "
          + "uses the license issuer compiled into it")
    }

    func run() async throws {
      let options = storage.composition

      // Said before anything starts, so it is the first thing in the terminal and is there
      // whether or not the start succeeds. To standard error: it is not the server's output.
      if let warning = MCPCommandLine.exposureWarning(forOverrides: options.overrides) {
        FileHandle.standardError.write(Data((warning + "\n").utf8))
      }

      // Before ANYTHING is built. Two instances corrupt each other rather than failing
      // cleanly; see SingleInstanceLock.
      try SingleInstanceLock.acquire()

      // Storage first, so the refusal below can read recorded state without building a
      // server. `build(storage:)` takes the same instance rather than opening a second one;
      // see `ServerComposition.Storage`.
      let storage = try await ServerComposition.prepareStorage(options: options)

      // Refuses rather than starting on defaults when an install nobody has adopted is on
      // disk: `build` throws `MigrationStatus.refusal` before it constructs anything, and
      // ArgumentParser prints its sentence, which names `migrate`. No second check here.
      let server = try await ServerComposition.build(storage: storage, options: options)

      try await server.start()

      // Held open until signaled. The registry owns everything from here.
      await BlueBubblesServerCommand.waitForTermination(server: server)
    }
  }

  /// Takes the instance lock and opens storage, for a one-shot job that changes this server.
  ///
  /// The lock is taken by every job that opens the full storage: two migrations racing over
  /// one `config.db` and one Keychain is the worst outcome available here. `clear-blocklist`
  /// deliberately skips it; see `ClearBlocklist`.
  static func lockedStorage(_ options: StorageOptions) async throws -> ServerComposition.Storage {
    try SingleInstanceLock.acquire()
    return try await ServerComposition.prepareStorage(options: options.composition)
  }

  /// Runs a command that changes this server as the operator at the command line, recording
  /// what it changes when the audit log is on. See `CommandLineAudit`.
  static func audited(
    _ storage: ServerComposition.Storage, _ command: @escaping () async throws -> Void
  ) async throws {
    let audit = await CommandLineAudit.begin(
      database: storage.appDatabase, settings: storage.settings)
    do {
      try await AuditContext.with(CommandLineAudit.context) { try await command() }
    } catch {
      // Recorded either way: a command that changed half of what it meant to and then failed
      // has still changed it.
      await audit.finish()
      throw error
    }
    await audit.finish()
  }

  /// Runs until SIGINT or SIGTERM, then shuts down in reverse dependency order, for at most
  /// `RunningServer.shutdownDeadline`.
  ///
  /// Handled explicitly rather than left to the default disposition: the default kills the
  /// process immediately, which means tunnels are never told to close and the remote side
  /// holds a dead session open until it times out.
  ///
  /// Bounded, with the app's deadline: a stop that hangs is abandoned rather than waited
  /// for, because otherwise the way out is `kill -9`, which loses the daemon sweep below.
  /// An operator who signals again (a second Ctrl-C, not the SIGTERM that follows a SIGINT
  /// from a supervisor; see `StopRequests`) stops the wait at once.
  static func waitForTermination(server: RunningServer) async {
    let requests = StopRequests()
    _ = await requests.first()
    let logger = Logger(label: "bluebubbles")
    let outcome = await abandoning(
      after: RunningServer.shutdownDeadline,
      interruptible: { interrupt in requests.onInsistence(interrupt) },
      operation: { await server.stop() }
    )
    switch outcome {
    case .finished:
      break
    case .deadlinePassed:
      logger.warning(
        "The server did not stop within \(RunningServer.shutdownDeadline.seconds)s; exiting anyway"
      )
    case .interrupted:
      logger.warning("Stop signaled again; exiting without waiting for the shutdown")
    }
    // Whatever the stop did not reach, it left a tunnel daemon running; this ends it, so it
    // does not outlive the process parented to launchd.
    server.terminateAbandonedDaemons()
    withExtendedLifetime(requests) {}
  }
}
