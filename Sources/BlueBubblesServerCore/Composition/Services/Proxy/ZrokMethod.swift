//  ZrokMethod
//  The zrok tunnel: the one connection method with a SETUP as well as a configuration.

import BBBuiltIns
import BBCore
import BBHostInfo
import BBProxy
import BBServiceKit
import BBSettings

/// zrok, which is the only connection method with a SETUP as well as a configuration.
///
/// cloudflared and ngrok are handed a credential and start. zrok is not: this Mac has to be
/// enabled against a zrok account first, and a share that keeps its address has to be reserved
/// by a separate command that hands back a token to remember. Without that setup the Account
/// Token field on the zrok page is collected, stored, and read by nothing, and the tunnel
/// runs as an anonymous share or not at all.
///
/// The commands live in `ZrokEnvironment`, and which reserved share to run on, reserving or
/// letting go of one, is `ZrokReservedShare`, both in `BBProxy`. This reads the stored
/// configuration, hands it over, stores the token that comes back, and words what went wrong.
enum ZrokMethod: ProxyMethod {
  static var manifest: ServiceManifest { BuiltInManifests.zrok }
  typealias Fields = ZrokFields

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    guard let path = await host.toolExecutable() else { return await host.toolMissing() }

    let accountToken = await host.own(\.accountToken).trimmingCharacters(in: .whitespaces)
    guard !accountToken.isEmpty else {
      return await host.needsAttention(
        title: "zrok has no account token",
        body: "zrok cannot share anything until this Mac is linked to a zrok account. "
          + "Create a free account at zrok.io and paste the account token on the "
          + "zrok page.",
        key: "account-token-missing"
      )
    }

    var options = ZrokOptions(
      verboseLogging: await host.own(\.verboseLogging),
      // Declared on the manifest, so this read is allowed and is on the permissions
      // list. Not a zrok option; it is a fact about the origin zrok proxies to.
      originUsesTLS: await host.originUsesTLS(),
      apiEndpoint: await host.own(\.apiEndpoint)
    )

    let environment = ZrokEnvironment(
      executablePath: path,
      // The same environment for every zrok invocation (the share, the enable, the
      // reserve) so a self-hosted controller cannot be reached by some of them and not
      // by others.
      environment: options.environment,
      logger: host.logger
    )

    if let refusal = await link(environment, accountToken: accountToken, host: host) {
      return refusal
    }

    let port = await host.forwardedPort()
    let endpoint = options.target(port: port)

    let share = ZrokReservedShare(
      storedToken: await host.own(\.reservedToken),
      desiredName: await host.own(\.reservedName),
      keepsReleasedShares: await host.own(\.keepShare))
    let store: (String) async -> Void = { await remember(reservedToken: $0, host: host) }
    if await host.own(\.reserveTunnel) {
      switch await share.resolve(
        on: environment, owner: SystemInfo.computerIdentifier(), endpoint: endpoint,
        backendMode: options.backendMode, store: store, logger: host.logger)
      {
      case .token(let token): options.reservedToken = token
      case .unreachable(let error):
        return await declining(
          error, host: host, title: "zrok could not be reached", key: "overview-failed",
          explanation: "This server needs to ask zrok about your reserved shares before "
            + "it can start one, and that request failed.")
      case .reserveFailed(let error):
        return await declining(
          error, host: host, title: "zrok could not reserve a share", key: "reserve-failed")
      }
    } else {
      // Reserving is off, so anything reserved earlier is now unused. Leaving it would
      // quietly go on occupying a name on the user's account that they can no longer see
      // from here.
      await share.release(on: environment, store: store, logger: host.logger)
    }

    return .ready(
      Tunnels.zrok(
        identifier: host.manifest.id,
        executablePath: path, port: port, options: options, ledger: host.daemonLedger))
  }

  /// Links this Mac to the zrok account, or returns the refusal to start with. A token zrok
  /// rejected is the person's to fix; any other failure is worded by `declining`.
  private static func link(
    _ environment: ZrokEnvironment, accountToken: String, host: ProxyHost<Fields>
  ) async -> ProxyStart? {
    do {
      if try await environment.enableIfNeeded(accountToken: accountToken) {
        host.logger.info("Linked this Mac to a zrok account")
      }
      return nil
    } catch ZrokError.invalidAccountToken {
      return await host.needsAttention(
        title: "zrok rejected the account token",
        body: "Check the account token on the zrok page against the one on your zrok "
          + "account, and paste it again.",
        key: "enable-failed"
      )
    } catch {
      return await declining(
        error, host: host, title: "zrok could not link this Mac to your account",
        key: "enable-failed")
    }
  }

  /// Declines over a zrok failure, by whose end failed: zrok's is retried until it comes
  /// back, this Mac's waits for the person. See `ZrokError.isProviderSide`.
  private static func declining(
    _ error: any Error, host: ProxyHost<Fields>, title: String, key: String,
    explanation: String? = nil
  ) async -> ProxyStart {
    guard let zrok = error as? ZrokError else {
      // Not one of zrok's own failures, so nothing says the fault is this Mac's, and a person
      // waiting on a notice would have nothing to fix. Retried.
      return host.providerUnavailable(
        title,
        detail: [explanation, DiagnosticText.sentence(for: error)].compactMap { $0 }
          .joined(separator: " "))
    }
    let said = [explanation, "zrok said: \(zrok.message)"].compactMap { $0 }
      .joined(separator: " ")
    guard zrok.isProviderSide else {
      return await host.needsAttention(title: title, body: said, key: key)
    }
    return host.providerUnavailable(title, detail: said)
  }

  // MARK: - Reserved shares

  /// Persists the reserved share token, or says why it could not.
  ///
  /// A token that fails to persist is a share this server will not recognize as its own
  /// next launch: it will reserve another, and the account collects orphans. Logged at
  /// error so the leak has a cause on record.
  private static func remember(reservedToken token: String, host: ProxyHost<Fields>) async {
    do {
      try await host.setOwn(token, field: \.reservedToken)
    } catch {
      host.logger.error(
        "Could not save the reserved zrok share token",
        metadata: ["error": .string(String(describing: error))])
    }
  }

}
