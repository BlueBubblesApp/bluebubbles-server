//  ConversationPickerModel
//  The conversations a sheet offers, labeled with contact names, and what the search admits.
//
//  Two sheets choose from existing conversations: scheduling a message (one) and an access
//  token's send allowlist (several). Each read `chat.summaries(limit: 500)` through an identical
//  `private static func`, drew the read's state its own way, and only one of them applied
//  contact names; the token sheet rebuilt five hundred labeled rows on every evaluation of its
//  `body`. This is the one copy: `ConversationPicker` draws it, in either selection mode.
//
//  THE LOAD IS TWO PASSES, on purpose. The conversations first, as a `ScreenModel` read, so a
//  server that refused and a Mac with no conversations never arrive as the same empty array.
//  Then the contact names, AFTER the list is on screen: a few hundred indexed probes that
//  normally finish before anyone looks, but whatever they cost they must not hold the list
//  back, because an unlabeled list is a perfectly usable one. The rows are rebuilt at each of
//  those two points and nowhere else, since they are all that move them.

import BBInterfaces
import BlueBubblesAppCore
import Observation

@MainActor
@Observable
final class ConversationPickerModel {

  struct Doors {
    /// The conversations, most recent first; nil when the message database is not readable,
    /// which leaves the picker waiting rather than failed.
    let chats: @MainActor () async throws -> [ChatInterface.ChatSummary]?
    /// Address -> contact name for the addresses given. Throws when the address book cannot
    /// be asked.
    let contactNames: @MainActor ([String]) async throws -> [String: String]
  }

  private let doors: Doors
  /// Whether the account's chats with itself come first. For the access-token sheet, where
  /// that is the likely choice; not for scheduling, where Return takes the top row.
  private let listsSelfFirst: Bool

  /// The conversation read.
  let screen: ScreenModel<[ChatInterface.ChatSummary]>
  /// What is typed in the search box. Filtered live, with no debounce: the rows are already
  /// in memory and this is a substring match over at most five hundred of them.
  var search = ""
  /// Every conversation as a row, labeled. Built when its inputs change, not when it is read.
  private(set) var choices: [ConversationChoice] = []
  /// Address -> contact name, for the addresses these conversations are with. Empty when
  /// contact access was never granted, or when nobody in the list is in the address book.
  private(set) var contactNames: [String: String] = [:]

  init(doors: Doors, listsSelfFirst: Bool = false) {
    self.doors = doors
    self.listsSelfFirst = listsSelfFirst
    screen = ScreenModel { try await doors.chats() }
  }

  /// The rows the search admits.
  var filtered: [ConversationChoice] { ChatPickerNavigation.filter(choices, query: search) }

  /// What the picker draws; see `ConversationPickerContent`.
  var content: ConversationPickerContent {
    .content(for: screen.state, choices: choices, filtered: filtered, query: search)
  }

  /// The row for a GUID, searched across ALL conversations rather than the filtered ones: a
  /// selection stays a selection when the search that found it is typed over.
  func choice(for guid: String?) -> ConversationChoice? {
    guard let guid else { return nil }
    return choices.first { $0.guid == guid }
  }

  /// Where an arrow key moves a single selection; see `ChatPickerNavigation`.
  func selection(movedBy offset: Int, from selected: String?) -> String? {
    ChatPickerNavigation.selection(movedBy: offset, in: filtered, from: selected)
  }

  /// Reads the conversations, then labels them.
  func load() async {
    await screen.reload()
    rebuildChoices()

    let addresses = Array(Set((screen.state.value ?? []).flatMap(ConversationLabel.addresses(in:))))
    guard !addresses.isEmpty else { return }
    // Still `try?`, and deliberately: a name that could not be resolved falls back to the
    // formatted address, which is what the row shows anyway when contact access was never
    // granted. There is nothing here for a person to act on, unlike a list that could not
    // be read at all, which the screen reports.
    contactNames = (try? await doors.contactNames(addresses)) ?? [:]
    rebuildChoices()
  }

  private func rebuildChoices() {
    let rows = (screen.state.value ?? []).compactMap {
      ConversationChoice(for: $0, contactNames: contactNames)
    }
    choices =
      listsSelfFirst ? rows.filter(\.isWithSelf) + rows.filter { !$0.isWithSelf } : rows
  }
}

extension ConversationPickerModel.Doors {

  /// The server's conversations and address book: the most recent five hundred chats, and
  /// the names `ContactInterface` resolves for their participants.
  @MainActor
  static func conversations(on model: AppModel) -> Self {
    Self(
      chats: {
        guard let interfaces = await model.messaging.interfaces() else { return nil }
        return try await interfaces.chat.summaries(limit: 500)
      },
      contactNames: { addresses in
        guard let contacts = model.messaging.contactInterface else { return [:] }
        return try await contacts.reader.displayNames(for: addresses)
      })
  }
}
