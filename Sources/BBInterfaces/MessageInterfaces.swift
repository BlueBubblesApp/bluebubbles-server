//  MessageInterfaces
//  The message family: six interfaces over one reader, built from one set of dependencies.
//
//  Each member declares the helper roles it calls and no others, so a test double for one is
//  sized to that one. What they share is the `MessageReader`, held rather than rebuilt,
//  because it carries the attachment-metadata cache. This type is how the composition root
//  and a test build all six at once without building six readers.
//
//  The convenience initializer takes a helper satisfying all six members' roles, which every
//  real client does (`any PrivateAPI` refines them all). A test that wants a narrow double
//  for ONE member builds that member directly over a reader instead; the narrowing is on the
//  members, and nothing here undoes it.

import BBAppleScript
import BBEvents
import BBIMessage
import BBLicenseModel
import BBPrivateAPI
import BBPrivateAPIContract
import BBSerialization
import Foundation
import Logging

package struct MessageInterfaces: Sendable {
  package let reader: MessageReader
  package let sender: MessageSender
  package let editor: MessageEditor
  package let sendLater: SendLaterInterface
  package let polls: PollInterface
  package let appBalloons: AppBalloonInterface

  /// The roles the six members call between them.
  package typealias Helper = any PrivateAPIConnection & MessageSending & MessageMutation
    & MessageQuerying & ScheduledMessaging & PollControl

  /// - Parameter osMajorVersion: the macOS this server is running on, for the feature gates
  ///   that depend on it. Injected rather than read at the point of use, for the reason
  ///   `SchemaProfile.detect` takes it as a parameter: a gate that consults `ProcessInfo`
  ///   directly cannot be tested for either answer, only for whichever one the host happens
  ///   to give. Deliberately NOT taken from `SchemaProfile`, which refuses to hold an OS
  ///   version: a restored database can disagree with the running system, and this is the
  ///   question of what the running system can DO.
  package init(
    subscription: SubscriptionGate,
    chatDatabase: ChatDatabase,
    serializer: MessageSerializer,
    privateAPI: Helper? = nil,
    staging: AttachmentStaging,
    appleScript: AppleScriptMessageSender,
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    events: EventBus? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    let reader = MessageReader(chatDatabase: chatDatabase, serializer: serializer)
    self.init(
      reader: reader,
      sender: MessageSender(
        subscription: subscription, reader: reader, privateAPI: privateAPI, staging: staging,
        appleScript: appleScript,
        osMajorVersion: osMajorVersion, events: events, logger: logger),
      editor: MessageEditor(
        reader: reader, privateAPI: privateAPI, osMajorVersion: osMajorVersion, events: events,
        logger: logger),
      sendLater: SendLaterInterface(
        subscription: subscription, reader: reader, privateAPI: privateAPI,
        osMajorVersion: osMajorVersion, logger: logger),
      polls: PollInterface(
        subscription: subscription, reader: reader, privateAPI: privateAPI,
        osMajorVersion: osMajorVersion, events: events,
        logger: logger),
      appBalloons: AppBalloonInterface(
        subscription: subscription, reader: reader, privateAPI: privateAPI, staging: staging,
        events: events, logger: logger)
    )
  }

  package init(
    reader: MessageReader,
    sender: MessageSender,
    editor: MessageEditor,
    sendLater: SendLaterInterface,
    polls: PollInterface,
    appBalloons: AppBalloonInterface
  ) {
    self.reader = reader
    self.sender = sender
    self.editor = editor
    self.sendLater = sendLater
    self.polls = polls
    self.appBalloons = appBalloons
  }
}
