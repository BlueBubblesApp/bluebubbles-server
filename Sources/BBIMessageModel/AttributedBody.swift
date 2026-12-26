//  AttributedBody
//  Decodes `message.attributedBody`: the field that holds the message text.
//
//  Read as data, never by instantiating classes
//  ----------------------------------------------
//  What this column and the nested values beside it hold is a stranger's input: a message's
//  sender chooses what Messages stores. So neither format is handed to an unarchiver that runs
//  arbitrary classes:
//
//  - `typedstream` is read by `TypedStreamReader`, which parses the bytes and builds nothing
//    but values, and `TypedStreamFoundation`, which reads the dozen classes a body is made of
//    and reports any other by name. Never `NSUnarchiver`, which has no secure mode: it
//    instantiates whatever class the archive names. The Swift reader is held to its answer
//    over a whole database (`TypedStreamCensusTests`), and it throws where `NSUnarchiver`
//    raises, so a torn row is an error rather than a crash, with no Objective-C barrier.
//  - A keyed archive (binary plist) goes to `NSKeyedUnarchiver` with secure coding ON and an
//    allowlist, which is the only mode in which an allowlist binds.
//
//  A reader that SCANS an archive for length-prefixed strings cannot work: those strings are class
//  names and attribute keys. The reader follows the format's structure instead.
//
//  See `docs/agents/imessage.md`.

import BBCore
import Foundation

package enum AttributedBodyError: BBError, Equatable {
  /// The archive could not be read. `reason` carries the underlying failure.
  case decodingFailed(reason: String)
}

// MARK: - Values

/// One attribute value from an attributed-string run.
///
/// Modeled rather than passed through as `Any` so the serializer maps a closed set and an
/// unmodeled class is visible as `.unsupported` instead of silently becoming null.
package indirect enum AttributeValue: Sendable, Equatable {
  case string(String)
  case integer(Int)
  case double(Double)
  case boolean(Bool)
  /// `__kIMDataDetectedAttributeName` and friends. Base64 on the wire.
  case data(Data)
  case url(String)
  case array([AttributeValue])
  case dictionary([String: AttributeValue])
  case null
  /// A class not modeled here, named so the gap shows up in a log rather than vanishing.
  case unsupported(className: String)
}

package struct AttributedBodyRun: Sendable, Equatable {
  /// Character offset and length, matching `NSRange` and the legacy `range: [loc, len]`.
  package let location: Int
  package let length: Int
  package let attributes: [String: AttributeValue]

  package init(location: Int, length: Int, attributes: [String: AttributeValue]) {
    self.location = location
    self.length = length
    self.attributes = attributes
  }
}

/// The decoded content of `message.attributedBody`.
package struct AttributedBody: Sendable, Equatable {

  /// The string exactly as archived, placeholders included.
  ///
  /// This is what the wire's `string` field carries: the legacy decoder passes it through
  /// unsanitized, and clients index `runs` ranges against it. Stripping here would put the
  /// ranges out of alignment with the text they describe.
  package let string: String

  package let runs: [AttributedBodyRun]

  package init(string: String, runs: [AttributedBodyRun]) {
    self.string = string
    self.runs = runs
  }

  /// The message text: placeholders stripped and trimmed.
  ///
  /// Matches Node's `universalText(sanitize: true)`, which is what populates the `text`
  /// field. Distinct from `string` on purpose; see above.
  package var text: String { AttributedBodyDecoder.cleanText(string) }

  package static let empty = AttributedBody(string: "", runs: [])
}

// MARK: - Decoding

package enum AttributedBodyDecoder {

  /// U+FFFC OBJECT REPLACEMENT CHARACTER: where an attachment sits in the text. Clients
  /// render the attachment themselves, so leaving it in produces a stray glyph.
  static let attachmentPlaceholder: Character = "\u{FFFC}"

  /// Decodes a blob into its attributed string.
  ///
  /// Two formats appear in this column: the classic `typedstream` archive, and from Ventura
  /// onward an `NSKeyedArchiver` binary plist. They are told apart by magic bytes, because
  /// feeding one to the other's reader produces garbage rather than an error.
  package static func decode(_ data: Data) throws -> AttributedBody {
    guard !data.isEmpty else { return .empty }

    guard isBinaryPlist(data) else {
      do {
        return try TypedStreamFoundation.attributedBody(from: data)
      } catch let error as TypedStreamError {
        throw AttributedBodyError.decodingFailed(reason: error.reason)
      }
    }
    let attributed = try decodeKeyedArchive(data)
    return AttributedBody(string: attributed.string, runs: runs(of: attributed))
  }

  /// Splits an attributed string into its runs, preserving order.
  static func runs(of attributed: NSAttributedString) -> [AttributedBodyRun] {
    var result: [AttributedBodyRun] = []
    var remaining = TypedStreamReader.maximumValues
    attributed.enumerateAttributes(
      in: NSRange(location: 0, length: attributed.length),
      options: []
    ) { attributes, range, _ in
      result.append(
        AttributedBodyRun(
          location: range.location,
          length: range.length,
          attributes: attributes.reduce(into: [:]) { mapped, pair in
            mapped[pair.key.rawValue] = value(of: pair.value, depth: 0, remaining: &remaining)
          }
        )
      )
    }
    return result
  }

  /// Maps one Foundation attribute value into the modeled set.
  static func value(of object: Any) -> AttributeValue {
    var remaining = TypedStreamReader.maximumValues
    return value(of: object, depth: 0, remaining: &remaining)
  }

  private static func value(
    of object: Any, depth: Int, remaining: inout Int
  ) -> AttributeValue {
    guard depth < TypedStreamReader.maximumDepth, remaining > 0 else {
      return .unsupported(className: "depthLimitExceeded")
    }
    remaining -= 1
    switch object {
    case let number as NSNumber:
      // Read through `JSONValue(number:)`, the one reading of an NSNumber.
      switch JSONValue(number: number) {
      case .bool(let flag): return .boolean(flag)
      case .double(let value): return .double(value)
      case .int64(let value): return .integer(Int(truncatingIfNeeded: value))
      default: return .integer(number.intValue)
      }
    case let string as String:
      return .string(string)
    case let url as URL:
      return .url(url.absoluteString)
    case let data as Data:
      return .data(data)
    case is NSNull:
      return .null
    case let array as [Any]:
      return .array(array.map { value(of: $0, depth: depth + 1, remaining: &remaining) })
    case let dictionary as [String: Any]:
      return .dictionary(
        dictionary.mapValues { value(of: $0, depth: depth + 1, remaining: &remaining) })
    default:
      return .unsupported(className: String(describing: type(of: object)))
    }
  }

  /// `bplist` magic. Checked rather than inferred from the macOS version, because a restored
  /// or migrated database can carry either format regardless of the running system.
  static func isBinaryPlist(_ data: Data) -> Bool {
    data.count >= 8 && data.prefix(6).elementsEqual("bplist".utf8)
  }

  /// The keyed-archive path: secure coding on, so the list below is what may be built.
  ///
  /// The list is what an attributed string's attributes have been seen to hold. A class it
  /// lacks fails the decode, and the body is reported as undecodable rather than read through a
  /// class nobody vetted.
  static func decodeKeyedArchive(_ data: Data) throws -> NSAttributedString {
    let allowed: [AnyClass] = [
      NSAttributedString.self, NSMutableAttributedString.self,
      NSString.self, NSMutableString.self,
      NSDictionary.self, NSMutableDictionary.self,
      NSArray.self, NSMutableArray.self,
      NSNumber.self, NSData.self, NSMutableData.self,
      NSNull.self, NSUUID.self, NSURL.self,
    ]

    do {
      let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
      unarchiver.requiresSecureCoding = true
      defer { unarchiver.finishDecoding() }

      // `decodeTopLevelObject`, which THROWS. `decodeObject` answers nil for an archive it
      // could not read, and that nil became an empty message body: a message whose words
      // could not be decoded read to a client as a message with no words.
      let root = try unarchiver.decodeTopLevelObject(
        of: allowed, forKey: NSKeyedArchiveRootObjectKey)
      if let attributed = root as? NSAttributedString { return attributed }
      if let string = root as? String { return NSAttributedString(string: string) }
      throw AttributedBodyError.decodingFailed(
        reason: "the archive's root is \(root.map { String(describing: type(of: $0)) } ?? "nil")")
    } catch let error as AttributedBodyError {
      throw error
    } catch {
      throw AttributedBodyError.decodingFailed(reason: String(describing: error))
    }
  }

  /// Strips attachment placeholders and trims. Matches Node's `sanitizeStr`.
  package static func cleanText(_ input: String) -> String {
    input
      .filter { $0 != attachmentPlaceholder }
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

extension AttributedBodyError {
  package var code: String {
    switch self {
    case .decodingFailed: "attributed_body.decoding_failed"
    }
  }

  package var domain: Subsystem { .iMessage }

  package var title: String { "A message body could not be decoded" }

  package var body: String {
    switch self {
    case .decodingFailed(let reason): reason
    }
  }
}
