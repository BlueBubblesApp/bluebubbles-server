//  SwiftLiterals
//  Reading string-literal declarations out of Swift source, for the tables drawn from tests.
//
//  The policy suites and the counted-pattern table are test code, which no executable can
//  link, so the sections that list them read the source instead. That is only sound if the
//  reading is exact, so this is a lexer, not a pattern: it knows what a comment is, what a
//  string is (escaped, raw, multi-line, interpolated) and what a regular-expression literal
//  is, and it evaluates only the narrow expressions a rule is written in: string literals
//  joined by `+`, and names that a `let` in the same file binds to one. Anything else is an
//  error naming the file and the line, never a guess.
//
//  An interpolation it cannot resolve to a literal is rendered as the expression in italics,
//  which is what it is: the rule says something different for each value.

import Foundation

/// One token of Swift source. Comments and whitespace are not tokens.
struct SwiftToken: Equatable {
  enum Kind: Equatable {
    case identifier
    case number
    case string
    case regex
    case punctuation
  }

  /// A piece of a string literal: text, or the source of an interpolation.
  enum Segment: Equatable {
    case text(String)
    case interpolation(String)
  }

  let kind: Kind
  /// The identifier, the number, the punctuation, or the regex's source.
  let text: String
  /// A string literal's decoded content.
  let segments: [Segment]
  let line: Int
}

/// A Swift file, lexed, with the `let` and `var` initializers it declares.
struct SwiftSource {
  let path: String
  let tokens: [SwiftToken]
  /// The leading `//` comment block, one entry per line, without the `//`.
  let header: [String]
  /// For each name a `let` or `var` binds with `=`, the index of its expression's first token.
  private let declarations: [String: Int]

  init(path: String, text: String) throws {
    self.path = path
    var lexer = SwiftLexer(bytes: Array(text.utf8), path: path)
    tokens = try lexer.lex()
    header = text.split(separator: "\n", omittingEmptySubsequences: false)
      .prefix { $0.hasPrefix("//") }
      .map { String($0.dropFirst(2)).trimmingCharacters(in: .whitespaces) }
    var declarations: [String: Int] = [:]
    var index = 0
    while index + 2 < tokens.count {
      defer { index += 1 }
      guard tokens[index].kind == .identifier,
        tokens[index].text == "let" || tokens[index].text == "var",
        tokens[index + 1].kind == .identifier
      else { continue }
      let name = tokens[index + 1].text
      // `let name = …` or `let name: Type = …`, the `=` before the line ends or a brace opens.
      var cursor = index + 2
      while cursor < tokens.count, tokens[cursor].line == tokens[index].line,
        tokens[cursor].text != "=", tokens[cursor].text != "{"
      {
        cursor += 1
      }
      if cursor + 1 < tokens.count, tokens[cursor].text == "=", declarations[name] == nil {
        declarations[name] = cursor + 1
      }
    }
    self.declarations = declarations
  }

  /// Whether the code (not a comment, not a string) spells `name.`.
  func spellsMember(of name: String) -> Bool {
    tokens.indices.dropLast().contains {
      tokens[$0].kind == .identifier && tokens[$0].text == name && tokens[$0 + 1].text == "."
    }
  }

  /// The index of each `name(` call, in source order. A declaration (`struct name`) is not one.
  func calls(of name: String) -> [Int] {
    tokens.indices.dropLast().filter { index in
      tokens[index].kind == .identifier && tokens[index].text == name
        && tokens[index + 1].text == "("
        && (index == 0
          || !["struct", "enum", "class", "func", "."].contains(tokens[index - 1].text))
    }
  }

  // MARK: Arguments

  /// One argument of a call: its label, and the half-open token range of its value.
  struct Argument {
    let label: String?
    let range: Range<Int>
  }

  /// The arguments of the call whose name is at `index`.
  func arguments(ofCallAt index: Int) throws -> [Argument] {
    try elements(from: index + 1, open: "(", close: ")").map { range in
      if range.count >= 2, tokens[range.lowerBound].kind == .identifier,
        tokens[range.lowerBound + 1].text == ":"
      {
        return Argument(
          label: tokens[range.lowerBound].text, range: (range.lowerBound + 2)..<range.upperBound)
      }
      return Argument(label: nil, range: range)
    }
  }

  /// The comma-separated ranges inside the bracket that opens at `start`.
  func elements(from start: Int, open: String, close: String) throws -> [Range<Int>] {
    guard start < tokens.count, tokens[start].text == open else {
      throw failure(at: start, "expected `\(open)`")
    }
    var ranges: [Range<Int>] = []
    var depth = 0
    var begin = start + 1
    var index = start + 1
    while index < tokens.count {
      let text = tokens[index].kind == .punctuation ? tokens[index].text : ""
      if ["(", "[", "{"].contains(text) {
        depth += 1
      } else if [")", "]", "}"].contains(text) {
        if depth == 0 {
          if begin < index { ranges.append(begin..<index) }
          return ranges
        }
        depth -= 1
      } else if text == ",", depth == 0 {
        ranges.append(begin..<index)
        begin = index + 1
      }
      index += 1
    }
    throw failure(at: start, "the bracket is never closed")
  }

  // MARK: Values

  /// The string an expression of literals, `+` and bound names evaluates to.
  func string(_ range: Range<Int>) throws -> String {
    try string(range, depth: 0)
  }

  private func string(_ range: Range<Int>, depth: Int) throws -> String {
    guard depth < 8 else { throw failure(at: range.lowerBound, "a name binds itself") }
    var result = ""
    var index = range.lowerBound
    var expectingTerm = true
    while index < range.upperBound {
      let token = tokens[index]
      if !expectingTerm {
        guard token.text == "+" else {
          throw failure(at: index, "expected `+` between string literals, found `\(token.text)`")
        }
        expectingTerm = true
        index += 1
        continue
      }
      switch token.kind {
      case .string:
        result += render(token.segments)
        index += 1
      case .identifier:
        // `name`, `Self.name` or `Type.name`: the last component is the binding.
        var last = index
        while last + 2 < range.upperBound, tokens[last + 1].text == ".",
          tokens[last + 2].kind == .identifier
        {
          last += 2
        }
        result += try value(of: tokens[last].text, at: index, depth: depth)
        index = last + 1
      default:
        throw failure(at: index, "`\(token.text)` is not a string literal or a bound name")
      }
      expectingTerm = false
    }
    return result
  }

  /// What a name a `let` in this file binds evaluates to, as text.
  private func value(of name: String, at index: Int, depth: Int) throws -> String {
    guard let start = declarations[name] else {
      throw failure(at: index, "`\(name)` is not bound by a `let` in this file")
    }
    if tokens[start].kind == .number {
      return tokens[start].text.replacingOccurrences(of: "_", with: "")
    }
    var end = start
    while end < tokens.count,
      tokens[end].line == tokens[start].line || tokens[end].text == "+"
        || (end > start && tokens[end - 1].text == "+")
    {
      end += 1
    }
    return try string(start..<end, depth: depth + 1)
  }

  /// A literal's text, with each interpolation resolved when it names a bound literal.
  private func render(_ segments: [SwiftToken.Segment]) -> String {
    segments.map { segment in
      switch segment {
      case .text(let text): return text
      case .interpolation(let source):
        let name = source.split(separator: ".").last.map(String.init) ?? source
        // A name that does not resolve to a literal is not an error: it is italicized below.
        if let start = declarations[name], [.number, .string].contains(tokens[start].kind),
          let text = try? value(of: name, at: start, depth: 1)
        {
          return text
        }
        return "*\(source)*"
      }
    }.joined()
  }

  /// The integer literal at `range`, as `.ceiling(N)` and the like spell one.
  func integer(in range: Range<Int>) -> Int? {
    range.lazy.compactMap {
      tokens[$0].kind == .number
        ? Int(tokens[$0].text.replacingOccurrences(of: "_", with: "")) : nil
    }.first
  }

  /// Where a declaration says a binding starts, for a default read off a declaration.
  func declaration(of name: String) -> Int? { declarations[name] }

  func failure(at index: Int, _ message: String) -> DocsError {
    let line = index < tokens.count ? tokens[index].line : (tokens.last?.line ?? 0)
    return .source("\(path):\(line): \(message).")
  }
}

/// The lexer. Bytes rather than characters, because every delimiter is ASCII.
private struct SwiftLexer {
  let bytes: [UInt8]
  let path: String
  var index = 0
  var line = 1
  var tokens: [SwiftToken] = []

  init(bytes: [UInt8], path: String) {
    self.bytes = bytes
    self.path = path
  }

  private static let quote = UInt8(ascii: "\"")
  private static let hash = UInt8(ascii: "#")
  private static let slash = UInt8(ascii: "/")
  private static let star = UInt8(ascii: "*")
  private static let backslash = UInt8(ascii: "\\")
  private static let newline = UInt8(ascii: "\n")

  private func at(_ offset: Int) -> UInt8? {
    let position = index + offset
    return position < bytes.count ? bytes[position] : nil
  }

  private func failure(_ message: String) -> DocsError {
    .source("\(path):\(line): \(message).")
  }

  mutating func lex() throws -> [SwiftToken] {
    while index < bytes.count {
      let byte = bytes[index]
      if byte == Self.newline {
        line += 1
        index += 1
      } else if byte == 0x20 || byte == 0x09 || byte == 0x0D {
        index += 1
      } else if byte == Self.slash, at(1) == Self.slash {
        while index < bytes.count, bytes[index] != Self.newline { index += 1 }
      } else if byte == Self.slash, at(1) == Self.star {
        try skipBlockComment()
      } else if byte == Self.hash || byte == Self.quote {
        try lexHashOrString()
      } else if byte == Self.slash, startsRegex() {
        lexBareRegex()
      } else if Self.isIdentifierStart(byte) || byte == UInt8(ascii: "`") {
        lexIdentifier()
      } else if Self.isDigit(byte) {
        lexNumber()
      } else {
        append(.punctuation, String(UnicodeScalar(byte)))
        index += 1
      }
    }
    return tokens
  }

  private mutating func append(
    _ kind: SwiftToken.Kind, _ text: String, segments: [SwiftToken.Segment] = [], line: Int? = nil
  ) {
    tokens.append(SwiftToken(kind: kind, text: text, segments: segments, line: line ?? self.line))
  }

  private static func isIdentifierStart(_ byte: UInt8) -> Bool {
    (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte == 0x5F
      || byte == 0x24 || byte >= 0x80
  }

  private static func isDigit(_ byte: UInt8) -> Bool { byte >= 0x30 && byte <= 0x39 }

  private mutating func skipBlockComment() throws {
    var depth = 0
    while index < bytes.count {
      if bytes[index] == Self.slash, at(1) == Self.star {
        depth += 1
        index += 2
      } else if bytes[index] == Self.star, at(1) == Self.slash {
        depth -= 1
        index += 2
        if depth == 0 { return }
      } else {
        if bytes[index] == Self.newline { line += 1 }
        index += 1
      }
    }
    throw failure("a block comment is never closed")
  }

  private mutating func lexIdentifier() {
    let start = index
    if bytes[index] == UInt8(ascii: "`") {
      index += 1
      while index < bytes.count, bytes[index] != UInt8(ascii: "`") { index += 1 }
      index += 1
      append(.identifier, String(decoding: bytes[(start + 1)..<(index - 1)], as: UTF8.self))
      return
    }
    while index < bytes.count, Self.isIdentifierStart(bytes[index]) || Self.isDigit(bytes[index]) {
      index += 1
    }
    append(.identifier, String(decoding: bytes[start..<index], as: UTF8.self))
  }

  private mutating func lexNumber() {
    let start = index
    while index < bytes.count {
      let byte = bytes[index]
      if Self.isDigit(byte) || Self.isIdentifierStart(byte) {
        index += 1
      } else if byte == UInt8(ascii: "."), let next = at(1), Self.isDigit(next) {
        index += 1
      } else {
        break
      }
    }
    append(.number, String(decoding: bytes[start..<index], as: UTF8.self))
  }

  /// A `/` that opens a regular-expression literal rather than dividing: one where an operand
  /// cannot precede it, closed by another `/` on the same line.
  private func startsRegex() -> Bool {
    if let previous = tokens.last {
      switch previous.kind {
      case .identifier:
        guard ["return", "case", "in", "of"].contains(previous.text) else { return false }
      case .number, .string, .regex: return false
      case .punctuation:
        if [")", "]", "}"].contains(previous.text) { return false }
      }
    }
    guard let next = at(1), next != 0x20, next != Self.newline else { return false }
    var cursor = index + 1
    while cursor < bytes.count, bytes[cursor] != Self.newline {
      if bytes[cursor] == Self.backslash {
        cursor += 2
        continue
      }
      if bytes[cursor] == Self.slash { return true }
      cursor += 1
    }
    return false
  }

  private mutating func lexBareRegex() {
    let start = index
    index += 1
    while index < bytes.count, bytes[index] != Self.slash {
      index += bytes[index] == Self.backslash ? 2 : 1
    }
    index += 1
    append(.regex, String(decoding: bytes[start..<index], as: UTF8.self))
  }

  /// A `#` that opens a raw string or an extended regex, or any `"`; otherwise `#` itself.
  private mutating func lexHashOrString() throws {
    var hashes = 0
    while at(hashes) == Self.hash { hashes += 1 }
    let opener = at(hashes)
    if hashes > 0, opener == Self.slash {
      // `#/ … /#`: an extended regular expression, which may span lines.
      let start = index
      index += hashes + 1
      while index < bytes.count {
        if bytes[index] == Self.slash, (0..<hashes).allSatisfy({ at(1 + $0) == Self.hash }) {
          index += 1 + hashes
          append(.regex, String(decoding: bytes[start..<index], as: UTF8.self))
          return
        }
        if bytes[index] == Self.newline { line += 1 }
        index += 1
      }
      throw failure("a regular expression is never closed")
    }
    guard opener == Self.quote else {
      append(.punctuation, "#")
      index += 1
      return
    }
    let startLine = line
    index += hashes
    let multiline = at(1) == Self.quote && at(2) == Self.quote
    index += multiline ? 3 : 1
    let contentStart = index
    let contentEnd = try scanToClose(hashes: hashes, multiline: multiline)
    var content = Array(bytes[contentStart..<contentEnd])
    if multiline { content = Self.stripIndentation(content) }
    append(.string, "", segments: try decode(content, hashes: hashes), line: startLine)
  }

  /// Moves past the closing delimiter, and answers where the content ends.
  private mutating func scanToClose(hashes: Int, multiline: Bool) throws -> Int {
    while index < bytes.count {
      let byte = bytes[index]
      if byte == Self.backslash, (0..<hashes).allSatisfy({ at(1 + $0) == Self.hash }) {
        index += 1 + hashes
        if at(0) == UInt8(ascii: "(") {
          try skipInterpolation()
        } else {
          if at(0) == Self.newline { line += 1 }
          index += 1
        }
        continue
      }
      if byte == Self.quote {
        let quotes = multiline ? 3 : 1
        if (0..<quotes).allSatisfy({ at($0) == Self.quote }),
          (0..<hashes).allSatisfy({ at(quotes + $0) == Self.hash })
        {
          let end = index
          index += quotes + hashes
          return end
        }
      }
      if byte == Self.newline {
        guard multiline else { throw failure("a string literal runs past the end of its line") }
        line += 1
      }
      index += 1
    }
    throw failure("a string literal is never closed")
  }

  /// From an interpolation's `(` to just past its `)`, over nested parentheses and strings.
  private mutating func skipInterpolation() throws {
    var depth = 0
    while index < bytes.count {
      let byte = bytes[index]
      if byte == UInt8(ascii: "(") {
        depth += 1
        index += 1
      } else if byte == UInt8(ascii: ")") {
        depth -= 1
        index += 1
        if depth == 0 { return }
      } else if byte == Self.quote || byte == Self.hash {
        let before = tokens.count
        try lexHashOrString()
        tokens.removeSubrange(before...)
      } else {
        if byte == Self.newline { line += 1 }
        index += 1
      }
    }
    throw failure("an interpolation is never closed")
  }

  /// A multi-line literal's lines, less the indentation of its closing delimiter, without the
  /// newline after the opening one or the one before the closing one.
  private static func stripIndentation(_ content: [UInt8]) -> [UInt8] {
    var lines = content.split(separator: newline, omittingEmptySubsequences: false).map(Array.init)
    guard let last = lines.last else { return content }
    let indentation = last.prefix { $0 == 0x20 || $0 == 0x09 }.count
    if lines.first?.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) == true { lines.removeFirst() }
    lines.removeLast()
    let stripped = lines.map {
      Array($0.dropFirst(min(indentation, $0.prefix { $0 == 0x20 || $0 == 0x09 }.count)))
    }
    return Array(stripped.joined(separator: [newline]))
  }

  /// A literal's content as text and interpolations, its escapes decoded.
  private func decode(_ content: [UInt8], hashes: Int) throws -> [SwiftToken.Segment] {
    var segments: [SwiftToken.Segment] = []
    var text: [UInt8] = []
    var cursor = 0
    func peek(_ offset: Int) -> UInt8? {
      cursor + offset < content.count ? content[cursor + offset] : nil
    }
    while cursor < content.count {
      let byte = content[cursor]
      guard byte == Self.backslash, (0..<hashes).allSatisfy({ peek(1 + $0) == Self.hash }) else {
        text.append(byte)
        cursor += 1
        continue
      }
      cursor += 1 + hashes
      guard let escaped = peek(0) else { break }
      switch escaped {
      case UInt8(ascii: "("):
        var depth = 0
        let start = cursor + 1
        while cursor < content.count {
          if content[cursor] == UInt8(ascii: "(") { depth += 1 }
          if content[cursor] == UInt8(ascii: ")") {
            depth -= 1
            if depth == 0 { break }
          }
          cursor += 1
        }
        if !text.isEmpty { segments.append(.text(String(decoding: text, as: UTF8.self))) }
        text = []
        segments.append(
          .interpolation(
            String(decoding: content[start..<min(cursor, content.count)], as: UTF8.self)))
        cursor += 1
      case UInt8(ascii: "n"):
        text.append(Self.newline)
        cursor += 1
      case UInt8(ascii: "t"):
        text.append(0x09)
        cursor += 1
      case UInt8(ascii: "0"):
        cursor += 1
      case Self.newline:
        cursor += 1
      case UInt8(ascii: "u"):
        // `\u{…}`: the scalar, appended as UTF-8.
        guard let close = content[cursor...].firstIndex(of: UInt8(ascii: "}")),
          let value = UInt32(
            String(decoding: content[(cursor + 2)..<close], as: UTF8.self), radix: 16),
          let scalar = UnicodeScalar(value)
        else { throw failure("an unreadable `\\u{…}` escape") }
        text.append(contentsOf: Array(String(Character(scalar)).utf8))
        cursor = close + 1
      default:
        text.append(escaped)
        cursor += 1
      }
    }
    if !text.isEmpty { segments.append(.text(String(decoding: text, as: UTF8.self))) }
    return segments
  }
}
