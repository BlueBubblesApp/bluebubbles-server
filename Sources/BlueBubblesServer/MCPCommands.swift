//  MCPCommands
//  `mcp token create`, `list`, `grants`, `chats` and `revoke`: MCP access tokens from the
//  command line.
//
//  A headless install has no page to mint a token on, so these are the same verbs the app's
//  MCP Server page has. None builds a server and none takes the instance lock: they
//  write `app.db` through the registry the server uses, and the token scheme reads the row
//  on every request, so a token minted, changed or revoked here is in force on a running
//  server's next request. Each is recorded as the operator at the command line when the audit log is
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
      subcommands: [Token.self, Stdio.self])

    struct Token: ParsableCommand {
      static let configuration = CommandConfiguration(
        commandName: "token",
        abstract: "Create, list, change and revoke the access tokens assistants connect with.",
        subcommands: [Create.self, List.self, Grants.self, Chats.self, Revoke.self])
    }
  }
}

extension BlueBubblesServerCommand.MCP {

  /// The program a client that can only launch one (Claude Desktop) runs to reach the MCP
  /// endpoint. See `MCPCommandLine+Stdio.swift`: standard output is the protocol's, so this
  /// command prints nothing and never bootstraps logging.
  struct Stdio: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      commandName: "stdio",
      abstract: "Connect an assistant that can only start a program, such as Claude Desktop.",
      discussion: """
        Speaks MCP on standard input and output and relays each message to this Mac's \
        MCP endpoint. Set \(MCPCommandLine.tokenVariable) to an access token. The server \
        must be running with the MCP Server and its Allow Claude Desktop switch on.
        """)

    @Option(
      help: ArgumentHelp(
        "The server's port. Defaults to the one the stored configuration listens on.",
        valueName: "port"))
    var port: Int?

    @Option(
      help: ArgumentHelp(
        "The MCP endpoint's full URL, for a server that is not plain HTTP on this Mac.",
        valueName: "url"))
    var url: String?

    @OptionGroup var storage: StorageOptions

    func validate() throws {
      if port != nil, url != nil {
        throw ValidationError("--port and --url cannot both be given")
      }
      if let port, !(1...65_535).contains(port) {
        throw ValidationError("--port takes a number from 1 to 65535")
      }
    }

    func run() async throws {
      let token = try MCPCommandLine.accessToken(in: ProcessInfo.processInfo.environment)
      let endpoint = try await endpoint()
      try await MCPCommandLine.relay(
        FileHandle.standardInput.bytes, endpoint: endpoint, token: token
      ) { line in
        FileHandle.standardOutput.write(line + Data([0x0A]))
      }
    }

    /// `--url`, else this Mac's loopback on `--port` or the stored port.
    private func endpoint() async throws -> URL {
      if let url {
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme) else {
          throw MCPCommandLine.StdioFailure.badEndpoint
        }
        return parsed
      }
      let resolved: Int
      if let port {
        resolved = port
      } else {
        let (_, settings) = try await ServerComposition.prepareRecoveryStorage(
          options: storage.composition)
        resolved = await MCPCommandLine.storedPort(in: settings)
      }
      guard let endpoint = MCPCommandLine.endpoint(port: resolved) else {
        throw MCPCommandLine.StdioFailure.badEndpoint
      }
      return endpoint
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
        "Something more the token may do: contacts, attachments, send or chats. Repeatable. "
          + "Sending also needs the MCP server's Allow Sending switch.", valueName: "grant"))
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

    @Flag(
      name: .customLong("limit-reading"),
      help: "With --allow-chat, also keep the token from reading any other chat.")
    var limitsReading = false

    @OptionGroup var storage: StorageOptions

    func validate() throws {
      if limitsReading, allowedChats.isEmpty {
        throw ValidationError("--limit-reading needs at least one --allow-chat")
      }
      if noExpiry, days != nil {
        throw ValidationError("--days and --no-expiry cannot both be given")
      }
      // The registry's own rules, asked here so a refusal is a usage error and nothing is
      // opened to reach it.
      do {
        _ = try MCPClientRegistry.validated(name: name)
        _ = try lifetime.expiry(from: Date())
      } catch let error as MCPClientError {
        throw ValidationError(error.body)
      }
    }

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
            name: name, grants: Set(grants), allowedChats: allowlist,
            listLimits: MCPChatListLimits(limitsReading: limitsReading),
            lifetime: lifetime)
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

  struct Grants: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Change what an access token may do. The token stays the same.",
      discussion: """
        Give what it may do beyond reading with --grant, which replaces what it had, or \
        make it read-only with --read-only. It takes effect on the token's next request, \
        with no restart.
        """)

    @Argument(help: ArgumentHelp("The token's id, from `mcp token list`.", valueName: "id"))
    var id: Int64

    @Option(
      name: .customLong("grant"),
      help: ArgumentHelp(
        "Something more the token may do: contacts, attachments, send or chats. Repeatable. "
          + "Replaces what it had: anything not given is taken away.", valueName: "grant"))
    var grants: [MCPGrant] = []

    @Flag(
      name: .customLong("read-only"),
      help: "Take away everything but reading chats and messages.")
    var readOnly = false

    @OptionGroup var storage: StorageOptions

    func validate() throws {
      if readOnly == !grants.isEmpty {
        throw ValidationError("give either --grant, one or more times, or --read-only")
      }
    }

    func run() async throws {
      let (database, settings) = try await ServerComposition.prepareRecoveryStorage(
        options: storage.composition)
      let audit = await CommandLineAudit.begin(database: database, settings: settings)
      let registry = MCPCommandLine.registry(database: database, audit: audit)
      let changed: MCPClientRecord?
      do {
        changed = try await AuditContext.with(CommandLineAudit.context) {
          try await registry.setGrants(Set(grants), forClient: id)
        }
      } catch {
        await audit.finish()
        throw error
      }
      await audit.finish()
      guard let changed else { throw MCPTokenCommandFailure.unknownToken(id: id) }
      print(
        MCPTokenReport.grantsChanged(changed, fields: await MCPCommandLine.fields(in: settings))
          .joined(separator: "\n"))
    }
  }

  struct Chats: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
      abstract: "Change which chats an access token may use. The token stays the same.",
      discussion: """
        Give the chats with --allow-chat, which replaces the token's list, or remove the list \
        with --any-chat. Add --limit-reading to keep it from reading any other chat too. It \
        takes effect on the token's next request, with no restart.
        """)

    @Argument(help: ArgumentHelp("The token's id, from `mcp token list`.", valueName: "id"))
    var id: Int64

    @Option(
      name: .customLong("allow-chat"),
      help: ArgumentHelp(
        "A chat the token may send to, by the chat id a read returned. Repeatable. Replaces "
          + "the token's list: it may send to no chat not given.", valueName: "chat id"))
    var allowedChats: [String] = []

    @Flag(
      name: .customLong("any-chat"),
      help: "Remove the token's list, so it may send to any existing chat.")
    var anyChat = false

    @Flag(
      name: .customLong("limit-reading"), inversion: .prefixedNo,
      help: ArgumentHelp(
        "Whether the list also keeps the token from reading any other chat. Left out, "
          + "this stays as it was."))
    var limitsReading: Bool?

    @OptionGroup var storage: StorageOptions

    func validate() throws {
      if anyChat == !allowedChats.isEmpty {
        throw ValidationError("give either --allow-chat, one or more times, or --any-chat")
      }
      if anyChat, limitsReading == true {
        throw ValidationError("--limit-reading needs at least one --allow-chat")
      }
    }

    /// Nil removes the list, which is what `--any-chat` means.
    var allowlist: [String]? { anyChat ? nil : allowedChats }

    func run() async throws {
      let (database, settings) = try await ServerComposition.prepareRecoveryStorage(
        options: storage.composition)
      let audit = await CommandLineAudit.begin(database: database, settings: settings)
      let registry = MCPCommandLine.registry(database: database, audit: audit)
      let changed: MCPClientRecord?
      do {
        changed = try await AuditContext.with(CommandLineAudit.context) {
          try await registry.setAllowedChats(
            allowlist, listLimits: limitsReading.map(MCPChatListLimits.init), forClient: id)
        }
      } catch {
        await audit.finish()
        throw error
      }
      await audit.finish()
      guard let changed else { throw MCPTokenCommandFailure.unknownToken(id: id) }
      print(MCPTokenReport.chatsChanged(changed))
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
      "  Read: \(readable(by: client))",
      "  Send to: \(sendable(by: client))",
      "The token is on standard output. It is not shown again: the server keeps only a "
        + "fingerprint of it.",
    ]
    if client.grants.contains(where: \.changesMessages), !fields.isSendingAllowed {
      lines.append(
        "Note: the MCP server's Allow Sending switch is off, so this token cannot send or "
          + "change anything until that is switched on.")
    }
    if fields.exposure == .anywhere {
      lines.append("Warning: " + MCPExposure.anywhereWarning)
    }
    return lines
  }

  /// One line per token, newest first, under a heading. Tab-separated, so it can be cut.
  static func list(_ clients: [MCPClientRecord], now: Date) -> [String] {
    guard !clients.isEmpty else { return ["No access tokens."] }
    // CHATS is the token's list, and READS what it may read: a list confines reading only for a
    // token asked to, and the two look the same without a column each.
    let heading = [
      "ID", "NAME", "STATUS", "MAY", "CREATED", "EXPIRES", "LAST USED", "CHATS", "READS",
    ]
    let rows = clients.map { client in
      [
        String(client.id), client.name, client.status(at: now).rawValue, grants(of: client),
        day(client.createdAt), expiry(of: client),
        client.lastUsedAt.map(day) ?? "never",
        client.allowedChats.map { String($0.count) } ?? "any",
        client.readableChats.map { String($0.count) } ?? "any",
      ]
    }
    return ([heading] + rows).map { $0.joined(separator: "\t") }
  }

  static func revoked(_ client: MCPClientRecord, wasAlreadyRevoked: Bool) -> String {
    wasAlreadyRevoked
      ? "Access token \(client.id), \"\(client.name)\", was already revoked."
      : "Revoked access token \(client.id), \"\(client.name)\". It stops working at once."
  }

  /// What `grants` tells the person: what the token may now do, and what stands between it
  /// and sending when it was granted that.
  static func grantsChanged(_ client: MCPClientRecord, fields: MCPCommandLine.Fields) -> [String] {
    var lines = ["Access token \(client.id), \"\(client.name)\", may now: \(grants(of: client))."]
    if client.grants.contains(where: \.changesMessages), !fields.isSendingAllowed {
      lines.append(
        "Note: the MCP server's Allow Sending switch is off, so it cannot send or change "
          + "anything until that is switched on.")
    }
    return lines
  }

  static func chatsChanged(_ client: MCPClientRecord) -> String {
    "Access token \(client.id), \"\(client.name)\", may now send to: \(sendable(by: client)). "
      + "It may read: \(readable(by: client))."
  }

  private static func grants(of client: MCPClientRecord) -> String {
    client.grants.sorted().map(\.rawValue).joined(separator: ",")
  }

  private static func expiry(of client: MCPClientRecord) -> String {
    client.expiresAt.map(day) ?? "never"
  }

  /// Who the token may text. From its grants before its list: a list says nothing about a
  /// token that may not send, and reaching somebody new takes both grants.
  private static func sendable(by client: MCPClientRecord) -> String {
    guard client.grants.contains(.send) else { return "nobody, without the send grant" }
    return client.allowedChats.map { $0.count.counted("chat") }
      ?? (client.grants.contains(.chats) ? "anyone" : "any existing chat")
  }

  private static func readable(by client: MCPClientRecord) -> String {
    guard let chats = client.readableChats else { return "every chat" }
    return "only \(client.grants.contains(.send) ? "the same " : "")" + chats.count.counted("chat")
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
