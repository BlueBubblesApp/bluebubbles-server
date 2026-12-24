//  ZrokReservedShareTests
//  Which reserved share the zrok method runs on, against an account that only records.
//
//  Each case is a cost somebody else sees: a share reserved twice stays on the person's zrok
//  account for nothing, a share released by mistake is an address every client loses, and a
//  token written back on every launch restarts the tunnel on every launch.

import Foundation
import Logging
import Testing

@testable import BBProxy

@Suite("zrok reserved share")
struct ZrokReservedShareTests {

  static let endpoint = "http://localhost:1234"

  static func share(_ token: String, endpoint: String = endpoint) -> ZrokShare {
    ZrokShare(
      token: token, shareMode: "public", backendMode: "proxy",
      backendProxyEndpoint: endpoint, isReserved: true)
  }

  /// Runs `resolve` against `account`, returning the outcome and every token stored.
  static func resolve(
    _ share: ZrokReservedShare, on account: RecordingAccount
  ) async -> (ZrokReservedShare.Outcome, [String]) {
    let stored = StoredTokens()
    let result = await share.resolve(
      on: account, owner: "someone@mac", endpoint: endpoint, backendMode: "proxy",
      store: { await stored.append($0) }, logger: Logger(label: "test"))
    return (result, await stored.values)
  }

  @Test("A share that already matches is adopted, and nothing is written or reserved")
  func adoptsMatchingShare() async throws {
    let account = RecordingAccount(shares: [Self.share("abc")])
    let (result, stored) = await Self.resolve(
      ZrokReservedShare(storedToken: "abc", desiredName: "", keepsReleasedShares: false),
      on: account)
    #expect(result.token == "abc")
    #expect(stored.isEmpty)
    #expect(await account.calls == ["shares someone@mac"])
  }

  @Test("A share found under the desired name is adopted, and its token written back once")
  func adoptsNamedShare() async throws {
    let account = RecordingAccount(shares: [Self.share("myname")])
    let (result, stored) = await Self.resolve(
      ZrokReservedShare(storedToken: "", desiredName: " myname ", keepsReleasedShares: false),
      on: account)
    #expect(result.token == "myname")
    #expect(stored == ["myname"])
  }

  @Test("A stale share is released and forgotten before its replacement is reserved")
  func replacesStaleShare() async throws {
    let account = RecordingAccount(
      shares: [Self.share("old", endpoint: "http://localhost:9999")], reserves: "new")
    let (result, stored) = await Self.resolve(
      ZrokReservedShare(storedToken: "old", desiredName: "", keepsReleasedShares: false),
      on: account)
    #expect(result.token == "new")
    #expect(stored == ["", "new"])
    #expect(
      await account.calls == ["shares someone@mac", "release old", "reserve  proxy"])
  }

  @Test("Keep Reserved Shares leaves the stale share on the account, and still forgets it")
  func keepsStaleShare() async {
    let account = RecordingAccount(shares: [], reserves: "new")
    let (_, stored) = await Self.resolve(
      ZrokReservedShare(storedToken: "old", desiredName: "", keepsReleasedShares: true),
      on: account)
    #expect(stored == ["", "new"])
    #expect(!(await account.calls).contains("release old"))
  }

  @Test("zrok out of reach keeps the stored share rather than reserving a duplicate")
  func unreachableUsesStoredToken() async throws {
    let account = RecordingAccount(shares: nil)
    let (result, stored) = await Self.resolve(
      ZrokReservedShare(storedToken: "abc", desiredName: "", keepsReleasedShares: false),
      on: account)
    #expect(result.token == "abc")
    #expect(stored.isEmpty)
    #expect(await account.calls == ["shares someone@mac"])
  }

  @Test("zrok out of reach with nothing stored is a failure, and reserves nothing")
  func unreachableWithNothingStored() async {
    let account = RecordingAccount(shares: nil)
    let (result, _) = await Self.resolve(
      ZrokReservedShare(storedToken: "", desiredName: "", keepsReleasedShares: false),
      on: account)
    guard case .unreachable = result else {
      Issue.record("expected unreachable, got \(result)")
      return
    }
    #expect(await account.calls == ["shares someone@mac"])
  }

  @Test("A refused reserve is a failure, with the stale share already forgotten")
  func refusedReserve() async {
    let account = RecordingAccount(shares: [], reserves: nil)
    let (result, stored) = await Self.resolve(
      ZrokReservedShare(storedToken: "old", desiredName: "taken", keepsReleasedShares: false),
      on: account)
    guard case .reserveFailed = result else {
      Issue.record("expected reserveFailed, got \(result)")
      return
    }
    #expect(stored == [""])
    #expect(await account.calls.last == "reserve taken proxy")
  }

  @Test("Switching reserving off releases the stored share and forgets it")
  func releaseWhenReservingIsOff() async {
    let account = RecordingAccount(shares: [])
    let stored = StoredTokens()
    await ZrokReservedShare(storedToken: "abc", desiredName: "", keepsReleasedShares: false)
      .release(on: account, store: { await stored.append($0) }, logger: Logger(label: "test"))
    #expect(await account.calls == ["release abc"])
    #expect(await stored.values == [""])

    let none = RecordingAccount(shares: [])
    await ZrokReservedShare(storedToken: "", desiredName: "", keepsReleasedShares: false)
      .release(on: none, store: { await stored.append($0) }, logger: Logger(label: "test"))
    #expect(await none.calls.isEmpty)
  }
}

/// An account whose shares, reserve and release are set by the test, recording each call.
actor RecordingAccount: ZrokShareAccount {
  private let listed: [ZrokShare]?
  private let reserved: String?
  private(set) var calls: [String] = []

  /// - Parameters:
  ///   - shares: what listing answers, or nil to throw.
  ///   - reserves: the token a reserve returns, or nil to throw.
  init(shares: [ZrokShare]?, reserves: String? = "reserved") {
    listed = shares
    reserved = reserves
  }

  func shares(ownedBy identifier: String) async throws -> [ZrokShare] {
    calls.append("shares \(identifier)")
    guard let listed else { throw ZrokError.commandFailed(command: "overview", output: "") }
    return listed
  }

  func reserve(endpoint: String, name: String, backendMode: String) async throws -> String {
    calls.append("reserve \(name) \(backendMode)")
    guard let reserved else { throw ZrokError.commandFailed(command: "reserve", output: "") }
    return reserved
  }

  func release(token: String) async -> Bool {
    calls.append("release \(token)")
    return true
  }
}

extension ZrokReservedShare.Outcome {
  /// The token, or nil for either refusal.
  var token: String? {
    if case .token(let token) = self { return token }
    return nil
  }
}

actor StoredTokens {
  private(set) var values: [String] = []
  func append(_ token: String) { values.append(token) }
}
