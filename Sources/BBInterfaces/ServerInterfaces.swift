//  ServerInterfaces
//  The interfaces that read the message database, as one value.
//
//  Split out of `HandlerCapabilities` when the handler and interface layers became separate
//  targets: the capability protocols describe what a HANDLER may reach, and belong with the
//  handlers, but this bundle is the interfaces layer's own type and every capability that
//  vends it needs to name it from below.

import BBIMessage
import BBSerialization
import Foundation

/// The domain interfaces that read the message database.
///
/// One value rather than a parameter per interface, and all-or-nothing on purpose: every
/// interface in here reads chat.db, so handing back a half-built set would move the failure
/// from a clear "no access" to a confusing empty result on every route.
///
/// `AdminInterface` and `ScheduleInterface` are deliberately NOT in here, and nor is
/// `ContactInterface` (`ContactInterfaceProviding`): none of them reads chat.db, and a member
/// of this bundle is refused whenever chat.db is unreadable.
package struct ServerInterfaces: Sendable {
  /// The message read path. The message family's other five are beside it, flattened, so a
  /// handler names the one it calls (`interfaces.sender.sendText`) and nothing else.
  package let message: MessageReader
  package let sender: MessageSender
  package let editor: MessageEditor
  package let sendLater: SendLaterInterface
  package let polls: PollInterface
  package let appBalloons: AppBalloonInterface
  package let chat: ChatInterface
  package let handle: HandleInterface
  package let attachment: AttachmentInterface

  package init(
    message: MessageInterfaces,
    chat: ChatInterface,
    handle: HandleInterface,
    attachment: AttachmentInterface
  ) {
    self.message = message.reader
    self.sender = message.sender
    self.editor = message.editor
    self.sendLater = message.sendLater
    self.polls = message.polls
    self.appBalloons = message.appBalloons
    self.chat = chat
    self.handle = handle
    self.attachment = attachment
  }
}
