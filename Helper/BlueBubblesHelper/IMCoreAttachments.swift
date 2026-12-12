//  IMCoreAttachments
//  Sending files: the transfer objects Messages moves, and the compositions that carry them.
//
//  See `IMCoreChats.swift` for why these wrappers exist and how selectors are sourced.

import BBPrivateAPIContract
import CoreGraphics
import Foundation
import HelperShared
import ObjectiveC.runtime

enum IMFileTransfers {

  struct Prepared {
    let guid: String
    let filename: String
  }

  static func center() throws -> AnyObject {
    try IMCoreRuntime.sharedInstance(
      ofClass: "IMFileTransferCenter",
      accessors: ["sharedInstance", "sharedCenter", "defaultCenter"]
    )
  }

  static func register(path: String, chatGUIDHint: String? = nil) throws -> Prepared {
    guard FileManager.default.fileExists(atPath: path) else {
      throw PrivateAPIError.notFound("no file at \(path)")
    }
    let center = try center()
    let source = URL(fileURLWithPath: path)
    let filename = source.lastPathComponent

    guard
      let guid = try IMCoreRuntime.send(
        center, "guidForNewOutgoingTransferWithLocalURL:", source as NSURL
      ) as? String
    else {
      throw PrivateAPIError.rejectedByMessages(
        reason:
          "IMFileTransferCenter would not create a transfer for \(path)"
      )
    }
    BlueBubblesHelper.log.info("imcore-attach: 1/4 transfer guid=\(guid)")

    guard let transfer = try IMCoreRuntime.send(center, "transferForGUID:", guid) else {
      throw PrivateAPIError.rejectedByMessages(reason: "transfer \(guid) could not be read back")
    }

    // Step 2-3. Reported rather than silently skipped: a missing attachment gives no hint
    // which step lost it.
    do {
      let controller = try IMCoreRuntime.sharedInstance(
        ofClass: "IMDPersistentAttachmentController"
      )
      // MEASURED on macOS 26: the reference's `storeAtExternalPath:YES` returns nil,
      // and `NO` returns a real path inside Messages' container. The variants are kept
      // in this order because which one answers has changed between releases, and a
      // nil path is indistinguishable from a missing selector without trying.
      //
      // Getting a path is still not enough: copying into it is denied by the sandbox.
      // See `IMCoreBridge.sendAttachment`.
      var returned: Any?
      for (label, args) in [
        ("nil-chat/hq/external", [transfer, filename, true, NSNull(), true] as [Any]),
        ("nil-chat/hq/internal", [transfer, filename, true, NSNull(), false] as [Any]),
        ("nil-chat/sd/external", [transfer, filename, false, NSNull(), true] as [Any]),
        ("chat/hq/external", [transfer, filename, true, chatGUIDHint ?? NSNull(), true] as [Any]),
      ] {
        // One candidate of several: a failure moves on to the next shape of the call.
        let candidate = try? IMCoreRuntime.invoke(
          controller,
          "_persistentPathForTransfer:filename:highQuality:chatGUID:storeAtExternalPath:",
          args
        )
        // Whether the variant answered, never what it answered: the answer is a path
        // inside the user's home directory, which names them.
        let answered = (candidate as? String).map { !$0.isEmpty } ?? false
        BlueBubblesHelper.log.info(
          "imcore-attach: 2/4 variant \(label) -> \(answered ? "a path" : "nothing")")
        if answered {
          returned = candidate
          break
        }
      }
      guard let persistentPath = returned as? String, !persistentPath.isEmpty else {
        throw PrivateAPIError.rejectedByMessages(reason: "no persistent path variant answered")
      }

      let destination = URL(fileURLWithPath: persistentPath)
      try FileManager.default.createDirectory(
        at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
      )
      if FileManager.default.fileExists(atPath: persistentPath) {
        try? FileManager.default.removeItem(at: destination)
      }
      try FileManager.default.copyItem(at: source, to: destination)

      try IMCoreRuntime.invoke(center, "retargetTransfer:toPath:", [guid, persistentPath])
      // An effect, best effort: the retarget above is what moved the transfer.
      _ = try? IMCoreRuntime.invoke(transfer, "setLocalURL:", [destination as NSURL])
      BlueBubblesHelper.log.info("imcore-attach: 3/4 copied and retargeted")
    } catch {
      // Loud, and NOT fatal: registering where the file stands is worth trying, and a
      // logged reason is what the last attempt lacked.
      // The domain and code, not the description: a Foundation file error's description
      // spells out both paths it was copying between.
      let failure = error as NSError
      BlueBubblesHelper.log.error(
        "imcore-attach: 2-3/4 FAILED: \(failure.domain) \(failure.code). Registering in place."
      )
    }

    try IMCoreRuntime.invoke(center, "registerTransferWithDaemon:", [guid])
    BlueBubblesHelper.log.info("imcore-attach: 4/4 registered")
    return Prepared(guid: guid, filename: filename)
  }

  /// The attributed run standing in for the attachment.
  ///
  /// A bare U+FFFC is not enough: the character reserves the position and these attributes
  /// are what bind the transfer to it.
  static func attachmentRun(_ prepared: Prepared, partIndex: Int) -> NSAttributedString {
    NSAttributedString(
      string: "\u{FFFC}",
      attributes: [
        .init("__kIMFileTransferGUIDAttributeName"): prepared.guid,
        .init("__kIMFilenameAttributeName"): prepared.filename,
        .init("__kIMMessagePartAttributeName"): partIndex,
        .init("__kIMBaseWritingDirectionAttributeName"): "-1",
      ]
    )
  }

  static func textRun(_ text: String, mention: String?, partIndex: Int) -> NSAttributedString {
    var attributes: [NSAttributedString.Key: Any] = [
      .init("__kIMBaseWritingDirectionAttributeName"): "-1",
      .init("__kIMMessagePartAttributeName"): partIndex,
    ]
    if let mention, !mention.isEmpty {
      attributes[.init("__kIMMentionConfirmedMention")] = mention
    }
    return NSAttributedString(string: text, attributes: attributes)
  }
}

/// ChatKit compositions: how a message with attachments is actually assembled.
///
/// Not raw IMCore: building an `IMMessage` directly and naming file transfers by GUID sends
/// the message and attaches nothing: verified against chat.db, where the message arrives
/// with `cache_has_attachments = 0` and no attachment row at all.
///
/// ChatKit is what Messages itself uses, and `CKMediaObjectManager` does the whole job:
/// transcoding, the persistent copy into the daemon's store, and registering the transfer.
/// Reproducing those steps by hand does not work; the shipping helper uses compositions
/// too.
enum CKCompositions {

  /// An empty composition, optionally with a subject.
  ///
  /// Empty rather than seeded with the text, because parts are appended IN ORDER and a
  /// multipart message interleaves text and attachments.
  static func empty(subject: NSAttributedString?) throws -> AnyObject {
    let type: AnyClass = try IMCoreRuntime.requireClass("CKComposition")
    return try IMCoreRuntime.create(
      type, "initWithText:subject:",
      [NSAttributedString(string: ""), subject ?? NSNull()]
    )
  }

  /// Puts the file where the transfer says it lives, then tells the daemon about it.
  ///
  /// MEASURED on macOS 26. `mediaObjectWithFileURL:filename:transcoderUserInfo:` allocates
  /// a transfer and computes a `localPath` under Messages' own container tmp, but it does
  /// **not** copy the bytes there: the transfer reports `existsAtLocalPath = 0`,
  /// `totalBytes = 0`, `isFileURLFinalized = 0`. Messages' own UI reaches that copy through
  /// its transcode/preview pipeline, which a headless caller never drives. A message sent
  /// in that state carries a valid transfer GUID with nothing behind it, so imagent writes
  /// no attachment row and reports no error: the exact silent no-op this path produced.
  ///
  /// This is the ChatKit counterpart of IMCore's `_persistentPathForTransfer:` copy. That
  /// one is unusable here because its destination is `~/Library/Messages/Attachments`,
  /// outside Messages' sandbox: copying there fails with `NSCocoaErrorDomain 513`. This
  /// destination is inside the container we are running in, so the write is permitted.
  static func stageBytes(for media: AnyObject, from source: String) throws {
    guard let guid = IMCoreRuntime.readString(media, "transferGUID") else {
      throw PrivateAPIError.rejectedByMessages(reason: "the media object has no transfer GUID")
    }
    let center = try IMFileTransfers.center()
    guard let transfer = try IMCoreRuntime.send(center, "transferForGUID:", guid),
      let destination = IMCoreRuntime.readString(transfer, "localPath"),
      !destination.isEmpty
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "transfer \(guid) has no local path")
    }

    let manager = FileManager.default
    if !manager.fileExists(atPath: destination) {
      try manager.createDirectory(
        at: URL(fileURLWithPath: destination).deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try Self.place(source, at: destination)
    }

    // Only now is there anything for the daemon to pick up.
    try IMCoreRuntime.invoke(center, "registerTransferWithDaemon:", [guid])
  }

  /// Puts the file where the transfer expects it, cloning rather than copying where it can.
  ///
  /// **This runs on Messages.app's main thread and cannot simply move off it.**
  /// `IMCoreBridge` is `@MainActor`, and the send path's header explains at length why the
  /// composition and the send must not be separated by a suspension. So a `copyItem` here
  /// froze the user's Messages interface for as long as the copy took, which for a video
  /// sent through `POST /message/attachment` is seconds.
  ///
  /// `copyfile` with `COPYFILE_CLONE_FORCE` makes that O(1) on APFS: the destination is a
  /// copy-on-write clone, no bytes move, and the source may be deleted afterwards with the
  /// clone unaffected. Every supported Mac boots APFS, and the source is written by this
  /// server into its own directory, so the common case is same-volume and costs a syscall.
  ///
  /// The fallback is the honest part. A clone needs one APFS volume: a source on an external
  /// disk, a network mount or a non-APFS volume cannot be cloned, and there the bytes are
  /// copied and the interface does stall. That case is not fixed here, because fixing it
  /// means restructuring the send around a suspension the file argues against. It is
  /// narrower than what it replaces, and it is stated rather than hidden.
  static func place(_ source: String, at destination: String) throws {
    if copyfile(source, destination, nil, copyfile_flags_t(COPYFILE_CLONE_FORCE)) == 0 {
      return
    }
    // Not an error worth reporting on its own: a clone is an optimization, and every
    // reason it can fail (different volumes, a filesystem without clones) is one a plain
    // copy handles.
    try FileManager.default.copyItem(atPath: source, toPath: destination)
  }

  /// An app balloon that carries an image, built the way Messages builds its own.
  ///
  /// **Not an `IMMessage` with the transfer listed in `fileTransferGUIDs`.** MEASURED on
  /// macOS 27: that message reached the daemon with the file whole in the store and failed
  /// anyway, `error = 34`, the transfer in state 6, nothing delivered. A transfer only the
  /// GUID list names is one the send never uploads.
  ///
  /// So the image goes where an extension's image goes: on a plugin payload, beside the
  /// archived `MSMessage` and the balloon's bundle id, wrapped in a composition. ChatKit
  /// then registers the attachment, writes the text that references it, and decides whether
  /// it is hidden (`shouldHideAttachments` is read-only, derived by Messages itself), which
  /// is everything the hand-built message got wrong. It needs no extension installed: the
  /// payload carries the bundle id and the bytes, and nothing here asks the plugin manager.
  /// The class method that wraps a plugin payload in a composition, newest spelling first.
  /// Sonoma's `CKComposition` has only the underscored one, which 15, 26 and 27 still carry
  /// beside the public spelling with the same shape (`docs/headers/`). The send has run on
  /// 27.0.1 only, so the Sonoma rung is the dump's answer and not yet a measured send.
  static let shelfCompositionBuilders = [
    "compositionWithShelfPluginPayload:", "_compositionWithShelfPluginPayload:",
  ]

  static func appBalloon(
    balloonBundleID: String, payload: Data, imagePath: String, summary: String?
  ) throws -> AnyObject {
    guard FileManager.default.fileExists(atPath: imagePath) else {
      throw PrivateAPIError.rejectedByMessages(
        reason: "the preview image is not where it was staged")
    }
    // ChatKit's subclass, not `IMPluginPayload` itself. MEASURED: the composition calls
    // `-__ck_urlFromTextBodyForRichLink` on what it is given, which only the subclass has,
    // so a bare `IMPluginPayload` raises `NSInvalidArgumentException` before anything is
    // sent. The setters below are the superclass's, inherited.
    let pluginPayload = try IMCoreRuntime.create(
      try IMCoreRuntime.requireClass("CKBrowserItemPayload"), "init")
    try IMCoreRuntime.invoke(pluginPayload, "setPluginBundleID:", [balloonBundleID])
    try IMCoreRuntime.invoke(pluginPayload, "setData:", [payload as NSData])
    try IMCoreRuntime.invoke(
      pluginPayload, "setAttachments:", [[URL(fileURLWithPath: imagePath) as NSURL] as NSArray])
    if let summary, !summary.isEmpty {
      try IMCoreRuntime.invoke(pluginPayload, "setBreadcrumbText:", [summary])
    }
    let type: AnyClass = try IMCoreRuntime.requireClass("CKComposition")
    let builder = try IMCoreRuntime.requireResponding(
      type as AnyObject, among: shelfCompositionBuilders)
    guard
      let composition = try IMCoreRuntime.invoke(type as AnyObject, builder, [pluginPayload])
    else {
      throw PrivateAPIError.rejectedByMessages(
        reason: "ChatKit would not build a composition for the balloon")
    }
    return composition
  }

  /// Appends a file. ChatKit handles the transfer registration itself.
  static func appendingMedia(_ composition: AnyObject, path: String) throws -> AnyObject {
    guard FileManager.default.fileExists(atPath: path) else {
      throw PrivateAPIError.notFound("no file at \(path)")
    }
    let manager = try IMCoreRuntime.sharedInstance(ofClass: "CKMediaObjectManager")
    guard
      let media = try IMCoreRuntime.invoke(
        manager, "mediaObjectWithFileURL:filename:transcoderUserInfo:",
        [URL(fileURLWithPath: path) as NSURL, NSNull(), NSNull()]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "ChatKit would not accept \(path) as media")
    }
    try stageBytes(for: media, from: path)
    guard
      let appended = try IMCoreRuntime.invoke(
        composition, "compositionByAppendingMediaObject:", [media]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "could not append the attachment")
    }
    return appended
  }

  /// One part's text, carrying a confirmed mention when there is one and any inline styles
  /// or effects the part asked for (`TextFormattingAttributes`).
  static func textRun(
    _ text: String, mention: String?, formatting: [FormattedRange] = []
  ) -> NSMutableAttributedString {
    let run = NSMutableAttributedString(string: text)
    if let mention, !mention.isEmpty {
      run.addAttributes(
        [.init("__kIMMentionConfirmedMention"): mention],
        range: NSRange(location: 0, length: run.length)
      )
    }
    TextFormattingAttributes.apply(formatting, to: run)
    return run
  }

  /// What a multipart message is appended to its composition as, in order.
  enum Segment {
    case text(NSAttributedString)
    case media(path: String)
  }

  /// The parts of a multipart message, with every run of consecutive text parts joined
  /// into ONE attributed string.
  ///
  /// **`compositionByAppendingText:` starts a new line when the composition already ends
  /// in text.** Measured on macOS 27 by loading ChatKit into a scratch process: appending
  /// `"hey "`, `"Name"` and `" whatsup?"` one call at a time gives `"hey \nName\n whatsup?"`,
  /// and appending the three as one string gives `"hey Name whatsup?"` with the mention
  /// attribute still on exactly `"Name"`. A client sends an inline mention as exactly that
  /// three-part shape, so appending part by part put every mention on a line of its own.
  /// Media still goes in through its own append: a text part after an attachment is a new
  /// line in Messages' own composer too.
  ///
  /// Each joined run goes through `tagWholeRun(_:partIndex:)` before it is returned.
  static func segments(of parts: [MessagePart]) -> [Segment] {
    var segments: [Segment] = []
    var pending: NSMutableAttributedString?
    func flushText() {
      guard let text = pending else { return }
      tagWholeRun(text, partIndex: segments.count)
      segments.append(.text(text))
      pending = nil
    }
    for part in parts {
      if let path = part.attachmentPath, !path.isEmpty {
        flushText()
        segments.append(.media(path: path))
      } else if let text = part.text, !text.isEmpty {
        let run = textRun(text, mention: part.mention, formatting: part.formatting)
        if let pending {
          pending.append(run)
        } else {
          pending = run
        }
      }
    }
    flushText()
    return segments
  }

  /// Gives a joined text run ONE message part: every character, or none.
  ///
  /// `TextFormattingAttributes.apply` tags a part only when that part has formatting, so a
  /// run joined from a formatted word, a plain `" "` and another formatted word would carry
  /// the tag on the words and not on the space. Every attributed body Messages writes itself
  /// tags each character of a text part, spaces included, and a run that is half tagged is a
  /// shape Messages never produces, so it is not sent either: if any character carries the
  /// tag, the whole run does. A run with no tag anywhere is left exactly as it was, and
  /// ChatKit numbers it itself.
  ///
  /// The index is the segment's position, counting text runs and attachments alike, which is
  /// how Messages numbers the parts of the rows it writes (an attachment then text is 0 then
  /// 1, text then an attachment is 0 then 1). For the first segment that is the 0 `apply`
  /// writes; after an attachment `apply`'s 0 would name the attachment's part, so it is
  /// replaced.
  static func tagWholeRun(_ run: NSMutableAttributedString, partIndex: Int) {
    let key = NSAttributedString.Key(TextFormattingAttributes.partAttributeName)
    let whole = NSRange(location: 0, length: run.length)
    var tagged = false
    run.enumerateAttribute(key, in: whole) { value, _, stop in
      if value != nil {
        tagged = true
        stop.pointee = true
      }
    }
    guard tagged else { return }
    run.addAttribute(key, value: partIndex, range: whole)
  }

  /// Appends a text run built by `textRun(_:mention:formatting:)` or `segments(of:)`.
  static func appendingText(_ composition: AnyObject, _ run: NSAttributedString) throws
    -> AnyObject
  {
    guard
      let appended = try IMCoreRuntime.invoke(
        composition, "compositionByAppendingText:", [run]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "could not append text to the composition")
    }
    return appended
  }

  /// Attaches a Send Later date, which is what makes the message scheduled.
  ///
  /// MEASURED, after the obvious approach failed: building an `IMMessage` through the
  /// initializer that takes `scheduleType:scheduleState:` and sending it with
  /// `-[IMChat sendMessage:]` sends it IMMEDIATELY: the row lands with
  /// `schedule_type = 0`, `is_delivered = 1` and a delivery time of now. Whatever files a
  /// message as scheduled is not those two words on the message.
  ///
  /// This is Messages' own route instead. `-[CKComposition(IMSuperFormat)
  /// messageWithGUID:superFormatText:…]` (disassembled on 26.5.2) asks the composition for
  /// its `sendLaterPluginInfo`; when there is one it passes that info's `selectedDate` as
  /// the message's `time:` along with `scheduleType 2` / `scheduleState 1`, and when there
  /// is not it passes `[NSDate date]` and 0 / 0. So the date goes on the COMPOSITION, and
  /// `messagesFromComposition:` builds a scheduled message from it.
  static func setSendLater(_ composition: AnyObject, _ date: Date?) throws {
    guard let date else { return }
    let type: AnyClass = try IMCoreRuntime.requireClass(EvidenceClasses.sendLaterPluginInfo)
    let info = try IMCoreRuntime.create(
      type, "initWithSelectedDate:", [date as NSDate])
    try IMCoreRuntime.requireResponding(composition, to: "setSendLaterPluginInfo:")
    try IMCoreRuntime.invoke(composition, "setSendLaterPluginInfo:", [info])
  }

  /// An audio composition, which ChatKit builds differently.
  ///
  /// A voice note assembled as an ordinary attachment arrives as a playable file rather
  /// than as a waveform, so the dedicated constructor is not interchangeable.
  static func audio(path: String) throws -> AnyObject {
    let manager = try IMCoreRuntime.sharedInstance(ofClass: "CKMediaObjectManager")
    guard
      let media = try IMCoreRuntime.invoke(
        manager, "mediaObjectWithFileURL:filename:transcoderUserInfo:",
        [URL(fileURLWithPath: path) as NSURL, NSNull(), NSNull()]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "ChatKit would not accept \(path) as media")
    }
    let type: AnyClass = try IMCoreRuntime.requireClass("CKComposition")
    guard
      let composition = try IMCoreRuntime.invoke(
        type as AnyObject, "audioCompositionWithMediaObject:", [media]
      )
    else {
      throw PrivateAPIError.rejectedByMessages(reason: "could not build an audio composition")
    }
    return composition
  }

  /// Lets ChatKit finish preparing a media object before the message is sent.
  ///
  /// `CKMediaObjectManager` copies the file into Messages' container and links it on its
  /// own schedule, and the media reports `isFileURLFinalized:0 isFileDataReady:0` until it
  /// has. A message sent before that names a transfer with no bytes behind it, and the
  /// attachment is silently dropped; measured: the message arrives, `cache_has_attachments`
  /// stays 0, and no error is reported anywhere.
  ///
  /// **This is not sufficient on its own.** Measured with a 250ms settle in place, the
  /// message still arrives with `cache_has_attachments = 0` and no attachment row: even
  /// though the composition demonstrably carries the media and the built `IMMessage`
  /// carries its transfer GUID. So the loss is somewhere in `sendMessage:newComposition:`,
  /// not in how the composition is assembled. Kept because the unfinalized state is real
  /// and a send that races it cannot be correct either way; removing it would only hide
  /// one of the two problems.
  static func settle() async throws {
    try? await Task.sleep(for: .milliseconds(250))
  }

  /// A composition holding just this text. What an edit replaces a part with.
  static func withText(_ text: String) throws -> AnyObject {
    try appendingText(try empty(subject: nil), textRun(text, mention: nil))
  }

  static func setEffect(_ composition: AnyObject, _ effectID: String?) {
    guard let effectID, !effectID.isEmpty else { return }
    // An effect, best effort: the message still sends, without the effect.
    _ = try? IMCoreRuntime.invoke(composition, "setExpressiveSendStyleID:", [effectID])
  }
}
