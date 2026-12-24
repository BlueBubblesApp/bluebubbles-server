//  PollPayload
//  What is inside a poll's `payload_data`, and the JSON it carries.
//
//  A poll is an iMessage app message: `payload_data` is an `NSKeyedArchiver` graph of the
//  `MSMessage` the Polls extension sent, whose `URL` is a `data:` URL of base64 JSON. This
//  file walks the archive to that URL and to the `MSSession` UUID beside it, and decodes the
//  two JSON shapes (poll and vote). Everything here was read from real threads on macOS
//  26.5.2; `docs/POLLS.md` § 3 is the reference and this is its implementation.
//
//  The unarchiving is `AppMessagePayload`'s, and is secure against an allowlist; see its
//  header.

import Foundation

package enum PollPayload {

  /// The `MSMessage` fields a poll or vote archive carries that this server reads.
  package struct Envelope: Equatable, Sendable {
    /// The `data:` URL's decoded JSON body.
    package let json: Data
    /// The `MSSession` identifier, upper-case UUID string.
    package let sessionID: String?
  }

  /// The poll as its creator (or last editor) sent it.
  package struct Definition: Codable, Equatable, Sendable {
    package struct Option: Codable, Equatable, Sendable {
      package var optionIdentifier: String
      package var text: String
      package var attributedText: String?
      package var canBeEdited: Bool?
      package var creatorHandle: String?
    }
    package struct Item: Codable, Equatable, Sendable {
      package var title: String?
      package var creatorHandle: String?
      package var orderedPollOptions: [Option]
    }
    package var version: Int
    package var item: Item
  }

  /// One participant's complete selection.
  package struct Votes: Codable, Equatable, Sendable {
    package struct Vote: Codable, Equatable, Sendable {
      package var participantHandle: String?
      package var voteOptionIdentifier: String
    }
    package struct Item: Codable, Equatable, Sendable {
      package var votes: [Vote]
    }
    package var version: Int
    package var item: Item
  }

  /// Pulls the JSON and session out of an archive. Nil when the blob is not one of ours.
  ///
  /// The archive itself is every iMessage app's; see `AppMessagePayload`, which does the
  /// unarchiving. What is specific to Polls is that its `URL` body is base64 JSON.
  package static func envelope(from data: Data?) -> Envelope? {
    guard let app = AppMessagePayload.envelope(from: data), let url = app.url,
      let json = jsonBody(ofDataURL: url)
    else { return nil }
    return Envelope(json: json, sessionID: app.sessionID)
  }

  /// The base64 body of a `data:,…` URL: `AppPayloadURL` does the work, since Polls is
  /// only one of the apps that uses that shape.
  static func jsonBody(ofDataURL url: String) -> Data? { AppPayloadURL.decodeJSON(url) }

}
