//  MCPCursor
//  Where the next page of a listing starts, as an opaque string the model passes back.
//
//  MCP has no session, so a page boundary cannot be remembered on the server: it travels in
//  the result and comes back as an argument. A cursor here is an offset and, for messages,
//  an ANCHOR: the timestamp of the newest row on the first page. Every later page reads
//  "at or before the anchor, skipping this many", so a message that arrives while an
//  assistant is paging moves nothing. An offset alone would count from the newest message
//  each time, and every arrival would repeat a row on the next page.
//
//  Opaque on purpose: a cursor that reads as an offset invites a model to write one.

import BBCore
import Foundation

struct MCPCursor: Sendable, Equatable {
  /// The newest message of the first page, as epoch milliseconds. Nil for a listing with no
  /// stable instant to anchor to (chats).
  var anchorMilliseconds: Int64?
  var offset: Int

  var anchor: Date? {
    anchorMilliseconds.map { Date(epochMilliseconds: Double($0)) }
  }

  var encoded: String {
    let anchor = anchorMilliseconds.map(String.init) ?? ""
    return Base64URL.encode(Data("1|\(anchor)|\(offset)".utf8))
  }

  /// The cursor a string names, or nil when it is not one this server issued.
  init?(_ encoded: String) {
    guard let data = Base64URL.decode(encoded) else { return nil }
    let parts = String(decoding: data, as: UTF8.self)
      .split(separator: "|", omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "1", let offset = Int(parts[2]), offset >= 0,
      offset <= MCPCursor.maximumOffset
    else { return nil }
    if parts[1].isEmpty {
      self.anchorMilliseconds = nil
    } else {
      guard let anchor = Int64(parts[1]) else { return nil }
      self.anchorMilliseconds = anchor
    }
    self.offset = offset
  }

  init(anchorMilliseconds: Int64?, offset: Int) {
    self.anchorMilliseconds = anchorMilliseconds
    self.offset = offset
  }

  /// Far past anything the read budget lets a token reach, and small enough that a forged
  /// cursor cannot ask the database to skip to the end of the integer range.
  static let maximumOffset = 10_000_000
}
