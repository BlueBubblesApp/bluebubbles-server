//  ZrokReservedShare
//  Which reserved zrok share this server runs on: adopting the one it has, reserving a new
//  one, and letting go of one it no longer uses.
//
//  A reserved share is the zrok address that survives a restart, and it lives on the user's
//  zrok account rather than on this Mac. So every decision here has a cost somebody else
//  sees: a share reserved twice is one the account keeps for nothing, and one released by
//  mistake is an address every client loses. The rules:
//
//    - Only shares belonging to THIS Mac are considered. One account can hold several
//      machines' environments, and without the filter two servers would adopt each other's.
//    - A share that already matches is adopted, and its token written back only when it
//      differs: the method restarts on its own keys, so an unconditional write restarts the
//      tunnel on every launch, for ever.
//    - A stale share (the port moved, the name changed, it was deleted from the dashboard) is
//      let go before its replacement is reserved, or the account collects one per change.
//    - When zrok cannot be asked, the stored token is used as it is. Reserving anyway would
//      reserve a duplicate every time the network is down.
//
//  The method reads its settings and hands them over, and words what goes wrong; this decides
//  and runs the commands. `ZrokShareAccount` is the commands, so a test drives every branch
//  without a zrok binary.

import Logging

/// The zrok commands a reserved share needs: what `ZrokEnvironment` runs, and what a test
/// fakes.
package protocol ZrokShareAccount: Sendable {
  /// The shares belonging to the environment whose description is `identifier`.
  func shares(ownedBy identifier: String) async throws -> [ZrokShare]
  /// Reserves a share and returns its token.
  func reserve(endpoint: String, name: String, backendMode: String) async throws -> String
  /// Releases a share; whether it is now gone.
  @discardableResult func release(token: String) async -> Bool
}

extension ZrokEnvironment: ZrokShareAccount {}

/// What the method stored and what it wants, read from its settings.
package struct ZrokReservedShare: Sendable {
  /// The token of the share this server reserved last time, or empty.
  package let storedToken: String
  /// The name the person asked for, or empty to let zrok choose.
  package let desiredName: String
  /// "Keep Reserved Shares": leave a share on the account when this server stops using it.
  package let keepsReleasedShares: Bool

  package init(storedToken: String, desiredName: String, keepsReleasedShares: Bool) {
    self.storedToken = storedToken.trimmingCharacters(in: .whitespaces)
    self.desiredName = desiredName.trimmingCharacters(in: .whitespaces)
    self.keepsReleasedShares = keepsReleasedShares
  }

  /// The share settled on, or why there is none, for the method to word. Not an `Error`: it
  /// never reaches a person as it is, only the method's notice built from it does.
  package enum Outcome: Sendable {
    /// The reserved share's token, to run the tunnel on.
    case token(String)
    /// zrok could not list the shares, and there is no stored token to fall back on.
    case unreachable(any Error)
    /// zrok refused or failed the reserve.
    case reserveFailed(any Error)
  }

  /// The token of the share to run on, reserving one if it must.
  ///
  /// - Parameters:
  ///   - owner: this Mac's environment description (`SystemInfo.computerIdentifier()`).
  ///   - store: persists a token, the empty string to forget it. Called only when the stored
  ///     value changes.
  package func resolve(
    on account: some ZrokShareAccount, owner: String, endpoint: String, backendMode: String,
    store: (String) async -> Void, logger: Logger
  ) async -> Outcome {
    let existing: [ZrokShare]
    do {
      existing = try await account.shares(ownedBy: owner)
    } catch {
      logger.warning(
        "Could not read the zrok share list; using the stored share",
        metadata: ["error": .string(String(describing: error))])
      return storedToken.isEmpty ? .unreachable(error) : .token(storedToken)
    }

    // A share reserved with `--unique-name X` HAS `X` as its token, which is what makes "the
    // name changed" detectable at all.
    let wantedToken = desiredName.isEmpty ? storedToken : desiredName
    if !wantedToken.isEmpty,
      let share = existing.first(where: { $0.token == wantedToken }),
      share.matches(endpoint: endpoint, backendMode: backendMode)
    {
      if storedToken != share.token { await store(share.token) }
      return .token(share.token)
    }

    await release(on: account, store: store, logger: logger)
    do {
      let token = try await account.reserve(
        endpoint: endpoint, name: desiredName, backendMode: backendMode)
      await store(token)
      logger.info("Reserved a zrok share")
      return .token(token)
    } catch {
      return .reserveFailed(error)
    }
  }

  /// Lets go of the stored share: released unless the person keeps released shares, and
  /// forgotten either way, since a token left behind would be adopted again the next time
  /// reserving is switched on.
  package func release(
    on account: some ZrokShareAccount, store: (String) async -> Void, logger: Logger
  ) async {
    guard !storedToken.isEmpty else { return }
    if keepsReleasedShares {
      logger.info("Leaving a reserved zrok share in place, as configured")
    } else {
      await account.release(token: storedToken)
    }
    await store("")
  }
}
