//  ReferenceMessages
//  The error DETAIL strings, transcribed from the reference's routers.
//
//  `SuccessMessages` did this for the envelope's `message` on the success path and the same
//  argument applies here: the strings are data copied from another codebase, they belong
//  somewhere they can be reviewed against it on one screen, and a call site that invents its
//  own is a divergence no compiler will mention.
//
//  This is `error.message`, the DETAIL, not the envelope's `message`. That one is a
//  sentence chosen by the error type; see `BBHTTPAPI/HTTPErrors.swift` for the distinction.
//
//  Why the identifiers are not interpolated in, even though "no chat with GUID any;-;…"
//  would be the better diagnostic: clients display this string and some match on it, and the
//  reference has sent these exact words for years. The GUID a client wanted is the GUID it
//  sent.
//
//  Transcribed from the reference's v1 routers. Anything with no entry below has no
//  counterpart there; the scheduled-message routes, for instance, never 404 in the reference
//  at all.

import Foundation

package enum ReferenceMessages {

  // Chats: one string for all ten of the reference's chat lookups.
  package static let chatNotFound = "Chat does not exist!"
  package static let chatIconNotFound = "Unable to find icon for the selected chat"
  /// From the reference's request validation, not its route handler: an absent or zero-byte
  /// `icon` part is refused with it.
  package static let chatIconNotProvided = "Icon not provided or was empty!"

  // Messages
  package static let messageNotFound = "Message does not exist!"
  package static let embeddedMediaNotFound = "No embedded media found!"

  // Attachments
  package static let attachmentNotFound = "Attachment does not exist!"
  /// The row exists and the file behind it does not: a purge to iCloud, usually.
  package static let attachmentNotOnDisk = "Attachment does not exist in disk!"
  package static let attachmentNotAnImage = "Attachment is not an image!"
  package static let livePhotoNotFound = "Live photo does not exist for this attachment!"
  /// From the reference's request validation: an absent or zero-byte `chunk` part, then an
  /// index past the end, is refused with these.
  package static let chunkNotProvided = "Chunk not provided or was empty!"
  package static let chunkIndexOutOfRange =
    "Chunk index cannot be greater than or equal to total chunks!"

  /// The message-ACTION routes' refusals. All three are 400s in the reference, not 404s:
  /// `react`, `edit`, `unsend` and `notify` open with a `BadRequest`, and a client that
  /// branches on the status has been seeing 400 for a missing message for years.
  package static let selectedMessageMissing = "Selected message does not exist!"
  package static let associatedChatMissing = "Associated chat not found!"

  // Handles
  package static let handleNotFound = "Handle not found!"

  // Webhooks
  package static let webhookNotFound = "Webhook does not exist!"

  // FCM
  package static let googleServicesNotFound = "Google Services file not found."
}
