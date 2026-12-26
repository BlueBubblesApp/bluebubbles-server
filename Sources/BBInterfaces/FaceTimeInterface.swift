//  FaceTimeInterface
//  What each FaceTime operation MEANS, independent of how it was asked for.
//
//  Three flows (docs/headers/FACETIME.md):
//    A. Mint a link, hand it back.                          → `mintLink`
//    B. Dial the person, hand back a link.                  → `placeCall`
//    C. Answer an incoming call, hand back a link, drop.    → `handOff`, and `answer`
//
//  The hand-off (admit joiners, leave once a client has really joined) is
//  `FaceTimeHandOff`, owned by `FaceTimeCoordinator`. This interface starts it and answers.
//
//  Built PER CALL by the composition root, because the helper connects and drops while the
//  server runs; the coordinator and its link ledger are the long-lived half and are shared.
//  The setting gates (`enable_ft_private_api`, `facetime_outgoing_calls`) stay in the
//  handlers: they are refusals with an HTTP spelling, and the app is not refused by its own
//  switch.

import BBCore
import BBFaceTime
import BBLicenseModel
import BBPrivateAPIContract
import BBSystem
import Foundation
import Logging

package struct FaceTimeInterface: MessagesBackedInterface {

  /// FaceTime's role, which is also what `beginHandOff` hands the watcher that polls members
  /// and leaves the call, plus the one Messages question a dial asks first: whether the
  /// address can be reached on FaceTime at all.
  package typealias Helper = any FaceTimeControl & HandleAvailability

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  let logger: Logger
  private let coordinator: FaceTimeCoordinator
  /// The macOS call log, opened on first use, or nil when it cannot be. A function so that
  /// building this interface per call does not open the log for an operation that never
  /// reads it.
  private let callHistory: @Sendable () async -> CallHistoryRepository?

  /// - Parameters:
  ///   - callHistory: the call log `recents(limit:offset:faceTimeOnly:)` reads; nil (the
  ///     default) when it cannot be opened, which answers every page empty.
  package init(
    subscription: SubscriptionGate,
    coordinator: FaceTimeCoordinator,
    privateAPI: Helper?,
    callHistory: @escaping @Sendable () async -> CallHistoryRepository? = { nil },
    logger: Logger = Logger(label: "bluebubbles.interface.facetime")
  ) {
    self.subscription = subscription
    self.coordinator = coordinator
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.callHistory = callHistory
    self.logger = logger
  }

  /// Recent calls, newest first: the one FaceTime read that needs no helper, because FaceTime
  /// writes the call log whether or not anything is injected into it.
  ///
  /// A Mac with no readable call log (one that has never placed a call, or a server without
  /// Full Disk Access) answers an empty page rather than a refusal: a 500 there is one a
  /// client cannot tell from a broken server, and there is nothing it could do about it.
  ///
  /// - Parameter faceTimeOnly: false includes carrier phone calls, which the log keeps in
  ///   the same table.
  package func recents(limit: Int, offset: Int, faceTimeOnly: Bool) async throws -> [CallRecord] {
    try await subscription.require(.faceTime)
    guard let history = await callHistory() else { return [] }
    return try await history.recents(
      limit: limit, offset: offset, services: faceTimeOnly ? .faceTimeOnly : .all)
  }

  /// What `placeCall` produced: the call that is now ringing, and the link minted for it.
  ///
  /// `link` is nil when the call went through and the link did not. The call is LIVE either
  /// way, and the caller decides how to say so: the HTTP projection is an error that carries
  /// the call, so a client can retry the link or hang up deliberately.
  package struct PlacedCall: Sendable {
    package let call: FaceTimeCall
    package let link: FaceTimeLink?
  }

  // MARK: - Flow A: links

  /// Whether FaceTime's helper is connected, so a link can be made now.
  package func canMakeLinks() async -> Bool { await door.isConnected(to: .faceTime) }

  /// Mints a link for a new conversation and records it in the ledger, so cleanup can find it.
  ///
  /// `invitedAddresses` pre-invites those people onto the link. There is NO media option,
  /// deliberately: a `TUConversationLink` carries no media type; whoever joins picks their
  /// own camera. Choosing audio vs video is a property of placing a CALL, so it lives on
  /// `placeCall`.
  package func mintLink(invitedAddresses: [String] = []) async throws -> FaceTimeLink {
    try await subscription.require(.faceTime)
    return try await newLink(inviting: invitedAddresses)
  }

  private func newLink(inviting invitedAddresses: [String]) async throws -> FaceTimeLink {
    try requireHelper(for: "creating a FaceTime link")
    let link = try await withMessages(for: "creating a FaceTime link") { api in
      try await api.generateFaceTimeLink(invitedAddresses: invitedAddresses)
    }
    await coordinator.links.record(url: link.url, groupUUID: link.groupUUID)
    return link
  }

  /// Invalidates active links and returns the URLs it invalidated. `urls` nil means every
  /// link the server minted: the cleanup path.
  package func invalidateLinks(urls: [String]?) async throws -> [String] {
    try await subscription.require(.faceTime)
    try requireHelper(for: "invalidating FaceTime links")
    return try await withMessages(for: "invalidating FaceTime links") { api in
      try await api.invalidateFaceTimeLinks(urls: urls)
    }
  }

  // MARK: - Flow B: an outgoing call

  /// Dials `addresses` and mints a link for the call.
  ///
  /// ALWAYS dials: deliberately not switchable. Branching on a server-side mode whose other
  /// value minted a bare link instead would mean the same request either rang somebody or did
  /// not, depending on configuration the client cannot see. A caller that wants a bare link
  /// asks `mintLink`.
  package func placeCall(addresses: [String], video: Bool) async throws -> PlacedCall {
    try await subscription.require(.faceTime)
    try requireHelper(for: "starting a FaceTime call")
    guard !addresses.isEmpty else {
      throw InterfaceError.invalidRequest("`address` is required to place a call")
    }

    // PRE-FLIGHT. Dialing an address that is not FaceTime-capable does not fail: a
    // `TUCall` is created and reports `outgoing`, so the API answered "the call was
    // placed" while FaceTime.app quietly put up "…is not available for FaceTime" and no
    // conversation ever formed. Checked here so the honest error arrives BEFORE a phantom
    // call exists.
    try await Self.requireFaceTimeCapable(
      addresses,
      isAvailable: { address in
        try await withMessages(for: "starting a FaceTime call") { api in
          try await api.checkFaceTimeAvailability(address: address)
        }
      },
      logger: logger
    )

    let call = try await withMessages(for: "starting a FaceTime call") { api in
      try await api.dialFaceTime(FaceTimeStartRequest(addresses: addresses, video: video))
    }

    // Mint the link, but do NOT let a link failure strand the Mac.
    //
    // The moment the dial returns, the Mac is a live participant in a call it placed.
    // Arming the hand-off watcher only AFTER a successful link meant any failure in between
    // left the Mac sitting in the call indefinitely: observed on a live call, where the
    // callee answered and the Mac never left. So the watcher is armed off the CALL, and the
    // link is reported separately.
    let link: FaceTimeLink?
    do {
      link = try await withMessages(for: "starting a FaceTime call") { api in
        try await api.generateFaceTimeLinkForCall(callUUID: call.callUUID)
      }
    } catch {
      link = nil
      logger.warning(
        "The FaceTime call was placed but no link could be minted for it",
        metadata: [
          "call": .string(call.callUUID),
          "error": .string(Redaction.error(error)),
        ])
    }
    if let link {
      await coordinator.links.record(url: link.url, groupUUID: link.groupUUID)
    }

    if let group = link?.groupUUID ?? call.groupUUID {
      // Owned by the coordinator, which marks the call so cleanup never hangs up on a
      // hand-off that is still running, and cancels it if the Private API goes away. The
      // one place the helper leaves this interface: the hand-off outlives the request, so it
      // is handed over inside the door rather than called through it.
      try await withMessages(for: "starting a FaceTime call") { api in
        await coordinator.beginHandOff(
          api: api, callUUID: call.callUUID, conversationUUID: group,
          dialedAddresses: addresses
        )
      }
    }
    return PlacedCall(call: call, link: link)
  }

  /// Refuses addresses FaceTime cannot call, before a call object exists.
  ///
  /// An UNVERIFIABLE address is allowed through. The check runs through the Messages helper,
  /// so on a server with only the FaceTime helper injected it cannot answer, and refusing
  /// every call because the check is unavailable would be worse than the confusing error
  /// this exists to prevent. Only a definite "not available" blocks.
  ///
  /// Takes the availability CHECK rather than the whole API, so the rule (including the
  /// "unverifiable passes through" branch, which is the one that matters and the easiest to
  /// get wrong) is testable without stubbing sixty unrelated methods.
  static func requireFaceTimeCapable(
    _ addresses: [String],
    isAvailable: (String) async throws -> Bool,
    logger: Logger
  ) async throws {
    var unavailable: [String] = []
    for address in addresses {
      do {
        if try await isAvailable(address) == false {
          unavailable.append(address)
        }
      } catch {
        logger.debug(
          "Could not verify FaceTime availability; dialing anyway",
          metadata: [
            "address": .string(Redaction.address(address)),
            "error": .string(Redaction.error(error)),
          ])
      }
    }
    guard unavailable.isEmpty else {
      throw InterfaceError.invalidRequest(
        "Not reachable on FaceTime: \(unavailable.joined(separator: ", ")). "
          + "FaceTime rejects the call without ringing, so no call was placed."
      )
    }
  }

  // MARK: - Flow C: an incoming call

  /// Answers a ringing call, mints a link, and starts the hand-off: admit joiners and drop
  /// the Mac once someone actually has, never on a timer alone.
  ///
  /// Returns as soon as the link exists, so the caller can join immediately; the hand-off
  /// runs under the coordinator.
  package func handOff(callUUID: String) async throws -> FaceTimeLink {
    try await subscription.require(.faceTime)
    return try await answerAndHandOff(callUUID: callUUID, feature: "handing off a FaceTime call")
  }

  /// Answers a ringing call, mints a join link, records it in the ledger, and arms the
  /// hand-off watcher so the Mac admits the joining client, stays muted, and leaves once
  /// the client has joined.
  ///
  /// Shared by v2 `handOff` and v1 `answer`: the v1 route keeps its frozen wire shape and
  /// free access while running the hand-off that clients rely on when opening the link.
  private func answerAndHandOff(callUUID: String, feature: String) async throws -> FaceTimeLink {
    try requireHelper(for: feature)
    try await withMessages(for: feature) { api in
      try await api.answerFaceTimeCall(callUUID: callUUID)
    }

    let link: FaceTimeLink
    do {
      link = try await withMessages(for: feature) { api in
        try await api.generateFaceTimeLinkForCall(callUUID: callUUID)
      }
    } catch {
      await armHandOffIfPossible(callUUID: callUUID, preferredGroup: nil, feature: feature)
      throw error
    }

    await coordinator.links.record(url: link.url, groupUUID: link.groupUUID)
    await armHandOffIfPossible(
      callUUID: callUUID, preferredGroup: link.groupUUID, feature: feature)
    return link
  }

  private func armHandOffIfPossible(
    callUUID: String, preferredGroup: String?, feature: String
  ) async {
    do {
      try await withMessages(for: feature) { api in
        var group = preferredGroup
        if group == nil {
          // `try?`: fallback lookup when `TUConversationLink.groupUUID` is absent.
          group =
            (try? await api.faceTimeActiveCalls())?
            .first { $0.callUUID.caseInsensitiveCompare(callUUID) == .orderedSame }?
            .groupUUID
        }
        guard let group else { return }
        await coordinator.beginHandOff(api: api, callUUID: callUUID, conversationUUID: group)
      }
    } catch {
      logger.debug(
        "Could not start FaceTime hand-off watcher after answering",
        metadata: ["call": .string(callUUID), "error": .string(Redaction.error(error))])
    }
  }

  /// Hangs up the Mac's side of a call.
  package func leave(callUUID: String) async throws {
    try await subscription.require(.faceTime)
    try await hangUp(callUUID: callUUID)
  }

  private func hangUp(callUUID: String) async throws {
    try requireHelper(for: "leaving a FaceTime call")
    try await withMessages(for: "leaving a FaceTime call") { api in
      try await api.leaveFaceTimeCall(callUUID: callUUID)
    }
  }

  // MARK: - What v1 has

  /// The three things the v1 routes do, which no license is ever asked for: a shipped client
  /// calls them and has no notion of a 402. Named apart, so that free is what a caller chose
  /// rather than a check it forgot. Only the v1 handlers use it.
  package var v1: V1 { V1(faceTime: self) }

  package struct V1: Sendable {
    fileprivate let faceTime: FaceTimeInterface

    /// Mints a bare link.
    package func newSession() async throws -> FaceTimeLink {
      try await faceTime.newLink(inviting: [])
    }

    /// Answers a ringing call, mints a link for it, and starts the hand-off watcher so the
    /// Mac admits the joining client and leaves once they are in.
    package func answer(callUUID: String) async throws -> FaceTimeLink {
      try await faceTime.answerAndHandOff(
        callUUID: callUUID, feature: "answering a FaceTime call")
    }

    /// Hangs up the Mac's side of a call.
    package func leave(callUUID: String) async throws {
      try await faceTime.hangUp(callUUID: callUUID)
    }
  }

  // MARK: - Conversations

  /// Admits someone knocking at a conversation's waiting room.
  package func admit(conversationUUID: String, address: String) async throws {
    try await subscription.require(.faceTime)
    try requireHelper(for: "admitting a FaceTime participant")
    try await withMessages(for: "admitting a FaceTime participant") { api in
      try await api.admitFaceTimeParticipant(conversationUUID: conversationUUID, handle: address)
    }
  }

  /// Who is in a conversation, and who is knocking.
  package func members(conversationUUID: String) async throws -> [FaceTimeMember] {
    try await subscription.require(.faceTime)
    try requireHelper(for: "reading FaceTime members")
    return try await withMessages(for: "reading FaceTime members") { api in
      try await api.faceTimeMembers(conversationUUID: conversationUUID)
    }
  }

  /// Clears every link the server minted and any call the Mac is stuck in. "Clear them
  /// now", not "clear the old ones": the coordinator's periodic pass is the other mode.
  package func cleanUp() async throws -> FaceTimeCoordinator.CleanupResult {
    try await subscription.require(.faceTime)
    try requireHelper(for: "cleaning up FaceTime state")
    return await coordinator.cleanUp(.all)
  }

  // MARK: - Diagnostics

  /// Raw TelephonyUtilities state for a conversation. A diagnostic, not a product API.
  package func debugState(conversationUUID: String) async throws -> [String: String] {
    try await subscription.require(.faceTime)
    try requireHelper(for: "reading FaceTime debug state")
    return try await withMessages(for: "reading FaceTime debug state") { api in
      try await api.faceTimeDebugState(conversationUUID: conversationUUID)
    }
  }

  /// What FaceTime.app is showing on screen.
  package func windows() async throws -> [String] {
    try await subscription.require(.faceTime)
    try requireHelper(for: "inspecting FaceTime windows")
    return try await withMessages(for: "inspecting FaceTime windows") { api in
      try await api.faceTimeWindows()
    }
  }

  /// Cancels a blocking alert in FaceTime.app and reports how many were dismissed.
  package func dismissAlert() async throws -> Int {
    try await subscription.require(.faceTime)
    try requireHelper(for: "dismissing a FaceTime alert")
    return try await withMessages(for: "dismissing a FaceTime alert") { api in
      try await api.dismissFaceTimeAlert()
    }
  }
}
