//  AppMessagePayload
//  The envelope every iMessage-app message carries, whoever wrote the app.
//
//  Polls, Game Pigeon and any other iMessage app send the same thing: a message whose
//  `payload_data` is an `NSKeyedArchiver` graph of the `MSMessage` the extension built.
//  `-[MSMessage _payloadDataFromAppIconData:appName:adamID:allowDataPayloads:]` writes it,
//  and the keys below are what it writes. `docs/POLLS.md` § 3 and `docs/GAME_PIGEON.md` § 2
//  are the measured references.
//
//  Unarchived SECURELY, against an allowlist of Foundation value classes. `payload_data`
//  carries bytes the sending app built, so this is input from whoever sent the message, and
//  an unrestricted unarchive instantiates any `NSCoding` class this process has loaded,
//  running its `initWithCoder:` on that input. The allowlist is what every archive in a
//  real chat.db uses: a census of 72, from ten apps (Polls, Game Pigeon, Photos, Find My,
//  Apple Cash, Game Center and four other third-party apps), on macOS 27, found
//  `NSDictionary`, `NSMutableDictionary`, `NSURL`, `NSUUID` and `NSMutableData` and nothing
//  else, and all 72 decoded field-for-field the same as they had without the restriction.
//
//  A class name this process does not have at all (an app's own layout class, say) is
//  replaced by an inert placeholder rather than failing the archive: the delegate is asked
//  about an unknown name BEFORE the allowlist is checked, so the substitution keeps working
//  with secure coding on. A class this process does have and the list does not name fails
//  the decode, and the payload reads as "not an app message".

import BBCore
import Foundation
import Logging

package enum AppMessagePayload {

  /// What an app balloon carries. Everything is optional because a third-party extension
  /// writes what it likes; only `url` is reliably present, and it is where the app's own
  /// state lives.
  package struct Envelope: Equatable, Sendable {
    /// The app's payload, almost always a `data:` URL whose body the app defines.
    package let url: String?
    /// `MSSession` identifier: what ties a conversation of app messages together.
    package let sessionID: String?
    /// The app's display name, for example "Polls" or "GamePigeon".
    package let appName: String?
    /// App Store adam id, when the extension is a store app.
    package let appID: Int?
    /// The one-line summary shown where the balloon cannot render.
    package let summary: String?
    /// The template layout's caption, which is usually the human-readable invite text.
    package let caption: String?

    package init(
      url: String?, sessionID: String?, appName: String?, appID: Int?, summary: String?,
      caption: String?
    ) {
      self.url = url
      self.sessionID = sessionID
      self.appName = appName
      self.appID = appID
      self.summary = summary
      self.caption = caption
    }
  }

  /// Decodes `payload_data`. Nil when the blob is not an app-message archive.
  package static func envelope(from data: Data?) -> Envelope? {
    guard let root = root(of: data) else { return nil }
    let layout = root["userInfo"] as? [String: Any]
    return Envelope(
      url: (root["URL"] as? URL)?.absoluteString ?? root["URL"] as? String,
      sessionID: (root["sessionIdentifier"] as? UUID)?.uuidString,
      appName: root["an"] as? String,
      appID: (root["appid"] as? NSNumber)?.intValue,
      summary: root["ldtext"] as? String,
      caption: layout?["caption"] as? String
    )
  }

  /// The `ai` blob out of an archive: the balloon artwork the sending app supplied.
  ///
  /// Read through `root(of:)`, like every other field, so the allowlist applies here too.
  package static func icon(in payload: Data) -> Data? {
    guard let root = root(of: payload) else { return nil }
    return root["ai"] as? Data
  }

  /// What an app balloon's archive holds, each field under the key Messages reads it from.
  package struct Contents: Sendable {
    /// `URL`: the app's own state, which only the app reads.
    package var url: String
    /// `sessionIdentifier`: which conversation of the app this turn belongs to.
    package var sessionID: UUID
    /// `an`, the app's name.
    package var appName: String?
    /// `appid`, its App Store identifier.
    package var appID: Int?
    /// `ldtext`, the line a conversation list shows.
    package var summary: String?
    /// The template layout's caption, drawn by a device that cannot render the balloon.
    package var caption: String?
    /// `ai`, the app's artwork, when this Mac has it.
    package var icon: Data?
    /// Whether to carry `liveLayoutInfo`, so a device with the app draws it live.
    package var liveLayout: Bool

    package init(
      url: String, sessionID: UUID, appName: String?, appID: Int?, summary: String?,
      caption: String?, icon: Data? = nil, liveLayout: Bool = false
    ) {
      self.url = url
      self.sessionID = sessionID
      self.appName = appName
      self.appID = appID
      self.summary = summary
      self.caption = caption
      self.icon = icon
      self.liveLayout = liveLayout
    }
  }

  /// Builds the archive an app balloon carries, which is what `payload_data` holds.
  ///
  /// Written rather than obtained from ChatKit on purpose. `+[CKComposition
  /// compositionWithMSMessage:appExtensionIdentifier:]` resolves the extension through
  /// `IMBalloonPluginManager` and fails when it is not installed, and a Mac generally does
  /// not have a third-party iMessage app installed, since most (Game Pigeon included) ship
  /// iOS-only. The archive is a plain dictionary of Foundation types, so building it here
  /// means this server can send an app message for an extension the Mac has never seen.
  ///
  /// Secure coding on, matching Apple's own (`$version 100000`).
  package static func encode(_ contents: Contents) throws -> Data {
    var root: [String: Any] = ["sessionIdentifier": contents.sessionID as NSUUID]
    // NSURL, not a string: `-[MSMessage _payloadDataFromAppIconData:…]` writes the URL
    // object, and a reader asking for one gets nil from a string.
    if let parsed = NSURL(string: contents.url) {
      root["URL"] = parsed
    } else {
      throw AppMessageError("that payload URL cannot be represented as a URL")
    }
    if let appName = contents.appName { root["an"] = appName as NSString }
    // `ai` is the balloon's app artwork. Apple's payloads carry one; ours can only when the
    // bytes came from somewhere, since a Mac without the extension installed has no icon to
    // read. See `AppBalloonInterface`, which sources it from a message the app itself sent.
    if let icon = contents.icon, !icon.isEmpty { root["ai"] = icon as NSData }
    if let appID = contents.appID { root["appid"] = NSNumber(value: appID) }
    if let summary = contents.summary { root["ldtext"] = summary as NSString }
    if let caption = contents.caption {
      // The template layout is what a device shows when it cannot render the balloon:
      // an extension it does not have, or a Mac. Its class name travels as a string; the
      // layout object itself is not in the archive.
      root["layoutClass"] = "MSMessageTemplateLayout" as NSString
      root["userInfo"] =
        [
          "caption": caption, "subcaption": "", "secondary-subcaption": "",
          "tertiary-subcaption": "", "image-title": "", "image-subtitle": "",
        ] as NSDictionary
    }
    if contents.liveLayout { root["liveLayoutInfo"] = try liveLayoutInfo() as NSData }
    return try NSKeyedArchiver.archivedData(
      withRootObject: root as NSDictionary, requiringSecureCoding: true)
  }

  /// The archive that marks a balloon as LIVE: the receiving extension draws its own view in
  /// the transcript instead of the template. `MSMessage` writes it under `liveLayoutInfo`
  /// when its layout is an `MSMessageLiveLayout`, and the top-level `layoutClass` stays
  /// `MSMessageTemplateLayout`: the template is the live layout's alternate, what a device
  /// without the extension shows, so a caption still travels beside it.
  ///
  /// MEASURED across genuine Game Pigeon payloads: every one at format 50 or 52 carries
  /// exactly this, a 318-byte keyed archive of this dictionary, and none at 49 or below does.
  /// A balloon sent without it renders as the template on the recipient's device, which for
  /// Game Pigeon is the caption and the icon rather than the game. The nested archive is a
  /// second `NSKeyedArchiver` graph inside the first, not keys on the root, because that is
  /// the byte layout the extension reads.
  package static func liveLayoutInfo() throws -> Data {
    try NSKeyedArchiver.archivedData(
      withRootObject: ["layoutClass": "MSMessageLiveLayout", "userInfo": [:] as NSDictionary]
        as NSDictionary,
      requiringSecureCoding: true)
  }

  /// Whether an archive carries the live-layout marker: the reader's half of
  /// `liveLayoutInfo`, so a test and a client can tell a live balloon from a template one.
  package static func hasLiveLayout(in data: Data) -> Bool {
    guard let inner = root(of: data)?["liveLayoutInfo"] as? Data else { return false }
    return (root(of: inner)?["layoutClass"] as? String) == "MSMessageLiveLayout"
  }

  /// The only classes an app payload may instantiate. See the header for where the list
  /// comes from; the mutable variants are covered as subclasses.
  ///
  /// `NSArray`, `NSString`, `NSNumber`, `NSDate` and `NSNull` are not in the census and are
  /// here anyway: each is a plain value a dictionary of app fields can hold, and refusing
  /// one would lose a whole payload to a class that runs no code worth fearing.
  static let allowedClasses: [AnyClass] = [
    NSDictionary.self, NSArray.self, NSString.self, NSNumber.self, NSData.self, NSURL.self,
    NSUUID.self, NSDate.self, NSNull.self, ArchivePlaceholder.self,
  ]

  /// Where a refused archive is reported. Debug: one line per message read, and the class
  /// name in the reason is the useful part; it is not content.
  private static let logger = Logger(label: "bluebubbles.imessage.app-payload")

  /// The archive's root dictionary, or nil if this is not one.
  static func root(of data: Data?) -> [String: Any]? {
    guard let data, !data.isEmpty else { return nil }
    let root: Any?
    do {
      let unarchiver = try NSKeyedUnarchiver(forReadingFrom: data)
      unarchiver.requiresSecureCoding = true
      unarchiver.decodingFailurePolicy = .setErrorAndReturn
      let substitute = UnknownClassSubstitute()
      unarchiver.delegate = substitute
      defer { unarchiver.finishDecoding() }
      root = try unarchiver.decodeTopLevelObject(
        of: allowedClasses, forKey: NSKeyedArchiveRootObjectKey)
    } catch {
      logger.debug(
        "payload_data is not an app-message archive this server will read",
        metadata: ["reason": .string(String(describing: error))])
      return nil
    }
    return root as? [String: Any]
  }
}

/// Stands in for any archived class this process does not have. It decodes nothing and
/// keeps nothing; the top-level dictionary still comes back with the keys we read. Secure,
/// so that it can stand in during a secure unarchive.
@objc(BBAppArchivePlaceholder)
private final class ArchivePlaceholder: NSObject, NSSecureCoding {
  static var supportsSecureCoding: Bool { true }
  override init() { super.init() }
  required init?(coder: NSCoder) { super.init() }
  func encode(with coder: NSCoder) {}
}

private final class UnknownClassSubstitute: NSObject, NSKeyedUnarchiverDelegate {
  func unarchiver(
    _ unarchiver: NSKeyedUnarchiver, cannotDecodeObjectOfClassName name: String,
    originalClasses classNames: [String]
  ) -> AnyClass? {
    ArchivePlaceholder.self
  }
}

package struct AppMessageError: BBError, CustomStringConvertible, Equatable {
  package let description: String
  package init(_ description: String) { self.description = description }

  package var code: String { "app_message.unencodable" }
  package var domain: Subsystem { .messaging }
  package var title: String { "That app message could not be built" }
  package var body: String { description }
}
