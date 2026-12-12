//  AttributedBody
//  Decodes `message.attributedBody`: the field that holds the message text.
//
//  Why this is not a hand-rolled parser
//  ------------------------------------
//  `NSUnarchiver` reads Apple's `typedstream` archives natively, because it is the class that
//  wrote them. A byte-level reader is the right answer only where that class is unavailable,
//  which is what `node-typedstream` exists for: JavaScript cannot read the format at all.
//
//  A scanner that collects `tagNew` length-prefixed strings CANNOT work here, and the failure
//  is structural rather than a matter of ranking: in a real archive those strings are the
//  class names and attribute KEYS. The message text is written through the type-encoded
//  character-array path and never appears among them, so no amount of filtering recovers it.
//  Measured against 4,000 real rows from a live chat.db, with `message.text` as ground truth,
//  `NSUnarchiver` decoded 4000/4000 with the text exactly correct; a `tagNew` scanner
//  "decoded" 4000/4000 and got 0 right: every message relying on the attributedBody fallback
//  would show text lifted from somewhere else in the archive.
//
//  The native path also recovers four attribute keys `node-typedstream` drops outright
//  (`__kIMCalendarEventAttributeName`, `__kIMDataDetectedAttributeName`,
//  `__kIMPhoneNumberAttributeName`, `__kIMAddressAttributeName`) and real `NSURL` values for
//  `__kIMLinkAttributeName`, which it reports as `undefined`.
//
//  Why the Objective-C shim
//  ------------------------
//  `NSUnarchiver` raises `NSArchiverArchiveInconsistency` on a truncated archive, and Swift
//  cannot catch Objective-C exceptions: the process aborts. chat.db is being written by
//  Messages while we read it, so torn rows happen. `BBTypedStreamShim` is a @try/@catch
//  barrier and nothing else. See its header.
//
//  Security note: `NSUnarchiver` is unkeyed and has no secure-coding mode, so it instantiates
//  whatever classes the archive names. The input is a local SQLite file owned by the user and
//  written by Messages; an attacker able to alter it already controls the machine. The keyed
//  (binary plist) path below IS class-restricted, because that API allows it.
//
//  See `.claude/docs/imessage.md`.

import BBCore
import BBTypedStreamShim
import Foundation

package enum AttributedBodyError: BBError, Equatable {
  /// The archive could not be read. `reason` carries the underlying failure.
  case decodingFailed(reason: String)
  /// `NSUnarchiver` is not present on this system.
  case unavailable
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

    let attributed: NSAttributedString
    if isBinaryPlist(data) {
      attributed = try decodeKeyedArchive(data)
    } else {
      var error: NSError?
      guard let decoded = BBUnarchiveAttributedString(data, &error) else {
        let reason = error?.localizedFailureReason ?? "unknown"
        if error?.code == BBTypedStreamErrorCode.unavailable.rawValue {
          throw AttributedBodyError.unavailable
        }
        throw AttributedBodyError.decodingFailed(reason: reason)
      }
      attributed = decoded
    }

    return AttributedBody(string: attributed.string, runs: runs(of: attributed))
  }

  /// Splits an attributed string into its runs, preserving order.
  static func runs(of attributed: NSAttributedString) -> [AttributedBodyRun] {
    var result: [AttributedBodyRun] = []
    attributed.enumerateAttributes(
      in: NSRange(location: 0, length: attributed.length),
      options: []
    ) { attributes, range, _ in
      result.append(
        AttributedBodyRun(
          location: range.location,
          length: range.length,
          attributes: attributes.reduce(into: [:]) { mapped, pair in
            mapped[pair.key.rawValue] = value(of: pair.value)
          }
        )
      )
    }
    return result
  }

  /// Maps one Foundation attribute value into the modeled set.
  static func value(of object: Any) -> AttributeValue {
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
      return .array(array.map(value(of:)))
    case let dictionary as [String: Any]:
      return .dictionary(dictionary.mapValues(value(of:)))
    default:
      return .unsupported(className: String(describing: type(of: object)))
    }
  }

  /// `bplist` magic. Checked rather than inferred from the macOS version, because a restored
  /// or migrated database can carry either format regardless of the running system.
  static func isBinaryPlist(_ data: Data) -> Bool {
    data.count >= 8 && data.prefix(6).elementsEqual("bplist".utf8)
  }

  /// The keyed-archive path.
  ///
  /// **The class list below is NOT enforced.** An allowlist binds only when
  /// `requiresSecureCoding` is true, and it is false here, so any `NSCoding` class this
  /// process has can be instantiated (measured: a non-secure class in the graph has its
  /// `initWithCoder:` run). It stays this way until a real keyed `attributedBody` can be
  /// checked against the list: turning it on blind would null the body of any message
  /// carrying an attribute class the list lacks, and a census of this development Mac's
  /// chat.db (macOS 27, 421,433 bodies) found every one in typedstream form and none keyed,
  /// so there is nothing to check it against. `AppMessagePayload.root(of:)` is the shape
  /// to copy once there is.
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
      unarchiver.requiresSecureCoding = false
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
    case .unavailable: "attributed_body.unavailable"
    }
  }

  package var domain: Subsystem { .iMessage }

  package var title: String { "A message body could not be decoded" }

  package var body: String {
    switch self {
    case .decodingFailed(let reason): reason
    case .unavailable:
      "The message has no attributed body to decode."
    }
  }
}
