//  ScheduleDraft
//  What the schedule sheet is filling in, and what Save does with it.
//
//  The sheet held this as nine separate `@State` values beside the six that are the sheet's
//  own business (the conversation list, the search, a save in flight), and the decisions over
//  them (whether the form is complete, which GUID it is aimed at, what the request carries,
//  how far a recurrence may skip) were private to the view, where a test cannot reach them.
//  A message scheduled wrong is found out hours later, at send time, with the person who
//  scheduled it gone: those rules are the ones that most need asserting.
//
//  So the form is one value, and the view binds into it and decides nothing. See
//  `ScheduleDraftTests`.

import BBCore
import BBInterfaces
import Foundation

package struct ScheduleDraft: Equatable {

  /// Who the message goes to. The case is the identity; `title` is what the picker shows.
  package enum Recipient: CaseIterable, Identifiable, Hashable {
    case existingChat, address
    package var id: Self { self }
    package var title: String {
      switch self {
      case .existingChat: "A conversation"
      case .address: "An address"
      }
    }
  }

  /// How many periods a recurrence may skip. Weekly at 52 is a year, which is as far as the
  /// control needs to reach.
  package static let intervalRange = 1...52

  /// How far ahead a new draft's send time starts. A default of "right now" is already in the
  /// past by the time the sheet is filled in, and `create` rejects a past time rather than
  /// sending immediately.
  package static let defaultLead: TimeInterval = 900

  package var recipient: Recipient = .existingChat
  /// The conversation picked from the list; nil until one is. Used when `recipient` is
  /// `.existingChat`. Optional rather than an empty string, so "none chosen" is not a GUID
  /// value a request could carry.
  package var selectedChatGUID: String?
  /// A typed address, and the service to reach it on. Used when `recipient` is `.address`.
  package var address = ""
  package var service = "iMessage"
  package var message = ""
  package var sendAt: Date {
    didSet { if endDate < sendAt { endDate = sendAt } }
  }
  package var repeats: ScheduleRecurrence = .never
  /// Clamped into `intervalRange` as it is written. The stepper is bounded and the text field
  /// beside it is not, so a 0 or a negative could be typed and was quietly turned into 1 at
  /// save time: the value sent was not the value on screen.
  package var every = 1 {
    didSet {
      let clamped = min(max(every, Self.intervalRange.lowerBound), Self.intervalRange.upperBound)
      if clamped != every { every = clamped }
    }
  }

  /// Whether a repeating message stops on `endDate` rather than running until canceled.
  package var hasEnd = false
  /// The last day it may be sent on. Never before `sendAt`, which moves it along.
  package var endDate: Date

  /// How far past the first send the end date starts, when one is asked for.
  package static let defaultRun: TimeInterval = 30 * 86_400

  package init(now: Date = Date()) {
    sendAt = now.addingTimeInterval(Self.defaultLead)
    endDate = sendAt.addingTimeInterval(Self.defaultRun)
  }

  /// The moment the series ends: the close of `endDate`, so a send on that day still goes.
  package var endsAt: Date? {
    guard repeats != .never, hasEnd else { return nil }
    let day = Calendar.current.dateInterval(of: .day, for: endDate)
    return day?.end.addingTimeInterval(-1) ?? endDate
  }

  /// The GUID a typed address becomes. Shown on the sheet rather than assembled invisibly:
  /// if this is wrong it fails at send time, and the person is not there to see it.
  ///
  /// Built through `ChatGUID`, the one place that knows the shape, and with the service the
  /// person chose. A constructed GUID is safe to aim at whichever prefix the Mac's own rows
  /// carry (`any` on macOS 26 and later): every lookup goes through `ChatGUID.matchPlan()`,
  /// which finds the `any;` row too. A chosen SMS service is honored, never swapped for
  /// iMessage: a Mac with no SMS conversation for the address refuses the send.
  package var composedGUID: String {
    ChatGUID(
      servicePrefix: service, separator: .direct,
      address: address.trimmingCharacters(in: .whitespaces)
    ).description
  }

  /// Whether there is a typed address to show `composedGUID` for.
  package var hasAddress: Bool { !address.trimmingCharacters(in: .whitespaces).isEmpty }

  /// The chat the message is aimed at, whichever way it was chosen; nil while there is none:
  /// no conversation picked, or no address typed.
  package var targetGUID: String? {
    switch recipient {
    case .existingChat: selectedChatGUID
    case .address: hasAddress ? composedGUID : nil
    }
  }

  /// Whether Save can be pressed: there is something to say and somewhere to send it.
  package var canSave: Bool { request != nil }

  /// What `ScheduleInterface.create` is asked to store: the same record a client's
  /// `POST /api/v1/message/schedule` becomes, so the sheet and a client schedule the same way.
  ///
  /// `method` is AppleScript, which is what the reference defaults a send to when none is
  /// named. The payload has to name one, because the reference's scheduled-message validator
  /// requires it and so does `ScheduleInterface`, and the sheet offers no choice of backend.
  ///
  /// Nil until the draft can be saved, so a request with no destination cannot be built.
  package var request: ScheduleInterface.NewMessage? {
    guard let targetGUID, !message.trimmingCharacters(in: .whitespaces).isEmpty else {
      return nil
    }
    return ScheduleInterface.NewMessage(
      payload: .init(chatGUID: targetGUID, message: message, method: .appleScript),
      scheduledFor: sendAt,
      schedule: repeats.interval.map {
        ScheduleInterface.Recurrence(.init($0, every: every, endsAt: endsAt))
      }
    )
  }
}
