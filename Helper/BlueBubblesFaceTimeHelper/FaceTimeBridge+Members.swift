//  FaceTimeBridge+Members
//  Who is in a conversation and who is waiting to be let in: admitting a member, reading the
//  roster against the active-participant sets the hand-off turns on, and the raw-state dump
//  that diagnoses a lobby the properties do not reveal.
//
//  One flow's worth of `FaceTimeBridge`. The static state it reads and writes is declared
//  in `FaceTimeBridge.swift`, beside the enum.

import BBPrivateAPIContract
import Foundation
import HelperShared

extension FaceTimeBridge {

  // MARK: - Members

  static func admit(conversationUUID: String, handle: String) async throws {
    let client = try await ensureClient()
    let waiting = incomingPendingConversation(withGroupUUID: conversationUUID, on: client)
    let active = conversation(withGroupUUID: conversationUUID, on: client)
    guard
      let target = admitTarget(handle: handle, waitingRoom: waiting, activeConversation: active)
    else {
      throw PrivateAPIError.rejectedByMessages(
        reason: "\(handle) is not waiting in \(conversationUUID)"
      )
    }
    try IMCoreRuntime.invoke(
      client, "approvePendingMember:forConversation:", [target.member, target.conversation]
    )
  }

  /// Picks the `(member, conversation)` pair to pass to `approvePendingMember:forConversation:`.
  ///
  /// The waiting room (`incomingPendingConversationsByGroupUUID`) and `pendingMembers` MUST
  /// take priority over `activeConversation`'s `remoteMembers`/`lightweightMembers`. A browser
  /// guest knocking on a link appears in `activeConversation`'s `remoteMembers` and
  /// `lightweightMembers` immediately while `activeConversation.pendingMembers` is empty and
  /// the real pending entry sits in `waitingRoom`. Checking `activeConversation` first matched
  /// that non-pending roster entry and returned without ever approving the lobby request.
  static func admitTarget(
    handle: String,
    waitingRoom: AnyObject?,
    activeConversation: AnyObject?
  ) -> (member: AnyObject, conversation: AnyObject)? {
    let ordered: [(conversation: AnyObject, pendingOnly: Bool)] = [
      waitingRoom.map { ($0, true) },
      activeConversation.map { ($0, true) },
      waitingRoom.map { ($0, false) },
      activeConversation.map { ($0, false) },
    ].compactMap { $0 }

    for candidate in ordered {
      if let member = matchingMember(
        handle: handle, in: candidate.conversation, pendingOnly: candidate.pendingOnly)
      {
        return (member, candidate.conversation)
      }
    }
    return nil
  }

  private static func matchingMember(
    handle: String, in conversation: AnyObject, pendingOnly: Bool
  ) -> AnyObject? {
    let entries = roster(of: conversation).filter { !pendingOnly || $0.declaredPending }
    return entries.first { entry in
      memberHandleValues(entry.object).contains { sameHandle($0, handle) }
    }?.object
  }

  /// Loose handle comparison matching `FaceTimeHandOff.sameHandle`: case-insensitive exact
  /// match, or matching last 10 digits for phone numbers with at least 7 digits.
  static func sameHandle(_ a: String, _ b: String) -> Bool {
    if a.caseInsensitiveCompare(b) == .orderedSame { return true }
    let da = a.filter(\.isNumber)
    let db = b.filter(\.isNumber)
    guard da.count >= 7, db.count >= 7 else { return false }
    return da.suffix(10) == db.suffix(10)
  }

  /// Every member associated with a conversation, tagged with which collection it came from.
  ///
  /// `lightweightMembers` is where a browser joining by LINK lives; it is NOT a subset of
  /// `remoteMembers`, and admitting one means finding it here.
  private static func roster(of conversation: AnyObject) -> [(
    object: AnyObject, declaredPending: Bool
  )] {
    func read(_ selector: String) -> [AnyObject] {
      IMCoreRuntime.readObject(conversation, selector).map(collection) ?? []
    }
    return read("pendingMembers").map { ($0, true) }
      + read("remoteMembers").map { ($0, false) }
      + read("lightweightMembers").map { ($0, false) }
  }

  /// One participant read from `activeRemoteParticipants` / `activeLightweightParticipants`.
  private struct ActiveParticipant {
    let handle: String
    let isLightweight: Bool
  }

  /// Participants ACTUALLY CONNECTED right now.
  ///
  /// This is the distinction the hand-off turns on, and missing it is what killed three live
  /// calls. `remoteMembers`/`lightweightMembers` are the conversation's ROSTER: a browser
  /// lands there the instant it opens the link, while still showing "Waiting to be let in…".
  /// `activeRemoteParticipants`/`activeLightweightParticipants` are who is really in. Reading
  /// roster membership as "joined" made the Mac hand off to somebody who had never been
  /// admitted, and the call died the moment the Mac left.
  private static func activeParticipants(of conversation: AnyObject) -> [ActiveParticipant] {
    let localID = IMCoreRuntime.readInteger(
      conversation, "localParticipantIdentifier", absence: .expected)
    var results: [ActiveParticipant] = []
    for (selector, lightweightCollection) in [
      ("activeRemoteParticipants", false),
      ("activeLightweightParticipants", true),
    ] {
      guard let raw = IMCoreRuntime.readObject(conversation, selector) else { continue }
      for participant in collection(raw) {
        if let localID, localID != 0,
          IMCoreRuntime.readInteger(participant, "identifier", absence: .expected) == localID
        {
          continue
        }
        // An element is a TUHandle, a TUConversationMember, or a participant wrapping
        // one; take whichever spelling answers.
        let direct = IMCoreRuntime.readString(participant, "value", absence: .expected)
        let nested = IMCoreRuntime.readObject(participant, "handle", absence: .expected)
          .flatMap { IMCoreRuntime.readString($0, "value") }
        guard let value = (direct ?? nested), !value.isEmpty else { continue }
        let isLightweight =
          lightweightCollection
          || (IMCoreRuntime.readBool(participant, "isLightweight", absence: .expected) ?? false)
        results.append(ActiveParticipant(handle: value, isLightweight: isLightweight))
      }
    }
    return results
  }

  static func members(conversationUUID: String) async throws -> [FaceTimeMember] {
    let client = try await ensureClient()
    var decoded: [FaceTimeMember] = []

    if let conversation = conversation(withGroupUUID: conversationUUID, on: client) {
      decoded += decodeMembers(of: conversation, in: .call)
    }
    // The LOBBY lives here, not in `conversation.pendingMembers`. The daemon calls
    // `updateIncomingPendingConversationsByGroupUUID:` on the client directly, so this is
    // populated even though no delegate is installed.
    if let waiting = incomingPendingConversation(withGroupUUID: conversationUUID, on: client) {
      decoded += decodeMembers(of: waiting, in: .waitingRoom)
    }

    return mergeMembers(decoded)
  }

  /// De-duplicates roster and waiting-room readings by handle without losing flags.
  ///
  /// A member can appear in several collections at once (`remoteMembers`, `lightweightMembers`,
  /// and `incomingPendingConversationsByGroupUUID`). An active reading wins over a pending one,
  /// and metadata (`isLightweight`, `nickname`, `joinedFromLetMeIn`) is preserved across both
  /// so a waiting-room copy cannot wipe out `isLightweight`.
  static func mergeMembers(_ decoded: [FaceTimeMember]) -> [FaceTimeMember] {
    var merged: [FaceTimeMember] = []
    for member in decoded {
      if let index = merged.firstIndex(where: {
        sameHandle($0.handle.value, member.handle.value)
      }) {
        let existing = merged[index]
        let isActive = existing.isActive || member.isActive
        merged[index] = FaceTimeMember(
          handle: FaceTimeHandle(
            value: existing.handle.value,
            displayName: existing.handle.displayName ?? member.handle.displayName),
          nickname: existing.nickname ?? member.nickname,
          isPending: !isActive,
          isWaitingToBeLetIn: !isActive
            && (existing.isWaitingToBeLetIn || member.isWaitingToBeLetIn),
          joinedFromLetMeIn: existing.joinedFromLetMeIn || member.joinedFromLetMeIn,
          isActive: isActive,
          isLightweight: existing.isLightweight || member.isLightweight
        )
      } else {
        merged.append(member)
      }
    }
    return merged
  }

  /// The conversation as it appears in the daemon's INCOMING PENDING map: people
  /// knocking on this link who have not been let in.
  private static func incomingPendingConversation(
    withGroupUUID uuid: String,
    on client: AnyObject
  ) -> AnyObject? {
    guard
      let map = IMCoreRuntime.readObject(client, "incomingPendingConversationsByGroupUUID")
        as? [AnyHashable: AnyObject]
    else { return nil }
    for (key, conversation) in map {
      let keyString =
        (key as? NSUUID)?.uuidString
        ?? (IMCoreRuntime.readObject(conversation, "groupUUID")
          .flatMap { IMCoreRuntime.readString($0, "UUIDString") })
      if keyString?.caseInsensitiveCompare(uuid) == .orderedSame { return conversation }
    }
    return nil
  }

  /// Raw TelephonyUtilities state for one conversation, as strings.
  ///
  /// Exists because the lobby state cannot be located by reading the properties the
  /// headers suggest: a link-joiner stuck at "Waiting to be let in…" reports
  /// `joinedFromLetMeIn = true` and appears in `remoteMembers`, so every derived flag reads
  /// "already in". Rather than guess again, this dumps what the objects actually say and the
  /// answer gets read off a live call.
  static func debugState(conversationUUID: String) async throws -> [String: String] {
    let client = try await ensureClient()
    var out: [String: String] = [:]
    // The `try?`s below stay: this is a diagnostic dump, and each probe that fails is
    // written into the dump it returns as "nil", which is where the reader looks.

    let byGroup = (try? IMCoreRuntime.send(client, "conversationsByGroupUUID"))
    out["conversationsByGroupUUID"] = byGroup.map { String(describing: $0) } ?? "nil"
    let pendingMap = (try? IMCoreRuntime.send(client, "incomingPendingConversationsByGroupUUID"))
    out["incomingPendingConversationsByGroupUUID"] =
      pendingMap.map { String(describing: $0) } ?? "nil"

    // Link sources, so a link that cannot be invalidated can be explained rather than
    // reported as "nothing to do".
    out["activatedConversationLinks"] =
      (try? IMCoreRuntime.send(client, "activatedConversationLinks"))
      .map { String(describing: $0) } ?? "nil"
    let activeLinks = await CompletionBridge.call(
      client, "getActiveLinksWithCreatedOnly:completionHandler:",
      leading: [NSNumber(value: false)], shape: .object)
    out["getActiveLinks(createdOnly:false)"] =
      activeLinks.object.map { String(describing: $0) } ?? "nil"

    if let conversation = conversation(withGroupUUID: conversationUUID, on: client) {
      out["conversation"] = String(describing: conversation)
      // The active-participant sets are the ones the hand-off decision rests on. Dumped
      // so what TelephonyUtilities exposes on this OS is verifiable rather than assumed.
      for (label, selector) in [
        ("pendingMembers", "pendingMembers"),
        ("remoteMembers", "remoteMembers"),
        ("lightweightMembers", "lightweightMembers"),
        ("activeRemoteParticipants", "activeRemoteParticipants"),
        (
          "activeLightweightParticipants",
          "activeLightweightParticipants"
        ),
        ("localMember", "localMember"),
      ] {
        let value = (try? IMCoreRuntime.send(conversation, selector))
        out[label] = value.map { String(describing: $0) } ?? "nil"
      }
    } else {
      out["conversation"] = "NOT FOUND for \(conversationUUID)"
    }
    return out
  }

  // MARK: - Reading conversations/members

  /// The active conversations keyed by group UUID.
  ///
  /// Read from `conversationsByGroupUUID` on the XPC client, NOT `activeConversations`,
  /// which is a `TUConversationManager` accessor and is absent on the XPC client (verified
  /// against the runtime; the ObjC helper's ktool header put it on the wrong class). The
  /// dictionary is only populated once the client has fetched initial state, which is the
  /// whole reason `ensureClient()` awaits that before any read.
  private static func conversationsByGroupUUID(on client: AnyObject) -> [AnyHashable: AnyObject] {
    (IMCoreRuntime.readObject(client, "conversationsByGroupUUID") as? [AnyHashable: AnyObject])
      ?? [:]
  }

  private static func conversation(withGroupUUID uuid: String, on client: AnyObject) -> AnyObject? {
    let byGroup = conversationsByGroupUUID(on: client)
    // The keys are NSUUIDs; match case-insensitively on the string form so a caller can
    // pass either casing.
    for (key, conversation) in byGroup {
      let keyString =
        (key as? NSUUID)?.uuidString
        ?? (IMCoreRuntime.readObject(conversation, "groupUUID")
          .flatMap { IMCoreRuntime.readString($0, "UUIDString") })
      if keyString?.caseInsensitiveCompare(uuid) == .orderedSame { return conversation }
    }
    return nil
  }

  /// Where a roster was read from. Everyone in the waiting room is pending, whatever the
  /// roster says about them.
  enum RosterSource {
    case call
    case waitingRoom
  }

  static func decodeMembers(
    of conversation: AnyObject, in source: RosterSource
  ) -> [FaceTimeMember] {
    let forcePending = source == .waitingRoom
    let active = forcePending ? [] : activeParticipants(of: conversation)
    var matchedActive: [String] = []

    var members: [FaceTimeMember] = roster(of: conversation).compactMap { entry in
      let allValues = memberHandleValues(entry.object)
      guard let value = allValues.first else { return nil }
      // Match any handle on the member against any active participant using loose handle
      // comparison, so a phone format difference or secondary alias still reads as active.
      // Never fall back to `!declaredPending` when active sets are empty/nil: un-admitted
      // link guests sit in `remoteMembers`/`lightweightMembers` while still in the lobby.
      let matchingActive = active.first { participant in
        allValues.contains { sameHandle($0, participant.handle) }
      }
      if let matchingActive { matchedActive.append(matchingActive.handle) }
      let joined = matchingActive != nil
      let knocked = IMCoreRuntime.readObject(entry.object, "dateReceivedLetMeIn") != nil
      return FaceTimeMember(
        handle: FaceTimeHandle(value: value),
        nickname: IMCoreRuntime.readString(entry.object, "nickname"),
        isPending: forcePending || !joined,
        isWaitingToBeLetIn: (forcePending || !joined) && (knocked || entry.declaredPending),
        joinedFromLetMeIn: IMCoreRuntime.readBool(entry.object, "joinedFromLetMeIn") ?? false,
        isActive: joined && !forcePending,
        isLightweight: (IMCoreRuntime.readBool(entry.object, "isLightweightMember") ?? false)
          || (matchingActive?.isLightweight ?? false)
      )
    }

    // Include active remote participants that did not appear on the member roster (for
    // example another Apple device on the same Apple ID joining the link).
    for participant in active
    where !matchedActive.contains(where: { sameHandle($0, participant.handle) }) {
      members.append(
        FaceTimeMember(
          handle: FaceTimeHandle(value: participant.handle),
          isPending: false,
          isActive: true,
          isLightweight: participant.isLightweight
        )
      )
    }
    return members
  }

  private static func memberHandleValue(_ member: AnyObject) -> String? {
    guard let handle = IMCoreRuntime.readObject(member, "handle") else { return nil }
    return IMCoreRuntime.readString(handle, "value").flatMap { $0.isEmpty ? nil : $0 }
  }

  /// Every non-empty handle value on a `TUConversationMember`: primary `handle` first, then
  /// any additional addresses in `handles`.
  private static func memberHandleValues(_ member: AnyObject) -> [String] {
    var values: [String] = []
    if let primary = memberHandleValue(member) { values.append(primary) }
    if let raw = IMCoreRuntime.readObject(member, "handles", absence: .expected) {
      for item in collection(raw) {
        if let value = IMCoreRuntime.readString(item, "value", absence: .expected),
          !value.isEmpty,
          !values.contains(where: { $0.caseInsensitiveCompare(value) == .orderedSame })
        {
          values.append(value)
        }
      }
    }
    return values
  }
}
