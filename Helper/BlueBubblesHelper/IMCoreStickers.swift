//  IMCoreStickers
//  Stickers: placing one on a message, and reading the user's sticker store.
//
//  See `IMCoreChats.swift` for why these wrappers exist and how selectors are sourced.

import BBPrivateAPIContract
import CoreGraphics
import Foundation
import HelperShared
import ImageIO
import ObjectiveC.runtime

// MARK: - Stickers

/// The sticker model and the ChatKit objects that turn one into a sendable composition.
///
/// Every selector here was read out of Messages' own drag-and-drop send on macOS 26.5.2
/// (`-[CKChatController sendSticker:withDragTarget:draggedSticker:]` and what it calls),
/// so the objects are built the way Messages builds them rather than assembled from the
/// attachment path with a flag flipped. The difference is visible on every other device:
/// a plain attachment sent with `associatedMessageType` 1000 has no `stickerUserInfo`,
/// no `isSticker` on its transfer and no attribution, and iOS draws it as a broken
/// attachment rather than a sticker.
///
/// The chain, in the order Messages runs it:
///
///     IMSticker  ──▶  +[IMSticker userInfoDictionaryWithLayoutIntent:…]   (the geometry)
///                ──▶  -[CKMediaObjectManager mediaObjectWithSticker:stickerUserInfo:]
///                        copies the file into ChatKit's staging area, creates the
///                        transfer through -[CKIMFileTransfer initWithStickerFileURL:…]
///                        (isSticker = YES, stickerUserInfo, attributionInfo), registers
///                        it with IMFileTransferCenter
///                ──▶  +[CKComposition stickerCompositionWithMediaObjects:]
///                ──▶  IMMessage (IMMessageBuilder.sticker)
///                ──▶  -[CKConversation sendMessage:newComposition:NO]
enum IMStickers {

  /// The pack every user-made sticker belongs to.
  ///
  /// Read from the `pid` of received stickers and from the attribution row Messages writes
  /// for its own: user-generated stickers (the ones lifted out of a photo) are attributed
  /// to the built-in Stickers extension, and this is its plugin identifier. It doubles as
  /// the balloon bundle id, which is what `mediaObjectWithSticker:` looks up to attach the
  /// "Stickers" attribution that the sticker detail sheet shows on the receiving device.
  static let userGeneratedPackID =
    "com.apple.messages.MSMessageExtensionBalloonPlugin:0000000000:"
    + "com.apple.Stickers.UserGenerated.MessagesExtension"

  /// An `IMSticker` for a file on disk.
  ///
  /// ObjC: `-[IMSticker initWithStickerID:stickerPackID:fileURL:accessibilityLabel:
  /// accessibilityName:moodCategory:stickerName:]`. The sticker id is a fresh UUID with
  /// the file's extension, which is the shape Messages uses for its own (`sid` on the
  /// attachment row is `<UUID>.heic`); it identifies the sticker in recents and in the
  /// dedup of the receiving device's sticker drawer, so it must not repeat across sends.
  ///
  /// TWO GENERATIONS. `accessibilityName:` was inserted **in the middle** of the keyword
  /// list in macOS 15, right after `accessibilityLabel:`:
  ///
  ///   15, 26    …fileURL:accessibilityLabel:accessibilityName:moodCategory:stickerName:
  ///   14        …fileURL:accessibilityLabel:moodCategory:stickerName:
  ///
  /// so the older form takes one fewer argument, not the same arguments under another name.
  /// Calling only the newer meant stickers did not send at all on Sonoma
  /// (`docs/MACOS_COMPATIBILITY.md` §3b, "Send a sticker"). Every argument after the URL
  /// is `NSNull` here:
  /// Messages leaves them nil for a user-generated sticker, which is why dropping one
  /// changes nothing about the sticker that gets built.
  static func sticker(path: String) throws -> AnyObject {
    guard FileManager.default.fileExists(atPath: path) else {
      throw PrivateAPIError.notFound("no file at \(path)")
    }
    let type: AnyClass = try IMCoreRuntime.requireClass("IMSticker")
    let url = URL(fileURLWithPath: path)
    let extensionPart = url.pathExtension.isEmpty ? "" : "." + url.pathExtension
    let stickerID = UUID().uuidString + extensionPart

    let leading: [Any] = [stickerID, userGeneratedPackID, url as NSURL]
    let candidates: [(String, [Any])] = [
      (
        "initWithStickerID:stickerPackID:fileURL:accessibilityLabel:accessibilityName:"
          + "moodCategory:stickerName:",
        leading + [NSNull(), NSNull(), NSNull(), NSNull()]
      ),
      (
        "initWithStickerID:stickerPackID:fileURL:accessibilityLabel:moodCategory:"
          + "stickerName:",
        leading + [NSNull(), NSNull(), NSNull()]
      ),
    ]
    // Asked of the CLASS: which initializer this release has is the question, and an
    // uninitialized allocation is never vended to ask it of. See `IMCoreRuntime.create`.
    let (selector, arguments) = try IMCoreRuntime.requireInstancesResponding(
      type, among: candidates)
    let sticker = try IMCoreRuntime.create(type, selector, arguments)
    // What `mediaObjectWithSticker:` looks up for attribution. Set separately because the
    // initializer has no parameter for it.
    if IMCoreRuntime.responds(sticker, to: "setBallonBundleID:") {
      // An effect, best effort: attribution, which the sticker sends without.
      _ = try? IMCoreRuntime.invoke(sticker, "setBallonBundleID:", [userGeneratedPackID])
    }
    return sticker
  }

  /// The `stickerUserInfo` dictionary: where the sticker sits on its parent.
  ///
  /// ObjC: `+[IMSticker userInfoDictionaryWithLayoutIntent:parentPreviewWidth:xScalar:
  /// yScalar:scale:rotation:initialFrameIndex:stickerPositionVersion:externalURI:]`,
  /// which writes the `sli`/`spw`/`sxs`/`sys`/`ssa`/`sro`/`safi`/`spv`/`suri` keys.
  /// Messages passes layout intent 0, frame index 0 and position version 0 for a dropped
  /// sticker, and so does this. The external URI is `[sticker getSafeExternalURI]` there:
  /// a string, EMPTY for a sticker with no App Store origin, and it must be a string: the
  /// builder puts all ten values in a dictionary literal, and nil raises
  /// `attempt to insert nil object from objects[9]` (measured).
  ///
  /// TWO GENERATIONS, and unlike the initializer above the difference is at the END:
  /// `externalURI:` was appended in macOS 15. Sonoma's longest form stops at
  /// `stickerPositionVersion:`, so it takes eight values rather than nine and the
  /// dictionary it builds simply has no `suri` key, which is what a Sonoma sticker
  /// legitimately looks like, since `externalURI` is empty for a user-generated one
  /// anyway. `docs/MACOS_COMPATIBILITY.md` §3b, "Send a sticker".
  static func userInfo(placement: StickerPlacement) throws -> AnyObject {
    let type: AnyClass = try IMCoreRuntime.requireClass("IMSticker")
    let geometry: [Any] = [
      UInt(0), placement.parentPreviewWidth, placement.xScalar, placement.yScalar,
      placement.scale, placement.rotation, UInt(0), UInt(0),
    ]
    let candidates: [(String, [Any])] = [
      (
        "userInfoDictionaryWithLayoutIntent:parentPreviewWidth:xScalar:yScalar:scale:"
          + "rotation:initialFrameIndex:stickerPositionVersion:externalURI:",
        geometry + [""]
      ),
      (
        "userInfoDictionaryWithLayoutIntent:parentPreviewWidth:xScalar:yScalar:scale:"
          + "rotation:initialFrameIndex:stickerPositionVersion:",
        geometry
      ),
    ]
    let (selector, arguments) = try IMCoreRuntime.requireResponding(
      type as AnyObject, among: candidates)
    guard
      let dictionary = try IMCoreRuntime.invoke(type as AnyObject, selector, arguments)
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "IMSticker produced no sticker user info")
    }
    return dictionary
  }

  /// The ChatKit media object wrapping a sticker transfer.
  ///
  /// ObjC: `-[CKMediaObjectManager mediaObjectWithSticker:stickerUserInfo:]`. This is the
  /// step that does the work the attachment path does by hand elsewhere: it copies the
  /// file into ChatKit's own staging directory, creates the transfer through
  /// `initWithStickerFileURL:…` (which is where `isSticker`, `stickerUserInfo` and the
  /// attribution land on the `IMFileTransfer`) and registers it with the transfer center.
  /// It logs and returns nil when any of that fails, so nil here is reported rather than
  /// sent.
  static func mediaObject(sticker: AnyObject, userInfo: AnyObject) throws -> AnyObject {
    let manager = try IMCoreRuntime.sharedInstance(ofClass: "CKMediaObjectManager")
    guard
      let media = try IMCoreRuntime.invoke(
        manager, "mediaObjectWithSticker:stickerUserInfo:", [sticker, userInfo]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(
        reason:
          "ChatKit would not build a media object for the sticker: the file may not be an "
          + "image, or could not be copied into Messages' container"
      )
    }
    return media
  }

  /// ObjC: `+[CKComposition stickerCompositionWithMediaObjects:]`, which is
  /// `compositionWithMediaObjects:subject:nil` under a name that says what it is for.
  static func composition(media: AnyObject) throws -> AnyObject {
    let type: AnyClass = try IMCoreRuntime.requireClass("CKComposition")
    guard
      let composition = try IMCoreRuntime.invoke(
        type as AnyObject, "stickerCompositionWithMediaObjects:", [[media]]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "could not build a sticker composition")
    }
    return composition
  }

  /// The message text a composition sends as: the attachment placeholder character
  /// carrying the transfer GUID as an attribute.
  ///
  /// ObjC: `-[CKComposition superFormatText:]`, called with a NULL out-pointer. Messages
  /// passes a real one to collect the transfer GUIDs; the GUID is read off the media
  /// object instead, because the invocation bridge only writes nil into pointer arguments
  /// (and rightly; see `BBSetArgument`). Same text either way.
  static func superFormatText(_ composition: AnyObject) throws -> NSAttributedString {
    guard
      let text = try IMCoreRuntime.invoke(composition, "superFormatText:", [NSNull()])
        as? NSAttributedString
    else {
      throw PrivateAPIError.rejectedByMessages(
        reason: "the sticker composition produced no message text")
    }
    return text
  }

  /// The range of a message part within its message's text.
  ///
  /// ObjC: `-[IMMessagePartChatItem messagePartRange]`. A struct return, which is why the
  /// invocation bridge boxes those as `NSValue`.
  static func partRange(_ part: AnyObject) throws -> NSRange {
    guard let value = try IMCoreRuntime.invoke(part, "messagePartRange") as? NSValue else {
      throw PrivateAPIError.rejectedByMessages(reason: "that message part reports no range")
    }
    return value.rangeValue
  }
}

// MARK: - The sticker store

/// Writing into this Mac's sticker store, which is what puts a sticker in the picker.
///
/// The store is `stickers.stickerdb` inside the `com.apple.stickersd.group` container, owned
/// by `stickersd`. READING it needs none of this: the server opens that SQLite file
/// directly, so listing stickers works on a Mac with no helper at all (see
/// `StickerLibrary`). Writing does: the container is entitled to the group, and Messages
/// holds that entitlement while this server does not.
///
/// The only write Messages exposes is a DONATION to recents:
///
///     -[_STKMessagesObjCStoreFacade
///         donateStickerToRecentsWithIdentifier:representations:stickerEffectEnum:
///         externalURI:name:accessibilityName:metadata:attributionInfo:error:]
///
/// which is what Messages itself calls after sending a sticker. There is no "add to the
/// saved library" call on the facade, and that asymmetry is real rather than an oversight
/// on our part: saved stickers are created by the Stickers extension lifting a subject out
/// of a photo, which is a UI flow, not an API. `docs/STICKER_LIBRARY.md` records the
/// measurements.
enum IMStickerStore {

  /// Stickers.framework is private and may not be loaded until the picker is first opened.
  private static let frameworkPath =
    "/System/Library/PrivateFrameworks/Stickers.framework/Stickers"

  private static func requireStickersClass(_ name: String) throws -> AnyClass {
    if let found = IMCoreRuntime.lookUpClass(name) { return found }
    _ = dlopen(frameworkPath, RTLD_NOW)
    return try IMCoreRuntime.requireClass(name)
  }

  /// `requireStickersClass`, for `IMStickerRemoval`, which needs the framework loaded so that
  /// its service protocol is registered.
  static func requireStickersClassForRemoval(_ name: String) throws -> AnyClass {
    try requireStickersClass(name)
  }

  /// The role the store files a single-image sticker under.
  ///
  /// Messages writes TWO representations for a sticker it made itself (a `still` HEIC at
  /// full size and a `keyboard` PNG preview) and NO role at all (an empty string) for the
  /// emoji and Genmoji rows. A single uploaded image is the second shape, so the role is
  /// left empty rather than claimed to be a still of something with no keyboard preview.
  static let singleImageRole = ""

  /// One representation over an image's bytes.
  ///
  /// **`_STKStickerUIStickerRepresentation`, not `STKStickerRepresentation`**, and the
  /// difference is not cosmetic. `STKStickerRepresentation` is the archivable model, and its
  /// `-init` is a Swift **unimplemented initializer**: it loads the strings
  /// `"Stickers.Representation"` and `"init()"` and executes `brk #0x1`. Calling it does not
  /// fail, it TRAPS: measured, and it took Messages down with `EXC_BREAKPOINT` at
  /// `Stickers` + 0x7306c, which is that `brk` exactly.
  ///
  /// The type the donation actually wants was read out of the facade itself:
  /// `-donateStickerToRecentsWithIdentifier:…` calls `type metadata accessor for
  /// Stickers._STKStickerUIStickerRepresentation` at +76, before it touches anything else.
  /// That class has a real, complete initializer (`-initWithData:type:size:role:`) which
  /// is why nothing here needs setters.
  static func representation(data: Data, role: String = singleImageRole) throws -> AnyObject {
    let type: AnyClass = try requireStickersClass("_STKStickerUIStickerRepresentation")
    let (uti, size) = try Self.describe(data)
    return try IMCoreRuntime.create(
      type, "initWithData:type:size:role:",
      [data as NSData, uti, NSValue(size: size), role]
    )
  }

  /// The image's uniform type identifier and pixel size, read from the bytes.
  ///
  /// Read rather than taken from the filename: the store records a UTI per representation
  /// and a size it draws with, and a client that uploads a PNG named `.heic` should not end
  /// up with a row that lies about either. ImageIO is the same decoder Messages uses.
  private static func describe(_ data: Data) throws -> (uti: String, size: CGSize) {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
      let uti = CGImageSourceGetType(source) as String?
    else {
      throw PrivateAPIError.invalidRequest(
        "that file is not an image any installed decoder recognizes")
    }
    let properties =
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
    let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
    let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
    guard width > 0, height > 0 else {
      throw PrivateAPIError.invalidRequest("that image reports no dimensions")
    }
    return (uti, CGSize(width: width, height: height))
  }

  /// Attribution: who this sticker came from, shown on the sticker detail sheet.
  ///
  /// Attributed to the built-in Stickers extension, the same as `IMStickers` uses for a
  /// send, because that is what a sticker made on this Mac genuinely is as far as the
  /// receiving device can tell.
  static func attribution() throws -> AnyObject {
    let type: AnyClass = try requireStickersClass("_STKStickerAttributionInfo")
    return try IMCoreRuntime.create(
      type, "initWithAdamID:bundleIdentifier:name:",
      [NSNull(), IMStickers.userGeneratedPackID, "Stickers"]
    )
  }

  /// Donates a sticker to recents, and answers with the identifier the store filed it under.
  ///
  /// The identifier is minted here rather than by the store (the selector takes it) and
  /// the external URI is built in the store's own `sticker:///user/identifier/<UUID>` shape,
  /// which is what every user-generated row in `stickers.stickerdb` carries.
  static func donateToRecents(
    data: Data, name: String?, accessibilityName: String?
  ) throws -> (identifier: UUID, externalURI: String) {
    let type: AnyClass = try requireStickersClass("_STKMessagesObjCStoreFacade")
    let facade = try IMCoreRuntime.create(type, "init")

    let identifier = UUID()
    let externalURI = "sticker:///user/identifier/\(identifier.uuidString)"
    let representation = try representation(data: data)

    // -1 is what every row Messages wrote for a plain sticker carries; 0 is what the two
    // rows with an effect carry. No effect is the honest value for an uploaded image.
    let noEffect = Int64(-1)
    let result = try IMCoreRuntime.invoke(
      facade,
      "donateStickerToRecentsWithIdentifier:representations:stickerEffectEnum:externalURI:"
        + "name:accessibilityName:metadata:attributionInfo:error:",
      [
        // A STRING, not an NSUUID. Measured: passing the UUID object raises
        // `-[__NSConcreteUUID length]: unrecognized selector`, so the facade takes the
        // uppercase dashed form the store's own `ZEXTERNALURI` rows use.
        identifier.uuidString, [representation], noEffect, externalURI,
        name ?? "", accessibilityName ?? "", NSNull(), try attribution(), NSNull(),
      ]
    )

    // The selector returns BOOL and reports why through its `error` out-parameter, which
    // the invocation bridge cannot fill in, so a false here is reported as a refusal
    // rather than dressed up with a reason we do not have.
    if let answered = result as? NSNumber, !answered.boolValue {
      throw PrivateAPIError.rejectedByMessages(
        reason:
          "the sticker store refused the donation: the image may not be a type Stickers "
          + "reads, or stickersd may not be running"
      )
    }
    return (identifier, externalURI)
  }
}

// MARK: - Removing from the store

/// Removing rows from the sticker store, through `stickersd`.
///
/// No facade above offers a removal. `stickersd` does, on its `com.apple.stickers.api` mach
/// service, as `-[Stickers.RemoteStickersAPIProtocol removeStickersWithIdentifiers:withReply:]`
/// (dumped in the `Messages stickerstore` group), and the framework's own data mapper reaches
/// the store through it. Measured on macOS 27.0.1:
///
///   - The service checks each client for the boolean `com.apple.private.stickers`
///     entitlement. An ordinary process is dropped before it is answered at all, even the
///     service's echo method. Messages holds the entitlement and a mach-lookup exception for
///     the service, which is why this runs here and not in the server.
///   - The method's extended type encoding is `v@:@"NSArray"@?<v@?@"NSError">`: an array of
///     identifiers and a reply with one optional error. So the reply block below takes
///     exactly one object, which is what keeps a wrong arity from reading a stray register.
///
/// The identifiers go as `NSUUID`, the type `STKSticker.identifier` has. The store mirrors
/// the saved shelf through iCloud, and `stickersd` owns that mirroring, so a removal here is
/// a removal on every device.
/// `@MainActor` so lazy framework loading and XPC proxy setup stay on Messages' main queue
/// rather than hopping to the cooperative thread pool before suspending on the reply.
@MainActor
enum IMStickerRemoval {

  nonisolated static let serviceName = "com.apple.stickers.api"
  nonisolated static let protocolName = "Stickers.RemoteStickersAPIProtocol"
  nonisolated static let selector = "removeStickersWithIdentifiers:withReply:"

  static func remove(_ identifiers: [UUID]) async throws {
    // One latch for both ways the call can end: the reply, and the proxy's error handler
    // when the service cannot be reached at all.
    let latch = ResumeOnce<CompletionReply>()
    // Set up and sent synchronously. A missing protocol, or a selector the proxy does not
    // answer, throws `IMCoreLookupError`, which `HelperDispatch.perform` reports as
    // `unavailableOnThisOS`, as anywhere else.
    let (connection, pending): (NSXPCConnection, PendingCompletion) = try {
      // The protocol is registered by Stickers.framework, which Messages may not have
      // loaded until its picker is first opened.
      _ = try IMStickerStore.requireStickersClassForRemoval("STKSticker")
      let api = try IMCoreRuntime.requireProtocol(protocolName)
      let connection = NSXPCConnection(machServiceName: serviceName, options: [])
      connection.remoteObjectInterface = NSXPCInterface(with: api)
      connection.resume()
      let proxy =
        connection.remoteObjectProxyWithErrorHandler { error in
          latch.finish(CompletionReply(outcome: .failed(error)))
        } as AnyObject
      do {
        // `.error`, `^(NSError *error)`: the method's extended encoding above.
        let pending = try CompletionBridge.start(
          proxy, selector, leading: [identifiers.map { $0 as NSUUID } as NSArray],
          shape: .error, finishing: latch)
        return (connection, pending)
      } catch {
        connection.invalidate()
        throw error
      }
    }()
    defer { connection.invalidate() }

    // Bounded, as every completion in the helper is. A removal is a few rows of Core Data.
    // Only a domain and a code reach the reason, never the error's own text.
    let reply = await pending.wait(timeout: .seconds(20))
    switch reply.outcome {
    case .completed:
      guard let refusal = reply.error as? NSError else { return }
      throw PrivateAPIError.rejectedByMessages(
        reason: "the sticker store refused the removal (\(refusal.domain) \(refusal.code))")
    case .failed(let error):
      let failure = error as NSError
      throw PrivateAPIError.rejectedByMessages(
        reason: "the sticker service could not be reached (\(failure.domain) \(failure.code))")
    case .timedOut:
      throw PrivateAPIError.rejectedByMessages(
        reason: "the sticker service did not answer the removal within 20 seconds")
    }
  }
}
