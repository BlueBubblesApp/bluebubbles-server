//  HandleInterface+Reaching
//  Which service a first message to somebody should go out on, when the caller did not say.
//
//  **Asked once, when a chat is started, and never for a message to one that exists.** Asking
//  Apple is a network round trip, and an existing chat already knows its service, in
//  `service_name`. Its GUID does not say: macOS 26 and later spell every prefix `any`.
//
//  `POST /api/v1/chat/new` does not ask this. A request there that names no service means
//  iMessage, which is the contract, and a client checks with `handle/availability/imessage`.

import BBAppleScript
import BBCore
import BBIMessageModel
import Foundation

extension HandleInterface {

  /// How long starting a chat waits for Apple's answer before going ahead without it.
  static let reachingPatience: Duration = .seconds(5)

  /// The service to start a chat with exactly `addresses` on.
  ///
  /// 1. A chat they already share answers with its own service, and nothing is looked up.
  /// 2. Otherwise Apple is asked about each address. iMessage when all of them have it; SMS
  ///    when somebody does not and every address is a phone number.
  /// 3. With no helper to ask through, or no answer in time, iMessage: Messages is left to say
  ///    if it cannot deliver. Not knowing is never a reason to refuse a message or to send it
  ///    as SMS.
  ///
  /// - Throws: `InterfaceError.invalidRequest` when somebody has no iMessage and SMS cannot
  ///   reach everybody, because an address is an email. No service would deliver it.
  package func service(reaching addresses: [String]) async throws -> MessagingService {
    let people = addresses.map { AddressFormatter.shared.iMessageFormat($0) }
    if let known = try await sharedChatService(people) { return known }
    guard await door.isConnected(to: .messages) else { return .iMessage }

    let unreachable = try await withoutIMessage(people)
    guard !unreachable.isEmpty else { return .iMessage }
    guard people.allSatisfy({ !$0.contains("@") }) else {
      throw InterfaceError.invalidRequest(
        "\(unreachable.joined(separator: ", ")) cannot be reached on iMessage, and an email "
          + "address cannot get a text message, so nothing was sent. A phone number may work")
    }
    return .sms
  }

  /// Addresses as given and as Messages stores them, for matching one a person or a contact
  /// card wrote as `(202) 555-0143`.
  package static func spellings(of addresses: [String]) -> [String] {
    Set(addresses.flatMap { [$0, AddressFormatter.shared.iMessageFormat($0)] }).sorted()
  }

  /// The service of the newest chat with exactly these people, or nil when there is none.
  private func sharedChatService(_ people: [String]) async throws -> MessagingService? {
    let isGroup = Set(people).count > 1
    return try await chatReads.chats(
      matchingParticipants: people, normalize: { AddressFormatter.shared.iMessageFormat($0) }
    )
    // A group everybody else left has one participant, and is not the chat with them.
    .first { $0.isGroup == isGroup }
    .map { MessagingService.parse($0.serviceName) }
  }

  /// The people Apple says are not on iMessage. Empty when it did not answer for everybody.
  private func withoutIMessage(_ people: [String]) async throws -> [String] {
    do {
      return try await withTimeout(Self.reachingPatience) {
        try await withThrowingTaskGroup(of: (String, Bool).self) { group in
          for person in Set(people) {
            group.addTask {
              (person, try await availability(address: person, service: .iMessage))
            }
          }
          return try await group.reduce(into: []) { if !$1.1 { $0.append($1.0) } }.sorted()
        }
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // `withMessages` has logged a failed lookup. Not knowing is the documented answer.
      return []
    }
  }
}
