//  CommandOptionTests
//  The command line the headless server presents, and what it turns into.
//
//  Worth testing for one reason: every recovery instruction in the documentation is a
//  command on this binary. `clear-blocklist` is what an administrator locked out by the rate
//  limiter types, `--set` is how a headless install changes anything at all, and neither has
//  any other way in. A command that quietly stopped parsing would be found by the person who
//  needed it most, at the moment they needed it.
//
//  `ServerComposition.Options.parseOverrides`, which the app shares, gets the closest
//  attention because it fails SILENTLY: an entry it cannot read is skipped, so a mistyped
//  `--set` looks exactly like a setting that did not take effect.

import ArgumentParser
import BBExport
import BlueBubblesServerCore
import Testing

@testable import BlueBubblesServer

/// An argument list parsed the way the binary parses it, subcommand included.
enum Parsed {
  static func command(_ arguments: [String]) throws -> any ParsableCommand {
    try BlueBubblesServerCommand.parseAsRoot(arguments)
  }

  /// The refusal ArgumentParser would print for `arguments`, or nil when they parse.
  static func refusal(_ arguments: [String]) -> String? {
    do {
      _ = try command(arguments)
      return nil
    } catch {
      return BlueBubblesServerCommand.message(for: error)
    }
  }
}

@Suite("Command options")
struct CommandOptionTests {

  /// Parses a command line that names no subcommand, which is `serve`.
  private func parse(_ arguments: [String]) throws -> BlueBubblesServerCommand.Serve {
    let command = try Parsed.command(arguments)
    return try #require(command as? BlueBubblesServerCommand.Serve)
  }

  @Test("With no arguments the server runs, with no config file and no overrides")
  func defaults() throws {
    let command = try parse([])
    #expect(!command.headless)
    #expect(command.storage.config == nil)
    #expect(command.storage.set.isEmpty)
  }

  @Test("The documented development command line still starts the server")
  func developmentCommandLine() throws {
    let command = try parse([
      "--headless", "--set", "socket_port=1234", "--set", "password=dev-password",
    ])
    #expect(command.headless)
    #expect(command.storage.set == ["socket_port=1234", "password=dev-password"])
    #expect(try parse(["--config", "/tmp/bb.yml"]).storage.config == "/tmp/bb.yml")
  }

  @Test("An unknown flag is refused rather than ignored")
  func unknownFlagIsRefused() {
    #expect(throws: (any Error).self) { try parse(["--not-a-flag"]) }
  }

  @Test("--set is repeatable and reaches the parser in order")
  func setIsRepeatable() throws {
    let command = try parse(["--set", "socket_port=1234", "--set", "password=hunter2"])
    #expect(command.storage.set == ["socket_port=1234", "password=hunter2"])

    let overrides = ServerComposition.Options.parseOverrides(command.storage.set)
    #expect(overrides == ["socket_port": "1234", "password": "hunter2"])
  }

  @Test("A value containing = keeps everything after the first one")
  func valuesMayContainEquals() {
    // A password, a URL with a query string, a base64 credential: all of them contain `=`,
    // and splitting on every one would truncate the value at the first character that is
    // most likely to appear in exactly the settings that matter.
    let overrides = ServerComposition.Options.parseOverrides([
      "password=a=b=c",
      "server_address=https://x.test/?a=1&b=2",
    ])
    #expect(overrides["password"] == "a=b=c")
    #expect(overrides["server_address"] == "https://x.test/?a=1&b=2")
  }

  @Test("An entry with no = is skipped rather than becoming an empty setting")
  func malformedEntriesAreSkipped() {
    // Skipping is the existing behavior and the safe one: writing `socket_port` with an
    // empty value would be worse than ignoring it. What this pins is that it does not
    // instead write a key with an empty string.
    let overrides = ServerComposition.Options.parseOverrides(["socket_port", "", "="])
    #expect(overrides["socket_port"] == nil)
    // `=` alone splits into one empty part and is dropped for the same reason.
    #expect(overrides.isEmpty)
    // Dropped, never silently: these are what the CLI refuses and the app logs.
    #expect(
      ServerComposition.Options.malformedOverrides(["socket_port", "a=b", "=", "k="])
        == ["socket_port", "="])
  }

  @Test("A --set that is not key=value is refused, on every subcommand that takes one")
  func commandRefusesMalformedSet() {
    #expect(throws: (any Error).self) { try parse(["--set", "disabled_services"]) }
    #expect(Parsed.refusal(["clear-blocklist", "--set", "disabled_services"]) != nil)
    #expect(Parsed.refusal(["migrate", "--set", "disabled_services"]) != nil)
  }

  @Test("The command refuses a --set naming a setting this server does not have")
  func commandRefusesUnknownKey() throws {
    // A misspelt key that parses layers over the store and is read by nothing: the server
    // comes up on the default port with no word about why.
    #expect(throws: (any Error).self) { try parse(["--set", "sockt_port=1234"]) }
    #expect(Parsed.refusal(["export", "/tmp", "--set", "sockt_port=1234"]) != nil)
    // Where updates come from and where the license key goes are not settings, so a
    // `--set` naming either is refused like any other unknown key (`FixedEndpoints`).
    #expect(Parsed.refusal(["--set", "update_feed_url=file:///tmp/appcast.xml"]) != nil)
    #expect(Parsed.refusal(["--set", "license_endpoint=https://example.invalid"]) != nil)
    // The rescue for a server that switched off its own API is a known key, and so is a
    // service's own field and its prepared stamp.
    _ = try parse(["--set", "disabled_services="])
    _ = try parse(["--set", "app.bluebubbles.proxy.ngrok.region=eu"])
    _ = try parse(["--set", "app.bluebubbles.proxy.ngrok.__version=1"])
  }

  /// A debug build, which this suite is, takes the endpoint flags; a release build refuses
  /// them in `validate()`, held by `BundledHelperPathTests.theSwitchIsDebugOnly`.
  @Test("A debug build takes the update feed and license issuer as launch flags")
  func endpointFlagsParse() throws {
    let command = try parse([
      "--update-feed-url", "file:///tmp/appcast.xml",
      "--license-endpoint=http://127.0.0.1:8787",
    ])
    #expect(command.updateFeedURL == "file:///tmp/appcast.xml")
    #expect(command.licenseEndpoint == "http://127.0.0.1:8787")
  }

  @Test("The refusal names the key and never the value")
  func refusalNamesOnlyTheKey() throws {
    let message = try #require(Parsed.refusal(["--set", "pasword=hunter2-not-real"]))
    #expect(message.contains("pasword"))
    #expect(!message.contains("hunter2-not-real"))
  }

  @Test("An empty value is kept, because clearing a setting is a real instruction")
  func emptyValuesAreKept() {
    // `--set password=` is how a scripted install clears one. It has a `=`, so it parses,
    // and the empty string is the value.
    let overrides = ServerComposition.Options.parseOverrides(["password="])
    #expect(overrides["password"] == "")
  }

  @Test("A repeated key takes the last value, the way a command line reads")
  func lastKeyWins() {
    let overrides = ServerComposition.Options.parseOverrides([
      "socket_port=1234", "socket_port=5678",
    ])
    #expect(overrides["socket_port"] == "5678")
  }
}

/// One subcommand per job, each taking only the options it reads, so a second job or a
/// modifier that belongs to another job is a parse error rather than something dropped.
@Suite("Subcommands")
struct SubcommandTests {

  @Test("Each job parses as its own subcommand")
  func eachJobParses() throws {
    // Named individually rather than in a loop: the point is that THESE spellings work, and
    // a loop over a list built from the same names would pass even if one were renamed.
    #expect(try Parsed.command(["serve"]) is BlueBubblesServerCommand.Serve)
    #expect(try Parsed.command(["migrate"]) is BlueBubblesServerCommand.Migrate)
    #expect(
      try Parsed.command(["remove-legacy-credentials"])
        is BlueBubblesServerCommand.RemoveLegacyCredentials)
    #expect(try Parsed.command(["clear-blocklist"]) is BlueBubblesServerCommand.ClearBlocklist)
    #expect(try Parsed.command(["check-keychain"]) is BlueBubblesServerCommand.CheckKeychain)

    let export = try #require(
      try Parsed.command(["export", "/tmp", "--sections", "settings"])
        as? BlueBubblesServerCommand.Export)
    #expect(export.directory == "/tmp")
    #expect(export.sections == "settings")

    let restore = try #require(
      try Parsed.command(["import", "/tmp/archive.zip", "--dry-run", "--sections", "settings"])
        as? BlueBubblesServerCommand.Import)
    #expect(restore.archive == "/tmp/archive.zip")
    #expect(restore.dryRun)
    #expect(restore.sections == "settings")
  }

  @Test("Naming no subcommand is serve")
  func serveIsTheDefault() throws {
    #expect(try Parsed.command([]) is BlueBubblesServerCommand.Serve)
    #expect(try Parsed.command(["--set", "socket_port=1234"]) is BlueBubblesServerCommand.Serve)
  }

  @Test("The jobs that open storage take a config file and overrides")
  func storageOptionsReachEveryJob() throws {
    let migrate = try #require(
      try Parsed.command(["migrate", "--config", "/tmp/bb.yml"])
        as? BlueBubblesServerCommand.Migrate)
    #expect(migrate.storage.config == "/tmp/bb.yml")
    let clear = try #require(
      try Parsed.command(["clear-blocklist", "--set", "socket_port=1234"])
        as? BlueBubblesServerCommand.ClearBlocklist)
    #expect(clear.storage.set == ["socket_port=1234"])
    #expect(Parsed.refusal(["remove-legacy-credentials", "--config", "/tmp/bb.yml"]) == nil)
    #expect(Parsed.refusal(["export", "/tmp", "--set", "socket_port=1234"]) == nil)
    #expect(Parsed.refusal(["import", "/tmp/a.zip", "--config", "/tmp/bb.yml"]) == nil)
  }

  @Test("An option is refused on a job it does not apply to")
  func optionsAreRefusedWhereTheyDoNotApply() {
    // `--dry-run` belongs to import alone: anywhere else it would be dropped, and on serve it
    // would start the server as though it were absent.
    #expect(Parsed.refusal(["--dry-run"]) != nil)
    #expect(Parsed.refusal(["export", "/tmp", "--dry-run"]) != nil)
    #expect(Parsed.refusal(["migrate", "--dry-run"]) != nil)
    // `--sections` belongs to export and import.
    #expect(Parsed.refusal(["--sections", "settings"]) != nil)
    #expect(Parsed.refusal(["migrate", "--sections", "settings"]) != nil)
    // `--headless` belongs to serve, where the app's command line lands.
    #expect(Parsed.refusal(["migrate", "--headless"]) != nil)
    // check-keychain opens no storage, so neither storage option could change its answer.
    #expect(Parsed.refusal(["check-keychain", "--config", "/tmp/bb.yml"]) != nil)
    #expect(Parsed.refusal(["check-keychain", "--set", "socket_port=1234"]) != nil)
  }

  @Test("One command line runs one job")
  func twoJobsAreRefused() {
    #expect(Parsed.refusal(["migrate", "import", "/tmp/archive.zip"]) != nil)
    #expect(Parsed.refusal(["clear-blocklist", "check-keychain"]) != nil)
  }

  @Test("export and import need the path they act on")
  func pathsAreRequired() throws {
    let text = try #require(Parsed.refusal(["import"]))
    #expect(text.contains("archive"))
    #expect(Parsed.refusal(["export"]) != nil)
  }

  @Test("A job typed as a flag is refused rather than starting the server")
  func jobsAreNotFlags() {
    for flag in [
      "--migrate", "--clear-blocklist", "--check-keychain", "--remove-legacy-credentials",
    ] {
      #expect(Parsed.refusal([flag]) != nil, "\(flag)")
    }
    #expect(Parsed.refusal(["--export", "/tmp"]) != nil)
    #expect(Parsed.refusal(["--import", "/tmp/archive.zip"]) != nil)
  }

  @Test("The help names every subcommand, and serve as the default")
  func rootHelpListsSubcommands() {
    let help = BlueBubblesServerCommand.helpMessage(columns: 1000)
    for name in [
      "serve", "migrate", "remove-legacy-credentials", "export", "import", "clear-blocklist",
      "check-keychain", "mcp",
    ] {
      #expect(help.contains(name), "\(name)")
    }
    #expect(help.contains("serve (default)"))
  }

  /// The help is multi-line strings, and a missing line continuation runs their lines
  /// together with a run of spaces in the middle of a sentence.
  @Test("Each subcommand's help is well spaced and names only its own options")
  func subcommandHelp() {
    let export = BlueBubblesServerCommand.helpMessage(
      for: BlueBubblesServerCommand.Export.self, columns: 1000)
    #expect(export.contains("Defaults to configuration only. Names:"))
    #expect(export.contains("--sections"))
    #expect(!export.contains("--dry-run"))

    let restore = BlueBubblesServerCommand.helpMessage(
      for: BlueBubblesServerCommand.Import.self, columns: 1000)
    #expect(restore.contains("--dry-run"))

    let serve = BlueBubblesServerCommand.helpMessage(
      for: BlueBubblesServerCommand.Serve.self, columns: 1000)
    #expect(serve.contains("--set"))
    #expect(!serve.contains("--sections"))

    let clear = BlueBubblesServerCommand.helpMessage(
      for: BlueBubblesServerCommand.ClearBlocklist.self, columns: 1000)
    #expect(clear.contains("holds the list in memory and writes its own copy back"))

    for help in [export, restore, serve, clear] { #expect(!help.contains(".   ")) }
  }
}

/// What `import --sections` restores. A request the archive cannot satisfy is refused, never
/// narrowed: a typo must not import the whole archive, and a section the archive lacks must
/// not be silently skipped.
@Suite("Import section selection")
struct ImportSectionTests {

  private let archive: [ExportSection] = [.settings, .webhooks]

  @Test("Without --sections, everything the archive holds is imported")
  func noSelectionIsEverything() throws {
    #expect(
      try BlueBubblesServerCommand.importSections(nil, available: archive) == [
        .settings, .webhooks,
      ])
  }

  @Test("A named section the archive holds is imported alone")
  func namedSectionIsImported() throws {
    #expect(
      try BlueBubblesServerCommand.importSections("webhooks", available: archive) == [.webhooks])
  }

  @Test("A name that is not a section is refused, not read as everything")
  func typoIsRefused() {
    #expect(throws: ValidationError.self) {
      try BlueBubblesServerCommand.importSections("webhook", available: archive)
    }
  }

  @Test("A real section this archive does not contain is refused, not skipped")
  func absentSectionIsRefused() {
    #expect(throws: ValidationError.self) {
      try BlueBubblesServerCommand.importSections("settings,devices", available: archive)
    }
  }

  /// Every section the checkboxes offer is a flag too, by the name the archive lists it
  /// under: the two lists are one declaration, and this is the half a person types.
  @Test("Every section, the credential ones included, is a --sections name")
  func everySectionIsAFlag() throws {
    for section in ExportSection.allCases {
      #expect(try BlueBubblesServerCommand.parseSections(section.rawValue) == [section])
    }
    #expect(
      try BlueBubblesServerCommand.parseSections(" firebaseCredentials , tlsCertificate ")
        == [.firebaseCredentials, .tlsCertificate])
  }
}
