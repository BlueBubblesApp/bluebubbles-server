//  HandleInterface
//  Handle operations: the addresses on the other end of a conversation.

import BBCore
import BBIMessage
import BBIMessageModel
import BBPrivateAPIContract
import BBSerialization
import Foundation
import Logging

package struct HandleInterface: MessagesBackedInterface {

  private let handleReads: HandleReads
  let chatReads: ChatReads
  private let countReads: CountReads
  /// The roles this interface calls, and no more.
  package typealias Helper = any HandleAvailability

  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>

  package init(
    chatDatabase: ChatDatabase,
    privateAPI: Helper? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.handle")
  ) {
    self.handleReads = chatDatabase.handleReads
    self.chatReads = chatDatabase.chatReads
    self.countReads = chatDatabase.countReads
    self.door = MessagesDoor(privateAPI, logger: logger)
  }

  /// The largest page a handle query answers.
  ///
  /// The reference's handle validator refuses a `limit` outside 1…1000
  /// (`limit: "numeric|min:1|max:1000"`). The same range is also applied here by folding the
  /// request into it, as every paged read does (see `Page`), so a value that reaches this
  /// layer without passing the validator still cannot reach `LIMIT ?` negative or a million.
  package static let maximumPageSize = Page.maximumLimit

  /// `limit` and `offset` folded into the range the query will actually run with. The
  /// handler echoes THESE in its metadata, so a client that asked for more sees what it got.
  package static func clampedPage(limit: Int, offset: Int) -> Page {
    Page(limit: limit, offset: offset, maximumLimit: maximumPageSize)
  }

  /// The `POST /handle/query` listing.
  ///
  /// - Parameters:
  ///   - address: the reference's `address` filter. A handle table has one row per address,
  ///     so this answers at most one — but it stays a LISTING rather than becoming
  ///     `find(address:)`, because the route's response is an array with paging metadata and
  ///     a client sending an address still reads `data[0]`.
  ///   - chats: `with: ["chats"]`. The projection carries nil when it was not asked for,
  ///     which is distinct from an empty array; see `HandleProjection`.
  package func query(
    limit: Int = 1000, offset: Int = 0, address: String? = nil, chats: HandleChats = .omitted
  ) async throws -> [HandleProjection] {
    if let address, !address.isEmpty {
      // Paging a one-row answer: an offset past it is an empty page, which is what any
      // other filtered listing does.
      guard offset == 0, let match = try await find(address: address, chats: chats)
      else { return [] }
      return [match]
    }
    let page = Self.clampedPage(limit: limit, offset: offset)
    let rows = try await handleReads.handles(limit: page.limit, offset: page.offset)
    guard chats == .included else { return rows.map { HandleProjection(row: $0, chats: nil) } }
    var results: [HandleProjection] = []
    for row in rows {
      results.append(
        HandleProjection(row: row, chats: try await chatReads.chats(forHandleRowID: row.rowID)))
    }
    return results
  }

  /// How many rows the listing above would return, under the same filter.
  package func count(address: String?) async throws -> Int {
    guard let address, !address.isEmpty else { return try await count() }
    return try await handleReads.handle(address: address) == nil ? 0 : 1
  }

  package func count() async throws -> Int {
    try await countReads.handleCount()
  }

  /// A handle and, when they were asked for, the chats it belongs to.
  package struct HandleProjection: Sendable {
    package let row: HandleRow
    /// Nil when the caller did not ask for them, which is DISTINCT from an empty array:
    /// a handle that genuinely belongs to no chat. The wire format omits the key entirely
    /// in the first case and emits `[]` in the second, so collapsing the two into one
    /// empty array would change the response.
    package let chats: [ChatRow]?
  }

  package func find(
    address: String, chats: HandleChats = .omitted
  ) async throws -> HandleProjection? {
    guard let handle = try await handleReads.handle(address: address) else { return nil }
    return HandleProjection(
      row: handle,
      chats: chats == .included ? try await chatReads.chats(forHandleRowID: handle.rowID) : nil
    )
  }

  package func serialize(_ projection: HandleProjection) -> JSONValue {
    let object = HandleSerializer.serialize(projection.row)
    guard let chats = projection.chats else { return object }
    return object.merging([
      "chats": .array(chats.map { ChatSerializer.serialize($0, participants: .omitted) })
    ])
  }

  /// Whether an address can be reached on a service.
  ///
  /// Needs the Private API: availability is a live lookup against Apple's IDS, not
  /// anything chat.db records. A handle row proves someone was reachable once, which is a
  /// different question, and the one clients keep mistaking for this one.
  package func availability(address: String, service: HandleService) async throws -> Bool {
    try requireHelper(for: "checking address availability")
    return try await withMessages(for: "checking address availability") { api in
      switch service {
      case .iMessage: try await api.checkIMessageAvailability(address: address)
      case .faceTime: try await api.checkFaceTimeAvailability(address: address)
      }
    }
  }

  /// The contact's Focus state, as the wire value the helper chose: `FocusStatus` is the one
  /// place that decides it, and this passes it through.
  package func focusStatus(address: String) async throws -> String {
    try requireHelper(for: "reading Focus status")
    return try await withMessages(for: "reading Focus status") { api in
      try await api.checkFocusStatus(address: address)
    }
  }
}

package enum HandleService: String, Sendable {
  case iMessage
  case faceTime
}

/// Whether a handle read carries the handle's chats (`with: ["chats"]`). Omitted, the
/// projection's `chats` is nil, which the wire keeps apart from an empty list.
package enum HandleChats: Sendable, Equatable {
  case omitted
  case included

  package init(requested: Bool) { self = requested ? .included : .omitted }
}
