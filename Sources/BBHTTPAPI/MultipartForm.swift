//  MultipartForm
//  A `multipart/form-data` form, and the reader for one that is already in memory.
//
//  Two things produce a form. `parse(body:contentType:)` reads a body the HTTP layer has
//  buffered, which is every route but the ones that take a file. `UploadReceiver` reads those
//  as they arrive and writes each file part to disk, so a part's content is one of two
//  things: bytes in memory, or a file. Both read a part's headers through `PartHeaders`, so
//  the two cannot disagree about what a part is called.
//
//  Operates on BYTES throughout. A multipart body carries arbitrary binary (a JPEG, a
//  video) and decoding it as a String to find the boundaries corrupts the payload while
//  appearing to work, since the headers around it are ASCII and look fine.

import BBCore
import Foundation

package struct MultipartForm: Sendable {

  package struct Part: Sendable {
    /// The form field name.
    package let name: String
    /// Present only for a file part.
    package let filename: String?
    package let contentType: String?
    package let content: Content

    /// Where a part's bytes are.
    package enum Content: Sendable, Equatable {
      /// Held in memory: a text field, or any part of a body that was buffered.
      case memory(Data)
      /// Written to disk as it arrived: a file part on a route that takes a file. The file is
      /// the request's, and is deleted when the request ends unless a handler moved it.
      case file(URL, byteCount: Int)
    }

    package init(name: String, filename: String?, contentType: String?, content: Content) {
      self.name = name
      self.filename = filename
      self.contentType = contentType
      self.content = content
    }

    package var byteCount: Int {
      switch content {
      case .memory(let data): data.count
      case .file(_, let byteCount): byteCount
      }
    }

    package var isEmpty: Bool { byteCount == 0 }

    /// The part's bytes as text, for an ordinary form field. Nil for a part on disk, which
    /// is a file and not a field.
    package var text: String? {
      guard case .memory(let data) = content else { return nil }
      return String(data: data, encoding: .utf8)
    }
  }

  package init(parts: [Part]) {
    self.parts = parts
  }

  package let parts: [Part]

  package subscript(name: String) -> Part? {
    parts.first { $0.name == name }
  }

  /// The form's text fields by name: every part without a filename whose bytes are text.
  ///
  /// The one reading of a form as request fields, for the validation stage and every handler
  /// alike, so the rules check exactly what the handler reads. A file part is not a field (the
  /// reference's rule sets never name one), and a name sent twice keeps its LAST value.
  package var textFields: [String: String] {
    parts.reduce(into: [:]) { fields, part in
      guard part.filename == nil, let text = part.text else { return }
      fields[part.name] = text
    }
  }

  package enum MultipartError: BBError, Equatable {
    case notMultipart
    case missingBoundary
    case malformed(String)
  }

  /// Structural caps shared by buffered parsing and streamed upload receiving.
  ///
  /// Byte caps alone do not bound part or file count: a ~65-byte empty file part uses zero
  /// payload bytes and still creates a file on disk in `UploadReceiver`.
  package static let maximumParts = 64
  package static let maximumFiles = 8

  /// Parses a body against the boundary from its Content-Type header.
  package static func parse(
    body: Data, contentType: String,
    maximumParts: Int = MultipartForm.maximumParts,
    maximumFiles: Int = MultipartForm.maximumFiles
  ) throws -> MultipartForm {
    guard contentType.lowercased().contains("multipart/form-data") else {
      throw MultipartError.notMultipart
    }
    guard let boundary = Self.boundary(in: contentType) else {
      throw MultipartError.missingBoundary
    }

    // The delimiter is CRLF + "--" + boundary, and the FIRST one has no leading CRLF.
    //
    // Smoothing that difference over by prefixing the whole body with CRLF copies the entire
    // upload to prepend two bytes: measured at a 50MB body growing the process by 150MB,
    // three times over, and this is the path an attachment upload takes on a Mac that may
    // have 4GB. So the first delimiter is special-cased instead.
    let delimiter = Data("\r\n--\(boundary)".utf8)
    let openingDelimiter = Data("--\(boundary)".utf8)
    let closing = Data("--".utf8)
    let crlf = Data("\r\n".utf8)

    var parts: [Part] = []
    var seenParts = 0
    var fileCount = 0
    var boundaryRange: Range<Data.Index>? =
      body.starts(with: openingDelimiter)
      ? body.startIndex..<(body.startIndex + openingDelimiter.count)
      : body.range(of: delimiter, in: body.startIndex..<body.endIndex)

    while let range = boundaryRange {
      var cursor = range.upperBound

      // After the boundary comes either "--" (the final one) or CRLF.
      if body.endIndex - cursor >= 2 {
        let next = body[cursor..<(cursor + 2)]
        if next == closing { break }
        if next == crlf { cursor += 2 }
      }

      guard let nextRange = body.range(of: delimiter, in: cursor..<body.endIndex) else { break }

      seenParts += 1
      guard seenParts <= maximumParts else {
        throw MultipartError.malformed("too many parts in multipart form")
      }

      // A SLICE, not a copy. `Data.SubSequence` is `Data`, so the parts share the body's
      // storage rather than each duplicating their own bytes -- which for an attachment
      // upload is nearly the whole body, twice.
      let section = body[cursor..<nextRange.lowerBound]
      if let part = try Self.parsePart(section) {
        if part.filename != nil {
          fileCount += 1
          guard fileCount <= maximumFiles else {
            throw MultipartError.malformed("too many files in multipart form")
          }
        }
        parts.append(part)
      }
      boundaryRange = nextRange
    }

    return MultipartForm(parts: parts)
  }

  /// Reads the `boundary` parameter, quoted or bare.
  static func boundary(in contentType: String) -> String? {
    // swiftlint:disable:next chat_guid_parsing - a Content-Type header's parameters, not a GUID
    for component in contentType.split(separator: ";") {
      let trimmed = component.trimmingCharacters(in: .whitespaces)
      guard trimmed.lowercased().hasPrefix("boundary=") else { continue }
      var value = String(trimmed.dropFirst("boundary=".count))
      if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
        value = String(value.dropFirst().dropLast())
      }
      return value.isEmpty ? nil : value
    }
    return nil
  }

  private static func parsePart(_ section: Data) throws -> Part? {
    // Headers and body are separated by a blank line.
    guard let split = section.range(of: PartHeaders.separator) else {
      throw MultipartError.malformed("a part had no header separator")
    }
    let headerBytes = section[section.startIndex..<split.lowerBound]
    // Sliced, not copied: see `parse`. The headers are small enough that their copy does not
    // matter, but the body is the upload.
    let body = section[split.upperBound...]

    // A part with no name is not addressable, so there is nothing a caller could do
    // with it. Skipped rather than raised: some clients emit a stray epilogue part.
    guard let headers = try PartHeaders(headerBytes) else { return nil }
    return Part(
      name: headers.name, filename: headers.filename, contentType: headers.contentType,
      content: .memory(body))
  }

  /// What a part's header block says about it.
  struct PartHeaders: Sendable, Equatable {
    /// The blank line between a part's headers and its body.
    static let separator = Data("\r\n\r\n".utf8)

    let name: String
    /// Present only for a file part.
    let filename: String?
    let contentType: String?

    /// Reads a header block, the bytes before the blank line. Nil for a part with no name.
    init?(_ headerBytes: Data) throws {
      guard let headerText = String(data: headerBytes, encoding: .utf8) else {
        throw MultipartError.malformed("a part had non-UTF-8 headers")
      }

      var name: String?
      var filename: String?
      var contentType: String?

      for line in headerText.components(separatedBy: "\r\n") {
        let lower = line.lowercased()
        if lower.hasPrefix("content-disposition:") {
          let parameters = MultipartForm.dispositionParameters(in: line)
          // Empty reads as absent: a browser sends `filename=""` for a file input left empty,
          // and that part is not a file.
          name = parameters["name"].flatMap { $0.isEmpty ? nil : $0 }
          filename = parameters["filename"].flatMap { $0.isEmpty ? nil : $0 }
        } else if lower.hasPrefix("content-type:") {
          contentType =
            line
            .dropFirst("content-type:".count)
            .trimmingCharacters(in: .whitespaces)
        }
      }

      guard let name else { return nil }
      self.name = name
      self.filename = filename
      self.contentType = contentType
    }
  }

  /// The parameters of a `Content-Disposition` header line, keyed by lowercased name.
  ///
  /// Parsed as parameters, not searched for as text. A search for `name="` also matches
  /// inside `filename="`, so a part whose filename came first (`form-data;
  /// filename="photo.jpg"; name="attachment"`, which RFC 7578 permits) was read as a field
  /// called `photo.jpg`. Splitting on `;` outside quotes and comparing whole names cannot
  /// confuse the two.
  ///
  /// A value is a token or a quoted string. Inside quotes, `\"` is an escaped quote and any
  /// other backslash is kept as written: a Windows client sends a path's backslashes raw, and
  /// unescaping them would mangle the name. The first occurrence of a name wins.
  static func dispositionParameters(in line: String) -> [String: String] {
    guard let colon = line.firstIndex(of: ":") else { return [:] }

    let header = line[line.index(after: colon)...]
    var segments: [Substring] = []
    var segmentStart = header.startIndex
    var quoted = false
    var previous: Character?
    for index in header.indices {
      let character = header[index]
      if character == "\"", !(quoted && previous == "\\") {
        quoted.toggle()
      } else if character == ";", !quoted {
        segments.append(header[segmentStart..<index])
        segmentStart = header.index(after: index)
      }
      previous = character
    }
    segments.append(header[segmentStart...])

    var parameters: [String: String] = [:]
    // The first segment is the disposition type (`form-data`), not a parameter.
    for segment in segments.dropFirst() {
      guard let equals = segment.firstIndex(of: "=") else { continue }
      let key = segment[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
      let raw = segment[segment.index(after: equals)...].trimmingCharacters(in: .whitespaces)
      guard !key.isEmpty, parameters[key] == nil else { continue }
      parameters[key] = unquoted(raw)
    }
    return parameters
  }

  /// A parameter value with its quotes and escaped quotes removed; a token unchanged.
  private static func unquoted(_ raw: String) -> String {
    guard raw.first == "\"" else { return raw }
    var out = ""
    var characters = raw.dropFirst()
    while let character = characters.popFirst() {
      if character == "\\", characters.first == "\"" {
        out.append(characters.removeFirst())
      } else if character == "\"" {
        break
      } else {
        out.append(character)
      }
    }
    return out
  }
}

extension MultipartForm.MultipartError {
  package var code: String {
    switch self {
    case .notMultipart: "multipart.not_multipart"
    case .missingBoundary: "multipart.missing_boundary"
    case .malformed: "multipart.malformed"
    }
  }

  package var domain: Subsystem { .http }

  package var title: String { "An upload could not be read" }

  package var body: String {
    switch self {
    case .notMultipart: "The request was not a multipart form."
    case .missingBoundary: "The multipart form declared no boundary."
    case .malformed(let detail): detail
    }
  }
}
