//  MultipartStreamReader
//  A `multipart/form-data` body read a piece at a time.
//
//  The routes that take a file receive it as it arrives (`UploadReceiver`), so the boundaries
//  have to be found in a body that is never whole: a delimiter can start in one network
//  buffer and end in the next. This holds back the last `delimiter.count - 1` bytes it has
//  seen, the longest a delimiter's beginning can be without being the delimiter, and
//  searches again once more arrive. Everything before that tail is known to be content and is
//  handed on at once, which is what keeps a large file out of memory.
//
//  No I/O and no awaiting: bytes in, events out. What a part is called comes from
//  `MultipartForm.PartHeaders`, the same reader the buffered parser uses, and
//  `MultipartStreamReaderTests` feeds one body through both, split at every offset, and
//  requires the same parts.

import Foundation

struct MultipartStreamReader {

  enum Event: Equatable {
    /// A part's headers are complete. Nil for a part with no name, whose content still
    /// follows as `body` events and is the caller's to drop.
    case partBegan(MultipartForm.PartHeaders?)
    /// Bytes of the part that last began, in order.
    case body(Data)
    /// The part that last began is whole.
    case partEnded
  }

  /// The most a part's header block may be. A real one is a few hundred bytes; without a
  /// bound, a body with no blank line would be held in memory to the end of the request.
  static let maximumHeaderBytes = 64 * 1024

  private enum State: Equatable {
    /// Before the first delimiter.
    case preamble
    /// A delimiter has been read; the two bytes after it say whether another part follows.
    case afterDelimiter
    case headers
    case content
    /// The closing delimiter has been read. Anything after it is ignored.
    case finished
  }

  private let delimiter: Data
  private var state = State.preamble
  /// Bytes received and not yet decided. Always a fresh `Data`, so its indices start at 0.
  private var pending: Data

  init(boundary: String) {
    self.delimiter = Data("\r\n--\(boundary)".utf8)
    // The first delimiter has no CRLF before it. Starting with one already received makes
    // it the same search as every other delimiter.
    self.pending = Data("\r\n".utf8)
  }

  /// Whether the body ended inside a part, which is then incomplete and not a part of the
  /// form. The buffered parser drops it the same way.
  var isInsidePart: Bool {
    switch state {
    case .headers, .content: true
    case .preamble, .afterDelimiter, .finished: false
    }
  }

  /// Takes the next bytes of the body and returns what they completed.
  mutating func consume(_ bytes: Data) throws -> [Event] {
    guard state != .finished else { return [] }
    pending.append(bytes)

    var events: [Event] = []
    var cursor = 0
    defer { pending = Data(pending[cursor...]) }

    while true {
      switch state {
      case .finished:
        cursor = pending.count
        return events

      case .preamble:
        guard let found = pending.range(of: delimiter, in: cursor..<pending.count) else {
          cursor = max(cursor, pending.count - (delimiter.count - 1))
          return events
        }
        cursor = found.upperBound
        state = .afterDelimiter

      case .afterDelimiter:
        guard pending.count - cursor >= 2 else { return events }
        let next = pending[cursor..<(cursor + 2)]
        if next.elementsEqual(Self.closing) {
          state = .finished
        } else {
          // Anything but CRLF is left where it is and read as the start of the headers,
          // which is what the buffered parser does with it.
          if next.elementsEqual(Self.crlf) { cursor += 2 }
          state = .headers
        }

      case .headers:
        let separator = pending.range(
          of: MultipartForm.PartHeaders.separator, in: cursor..<pending.count)
        let nextDelimiter = pending.range(of: delimiter, in: cursor..<pending.count)
        // A delimiter that starts before the blank line ends leaves the part with no blank
        // line of its own, which the buffered parser refuses.
        if let nextDelimiter, separator.map({ $0.upperBound > nextDelimiter.lowerBound }) ?? true {
          throw MultipartForm.MultipartError.malformed("a part had no header separator")
        }
        guard let separator else {
          guard pending.count - cursor <= Self.maximumHeaderBytes else {
            throw MultipartForm.MultipartError.malformed("a part's headers were too long")
          }
          return events
        }
        // The one place a delimiter can overlap the blank line is its second CRLF. If what
        // has arrived from there could still become a delimiter, the answer is not in yet.
        let overlap = separator.lowerBound + 2
        let arrived = pending[overlap..<min(pending.count, overlap + delimiter.count)]
        if arrived.count < delimiter.count, delimiter.starts(with: arrived) { return events }
        let headers = try MultipartForm.PartHeaders(Data(pending[cursor..<separator.lowerBound]))
        events.append(.partBegan(headers))
        cursor = separator.upperBound
        state = .content

      case .content:
        guard let found = pending.range(of: delimiter, in: cursor..<pending.count) else {
          // Everything but a possible beginning of the delimiter is content.
          let safe = pending.count - (delimiter.count - 1)
          if safe > cursor {
            events.append(.body(Data(pending[cursor..<safe])))
            cursor = safe
          }
          return events
        }
        if found.lowerBound > cursor {
          events.append(.body(Data(pending[cursor..<found.lowerBound])))
        }
        events.append(.partEnded)
        cursor = found.upperBound
        state = .afterDelimiter
      }
    }
  }

  private static let closing = Data("--".utf8)
  private static let crlf = Data("\r\n".utf8)
}
