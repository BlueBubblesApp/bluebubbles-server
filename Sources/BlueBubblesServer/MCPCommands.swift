//  MCPCommands
//  `mcp token create`, `list` and `revoke`: MCP access tokens from the command line.
//
//  A headless install has no page to mint a token on, so these are the same three verbs the
//  app's MCP Server page has. None builds a server and none takes the instance lock: they
//  write `app.db` through the registry the server uses, and the token scheme reads the row
//  on every request, so a token minted or revoked here is in force on a running server's
//  next request. Each is recorded as the operator at the command line when the audit log is
//  on (`CommandLineAudit`).
//
//  **`create` writes the token to standard output and nothing else there**, so
//  `TOKEN=$(bluebubbles-server mcp token create --name …)` captures it. Everything a person
//  reads (which token this is, what it may do, the warnings) goes to standard error, and
//  never includes the token. It is printed once: the server keeps a hash and cannot print it
//  again.
//
//  What each command prints is `MCPTokenReport`, a value with no side effect, so the words
//  and the one-token rule are asserted without opening a database.

import ArgumentParser
import BBAuth
import BBCore
import BlueBubblesServerCore
import Foundation

extension MCPGrant: ExpressibleByArgument {}

extension BlueBubblesServerCommand {

  struct MCP: ParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "mcp",
      abstract: "Manage the MCP server, which lets an AI assistant read and send messages.",
      subcommands: [Token.self])

    struct Token: ParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "token",
        abstract: "Create, list and revoke the access tokens assistants connect with.",
        subcommands: [Create.self, List.self, Revoke.self])
    }
  }
}

extension BlueBubblesServerCommand.MCP.Token {

  struct Create: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Create an access token and print it, once.",
      discussion: """
        The token is written to standard output and is not shown again. Every token can \
        read chats and messages. It takes effect at once, with no restart.
        """)

    @Option(help: "What to call the token, such as the assistant that will use it.")
    var name: String

    @Option(
      name: .customLong("grant"),
      help: ArgumentHelp(
        "Something more the token may do: contacts, or send. Repeatable. Sending also "
          + "needs the MCP server's Allow Sending switch.", valueName: "grant"))
    var grants: [MCPGrant] = []

    @Option(
      help: ArgumentHelp(
        "How many days the token lasts. Defaults to 90.", valueName: "days"))
    var days: Int?

    @Flag(name: .customLong("no-expiry"), help: "Create a token that does not expire.")
    var noExpiry = false

    @Option(
      name: .customLong("allow-chat"),
      help: ArgumentHelp(
        "A chat the token may send to, by the chat id a read returned. Repeatable. With "
          + "any given, the token may send to no other chat.", valueName: "chat id"))
    var allowedChats: [String] = []

    @OptionGroup var storage: StorageOptions

    func validate() throws {
      if noExpiry, days != nil {
        throw ValidationError("--days and --no-expiry cannot both be given")
      }
      if let days, !(1...MCPTokenLifetime.maximumDays).contains(days) {
        throw ValidationError(
          "--days takes a number from 1 to \(MCPTokenLifetime.maximumDays)")
      }
      if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        throw ValidationError("--name cannot be empty")
      }
    }

    /// What the registry is asked for. Reading is always granted, named or not.
    var grantSet: Set<MCPGrant> { Set(grants).union([.read]) }

    /// Ninety days unless the command line says otherwise.
    var lifetime: MCPTokenLifetime {
      if noExpiry { return .never }
      return days.map(MCPTokenLifetime.days) ?? .standard
    }

    /// Nil for no allowlist, which is what giving no `--allow-chat` means.
    var allowlist: [String]? { allowedChats.isEmpty ? nil : allowedChats }

    func run() async throws {
      let (database, settings) = try await ServerComposition.prepareRecoveryStorage(
        options: storage.composition)
      let audit = await CommandLineAudit.begin(database: database, settings: settings)
      let registry = MCPCommandLine.registry(database: database, audit: audit)
      let minted: MCPClientRegistry.Minted
      do {
        minted = try await AuditContext.with(CommandLineAudit.context) {
          try await registry.create(
            name: name, grants: grantSet, allowedChats: allowlist, lifetime: lifetime)
        }
      } catch {
        await audit.finish()
        throw error
      }
      await audit.finish()

      let output = MCPTokenReport.creation(
        minted, fields: await MCPCommandLine.fields(in: settings))
      MCPTokenReport.writeError(output.standardError)
      // The one line on standard output, and the only place the token goes.
      print(output.standardOutput)
    }
  }

  struct List: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "List the access tokens. A token itself is never shown.")

    @OptionGroup var storage: StorageOptions

    func run() async throws {
      let (database, settings) = try await ServerComposition.prepareRecoveryStorage(
        options: storage.composition)
      let audit = await CommandLineAudit.begin(database: database, settings: settings)
      let clients = try await MCPCommandLine.registry(database: database, audit: audit)
        .clients()
      await audit.finish()
      print(MCPTokenReport.list(clients, now: Date()).joined(separator: "\n"))
    }
  }

  struct Revoke: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Revoke an access token. The assistant using it stops working at once.")

    @Argument(help: ArgumentHelp("The token's id, from `mcp token list`.", valueName: "id"))
    var id: Int64

    @OptionGroup var storage: StorageOptions

    func run() async throws {
      let (database, settings) = try await ServerComposition.prepareRecoveryStorage(
        options: storage.composition)
      let audit = await CommandLineAudit.begin(database: database, settings: settings)
      let registry = MCPCommandLine.registry(database: database, audit: audit)
      let outcome: (before: MCPClientRecord, wasRevoked: Bool)?
      do {
        outcome = try await AuditContext.with(CommandLineAudit.context) {
          guard let before = try await registry.client(id: id) else { return nil }
          _ = try await registry.revoke(id: id)
          return (before, before.isRevoked)
        }
      } catch {
        await audit.finish()
        throw error
      }
      await audit.finish()
      guard let outcome else { throw MCPTokenCommandFailure.unknownToken(id: id) }
      print(MCPTokenReport.revoked(outcome.before, wasAlreadyRevoked: outcome.wasRevoked))
    }
  }
}

/// What the `mcp token` commands say. No token appears in anything this builds.
enum MCPTokenReport {

  /// What `create` writes, and where each part goes.
  struct CreationOutput: Equatable {
    /// The token, alone, so a shell captures exactly it.
    let standardOutput: String
    /// What a person reads. The token is in none of it.
    let standardError: [String]
  }

  static func creation(_ minted: MCPClientRegistry.Minted, fields: MCPCommandLine.Fields)
    -> CreationOutput
  {
    CreationOutput(
      standardOutput: minted.token, standardError: created(minted.client, fields: fields))
  }

  /// What `create` tells the person, on standard error: which token this is and what it may
  /// do, that it will not be shown again, and what stands between it and what it was asked
  /// to do.
  static func created(_ client: MCPClientRecord, fields: MCPCommandLine.Fields) -> [String] {
    var lines = [
      "Created access token \(client.id), \"\(client.name)\".",
      "  May: \(grants(of: client))",
      "  Expires: \(expiry(of: client))",
      "  Send only to: \(allowlist(of: client))",
      "The token is on standard output. It is not shown again: the server keeps only a "
        + "fingerprint of it.",
    ]
    if client.grants.contains(.send), !fields.isSendingAllowed {
      lines.append(
        "Note: this token was granted sending, and the MCP server's Allow Sending switch "
          + "is off, so it cannot send until that is switched on.")
    }
    if fields.exposure == .anywhere {
      lines.append("Warning: " + MCPExposure.anywhereWarning)
    }
    return lines
  }

  /// One line per token, newest first, under a heading. Tab-separated, so it can be cut.
  static func list(_ clients: [MCPClientRecord], now: Date) -> [String] {
    guard !clients.isEmpty else { return ["No access tokens."] }
    let heading = ["ID", "NAME", "STATUS", "MAY", "CREATED", "EXPIRES", "LAST USED", "CHATS"]
    let rows = clients.map { client in
      [
        String(client.id), client.name, status(of: client, now: now), grants(of: client),
        day(client.createdAt), expiry(of: client),
        client.lastUsedAt.map(day) ?? "never",
        client.allowedChats.map { String($0.count) } ?? "any",
      ]
    }
    return ([heading] + rows).map { $0.joined(separator: "\t") }
  }

  static func revoked(_ client: MCPClientRecord, wasAlreadyRevoked: Bool) -> String {
    wasAlreadyRevoked
      ? "Access token \(client.id), \"\(client.name)\", was already revoked."
      : "Revoked access token \(client.id), \"\(client.name)\". It stops working at once."
  }

  static func status(of client: MCPClientRecord, now: Date) -> String {
    if client.isRevoked { return "revoked" }
    return client.isExpired(at: now) ? "expired" : "active"
  }

  private static func grants(of client: MCPClientRecord) -> String {
    client.grants.sorted().map(\.rawValue).joined(separator: ",")
  }

  private static func expiry(of client: MCPClientRecord) -> String {
    client.expiresAt.map(day) ?? "never"
  }

  private static func allowlist(of client: MCPClientRecord) -> String {
    client.allowedChats.map { $0.count.counted("chat") } ?? "any existing chat"
  }

  /// A date as `2026-11-26`, in UTC, so two machines print the same thing for one row.
  private static func day(_ date: Date) -> String {
    date.formatted(
      Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0) ?? .gmt).year().month().day())
  }

  static func writeError(_ lines: [String]) {
    FileHandle.standardError.write(Data((lines.joined(separator: "\n") + "\n").utf8))
  }
}

/// Why an `mcp token` command failed for a reason of its own.
enum MCPTokenCommandFailure: BBError, CustomStringConvertible, Equatable {
  case unknownToken(id: Int64)

  var code: String { "mcp.unknown_token" }
  var domain: Subsystem { .auth }
  var title: String { "No such access token" }
  /// ArgumentParser prints this, so it is the sentence.
  var description: String { body }

  var body: String {
    switch self {
    case .unknownToken(let id):
      "no access token has the id \(id); `mcp token list` shows the ones there are"
    }
  }
}
