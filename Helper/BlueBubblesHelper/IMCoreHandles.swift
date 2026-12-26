//  IMCoreHandles
//  Who a message is with: handles, the accounts they belong to, and a chat's history.
//
//  See `IMCoreChats.swift` for why these wrappers exist and how selectors are sourced.

import BBPrivateAPIContract
import CoreGraphics
import Foundation
import HelperShared
import ObjectiveC.runtime

struct IMHandle {
  let object: AnyObject
  init(_ object: AnyObject) { self.object = object }
}

/// `IMAccountController`: the signed-in accounts.
enum IMAccountController {

  /// The active iMessage account's handle for an address.
  ///
  /// ObjC: `[[[IMAccountController sharedInstance] activeIMessageAccount] imHandleWithID:]`.
  /// Nil means the address is not reachable on iMessage, which is a normal answer rather
  /// than a failure.
  /// Resolves an address to a handle ON THE REQUESTED SERVICE.
  ///
  /// The service is not cosmetic. iMessage and SMS are separate accounts with separate
  /// handle namespaces, and resolving an SMS address through the iMessage account returns
  /// either nothing or an iMessage handle for a number that is not on iMessage, so a chat
  /// created from it is an iMessage chat that will never deliver. The shipping helper
  /// branches on the service for exactly this reason.
  static func handle(for address: String, service: String = "iMessage") throws -> IMHandle? {
    let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMAccountController")
    let accessor =
      service.caseInsensitiveCompare("iMessage") == .orderedSame
      ? "activeIMessageAccount"
      : "activeSMSAccount"

    guard let account = try IMCoreRuntime.send(controller, accessor) else { return nil }
    guard let handle = try IMCoreRuntime.send(account, "imHandleWithID:", address) else {
      return nil
    }
    return IMHandle(handle)
  }

  /// This Mac's OWN handle on the active iMessage account: who a share is "from".
  ///
  /// `-[IMAccount loginIMHandle]`, read from the runtime on macOS 26.5.2. Distinct from
  /// `handle(for:)` above, which resolves somebody ELSE's address through an account.
  ///
  /// Optional rather than throwing: every caller so far treats "signed out, so there is no
  /// local handle" as a reason to pass nil rather than to fail, and IMCore's own
  /// nickname-sharing path declares the argument `id` and forwards it without messaging it.
  static func loginHandle(service: String = "iMessage") -> AnyObject? {
    guard
      let controller = IMCoreRuntime.readSharedInstance(ofClass: "IMAccountController")
    else { return nil }
    let accessor =
      service.caseInsensitiveCompare("iMessage") == .orderedSame
      ? "activeIMessageAccount"
      : "activeSMSAccount"
    guard let account = IMCoreRuntime.readObject(controller, accessor) else { return nil }
    return IMCoreRuntime.readObject(account, "loginIMHandle")
  }
}

/// Errors raised from the wrappers, in the contract's vocabulary.
/// Loading a message back out of IMCore by GUID.
///
/// Editing and retracting both operate on a message ITEM, not on a GUID, so every one of
/// those paths has to resolve one first, and the resolution is asynchronous. The completion
/// block fires on an internal queue, which is why this bridges to `async` rather than
/// spinning the run loop: blocking the main thread here would freeze Messages' UI for the
/// duration, and IMCore may well need the main thread to deliver the result at all.
///
/// `@MainActor` for the same reason `IMCoreBridge` is: under Swift 6.1, a `nonisolated async`
/// method hops off the caller's main actor onto the cooperative thread pool before calling
/// `IMChatHistoryController` and `_newChatItems`, where IMCore asserts the main queue.
@MainActor
enum IMChatHistory {

  /// Loads the `IMMessage` for a GUID.
  ///
  /// `loadMessageWithGUID:` (the reference's loader) rather than
  /// `loadMessageItemWithGUID:`. Callers that need the item take `._imMessageItem` off it,
  /// which is what every downstream selector actually wants.
  static func message(guid: String) async throws -> AnyObject {
    try await load(guid: guid, selector: "loadMessageWithGUID:completionBlock:")
  }

  /// The chat item for one part of a message.
  ///
  /// Positional within `_newChatItems`, matching the reference: `objectAtIndex:partIndex`.
  /// An earlier pass matched on each item's own `index` property, which is a different
  /// thing once a part has been retracted.
  ///
  /// A photo gallery is the exception: it is ONE item whose real parts hang off
  /// `aggregateAttachmentParts`, and the reference detects it by the index running past
  /// the array, which is exactly when a gallery is the only thing it can be.
  static func messagePartChatItem(guid: String, partIndex: Int) async throws -> AnyObject {
    let list: [AnyObject]
    switch try chatItems(of: try await message(guid: guid)) {
    case .single(let item): return item
    case .list(let items): list = items
    }

    // The LOWER bound, which the check below does not cover: it guards the end of the list
    // and lets a negative index fall straight through to `list[partIndex]`, which is an
    // out-of-bounds read inside Messages.app rather than an error anybody sees. Refused the
    // same way the upper bound is, so the server gets a message naming the field.
    guard partIndex >= 0 else {
      throw PrivateAPIError.invalidRequest("part index \(partIndex) is negative")
    }

    if partIndex > list.count - 1 {
      guard
        let aggregateClass = IMCoreRuntime.lookUpClass(
          "IMAggregateAttachmentMessagePartChatItem"
        ), let first = list.first, first.isKind(of: aggregateClass)
      else {
        throw PrivateAPIError.invalidRequest(
          "part index \(partIndex) is past the end of a \(list.count)-part message"
        )
      }
      let parts = IMCoreRuntime.readObjects(first, "aggregateAttachmentParts")
      guard partIndex < parts.count else {
        throw PrivateAPIError.invalidRequest(
          "part index \(partIndex) is past the end of the gallery"
        )
      }
      return parts[partIndex]
    }
    return list[partIndex]
  }

  /// What `_newChatItems` answered for a loaded message.
  ///
  /// Two shapes, and they are not guessable: a message with one part returns the item
  /// BARE, a multipart one returns an array. Kept as two cases rather than flattened,
  /// because `messagePartChatItem` treats a bare item as the answer for any index, which is
  /// the reference's behavior; `all` is for the callers that want every item either way.
  enum ChatItems {
    case single(AnyObject)
    case list([AnyObject])

    var all: [AnyObject] {
      switch self {
      case .single(let item): [item]
      case .list(let items): items
      }
    }
  }

  /// The chat items of a loaded message or message item: the prologue every per-part
  /// operation (a reply, a tapback, an unsend, a delete, a notify, a balloon's media) opens
  /// with.
  ///
  /// `_newChatItems` lives on the message ITEM, so a loaded `IMMessage` is first taken to
  /// its `_imMessageItem`; an item that is already one has no such accessor and is used as
  /// it is. One prologue, so the same miss is refused with the same sentence on every path.
  static func chatItems(of loaded: AnyObject) throws -> ChatItems {
    // Optional on the accessor only: an item that is already one has no `_imMessageItem`,
    // and that is the case the fallback is for. `_newChatItems` is not optional: without it
    // no part of any message can be reached, so a missing selector propagates and the
    // boundary reports it as `unavailableOnThisOS`, which every reply, tapback, unsend and
    // edit then says, rather than a refusal that reads as worth trying again.
    let item = IMCoreRuntime.readObject(loaded, "_imMessageItem", absence: .expected) ?? loaded
    guard let items = try IMCoreRuntime.send(item, "_newChatItems") else {
      throw PrivateAPIError.rejectedByMessages(reason: "that message exposes no chat items")
    }
    if let list = items as? [AnyObject] { return .list(list) }
    return .single(items)
  }

  static func messageItem(guid: String) async throws -> AnyObject {
    try await load(guid: guid, selector: "loadMessageItemWithGUID:completionBlock:")
  }

  private static func load(guid: String, selector: String) async throws -> AnyObject {
    let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMChatHistoryController")

    // `^(IMMessage *message)`: one object, the loaded message or item, or nil for a GUID
    // IMCore does not hold. IMCore has been observed calling a completion block more than
    // once for a single query, and a missing selector or timeout is NOT "message not found":
    // `CompletionBridge.start` lets a missing selector surface as `IMCoreLookupError` (which
    // the boundary reports as `unavailableOnThisOS`) and a timeout surface as `timedOut`.
    //
    // BOUNDED. This site matters most: `IMChatHistoryController.load` sits on the path of
    // every reply, tapback, sticker, edit, unsend and delete, so an unbounded wait on a
    // completion that never fires strands the request task and leaks the retained IMCore
    // objects and the heap block for the life of the process. Twenty seconds, matching every
    // other completion site in the helper.
    let pending = try CompletionBridge.start(
      controller, selector, leading: [guid], shape: .object)
    let reply = await pending.wait(timeout: .seconds(20))
    switch reply.outcome {
    case .completed:
      guard let loaded = reply.object else {
        throw PrivateAPIError.notFound("Messages has no message with GUID \(guid)")
      }
      return loaded
    case .timedOut:
      throw PrivateAPIError.timedOut(method: selector)
    case .failed(let error):
      throw error
    }
  }
}

/// Asynchronous IMCore queries that answer through a completion block.
///
/// Both of these force a FRESH lookup rather than reading a cached value, and that is the
/// point: an earlier pass of this port read `IMHandle.IDStatus` directly and got `false` for
/// a real iMessage address, because the cached status is 0 (UNKNOWN) until something asks
/// IDS. A client seeing that sends the message as SMS.
