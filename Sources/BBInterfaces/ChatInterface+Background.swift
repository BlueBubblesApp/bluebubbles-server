//  ChatInterface+Background
//  A conversation's wallpaper: what this Mac has of it, and asking Messages for the rest.
//
//  Reading needs no helper at all: `TranscriptBackground` reads the `-watchBackground` file
//  Messages caches, from the identifier in the chat's `properties`. Only the download is a
//  Private API call (`refetchBackground(guid:)`), and the daemon call it makes has no
//  completion, so a caller that wants to wait for the file is waited for HERE, by polling
//  the cache, rather than in whoever happened to ask. The app and the routes get the same
//  three answers: there is none, here it is, or it is set and not on this Mac yet.

import BBCore
import BBMedia
import BBRouteContract
import Foundation

extension ChatInterface {

  /// A conversation's background, as far as this Mac has it.
  package enum Background: Sendable {
    /// No wallpaper is set on the conversation.
    case none
    case available(TranscriptBackground.Asset)
    /// A wallpaper is set and this Mac has not downloaded it. Worth retrying, which `none`
    /// is not. `downloadRequested` says whether a download was asked for on the way past:
    /// false when the helper is not there to ask, which "retry shortly" would misrepresent.
    case notDownloaded(identifier: String, downloadRequested: Bool)
  }

  /// What `fetchBackground(guid:waitingUpTo:)` started.
  package struct BackgroundFetch: Sendable {
    /// The asset the conversation names, or nil when it names none.
    package let identifier: String?
    /// Whether the file is on this Mac by the time the wait ended.
    package let available: Bool
  }

  /// The longest a caller may wait for a download, in seconds. The value comes from a
  /// client, and an unbounded wait is a held connection.
  package static let longestBackgroundWait: Double = 30

  /// The background, without asking for anything.
  package func background(guid: String) async throws -> Background {
    try await subscription.require(.chatControls)
    let chat = try await row(guid: guid)
    switch TranscriptBackground.asset(for: chat.properties) {
    case .success(let asset): return .available(asset)
    case .failure(.none): return .none
    case .failure(.notDownloaded(let identifier)):
      return .notDownloaded(identifier: identifier, downloadRequested: false)
    }
  }

  /// The background, asking Messages for it when it is set and not here, and waiting up to
  /// `seconds` for the file to land.
  ///
  /// The download is best-effort: a refusal (no helper, a release with no backgrounds) is
  /// not a failed read, so it is reported as `downloadRequested: false` rather than thrown,
  /// and `withMessages` has logged it.
  package func background(guid: String, waitingUpTo seconds: Double) async throws -> Background {
    try await subscription.require(.chatControls)
    let chat = try await row(guid: guid)
    switch TranscriptBackground.asset(for: chat.properties) {
    case .success(let asset): return .available(asset)
    case .failure(.none): return .none
    case .failure(.notDownloaded(let identifier)):
      let requested: Bool
      do {
        try await refetchBackground(guid: chat.guid)
        requested = true
      } catch {
        requested = false
      }
      if let asset = await Self.waitForBackground(identifier: identifier, seconds: seconds) {
        return .available(asset)
      }
      return .notDownloaded(identifier: identifier, downloadRequested: requested)
    }
  }

  /// Asks Messages to download the background, then waits up to `seconds` for it.
  ///
  /// Unlike `background(guid:waitingUpTo:)`, a refused download is the caller's answer and
  /// is thrown: asking is the whole of what this was called for.
  package func fetchBackground(guid: String, waitingUpTo seconds: Double) async throws
    -> BackgroundFetch
  {
    try await subscription.require(.chatControls)
    let chat = try await row(guid: guid)
    try await refetchBackground(guid: chat.guid)
    guard let identifier = TranscriptBackground.identifier(in: chat.properties) else {
      return BackgroundFetch(identifier: nil, available: false)
    }
    let available =
      await Self.waitForBackground(identifier: identifier, seconds: seconds) != nil
      || TranscriptBackground.asset(identifier: identifier) != nil
    return BackgroundFetch(identifier: identifier, available: available)
  }

  /// Polls the cache for an asset that is being downloaded.
  ///
  /// Polling, because the arrival of the file is the only completion available: the daemon
  /// call returns immediately and `__kIMChatTranscriptBackgroundChangedNotification` is a
  /// rung-1 event the helper does not forward yet. Zero, the default a route passes, does
  /// not wait at all, so a plain read stays fast.
  static func waitForBackground(
    identifier: String, seconds: Double, interval: Duration = .milliseconds(250)
  ) async -> TranscriptBackground.Asset? {
    let seconds = min(max(seconds, 0), longestBackgroundWait)
    guard seconds > 0 else { return nil }
    do {
      let found = try await BBCore.poll(.every(interval), within: .seconds(seconds)) { _ in
        TranscriptBackground.asset(identifier: identifier)
      }
      if let found { return found }
    } catch {
      // Canceled: the request has gone, and there is nobody to answer.
      return nil
    }
    // One last look at the deadline, so a file that landed during the final wait counts.
    return TranscriptBackground.asset(identifier: identifier)
  }

  // MARK: - Projections

  /// `GET :guid/background/info`: everything about the background except the bytes.
  ///
  /// `luminance` is the one a client actually needs: it is what Messages tints its own
  /// bubbles by, so a client rendering a transcript over this image needs it to keep text
  /// legible. `available: false` WITH an identifier is the "set but not here" case, which a
  /// client can act on; with a null identifier it is "there is no background", which it
  /// cannot.
  ///
  /// One of the route's two declared shapes (`ResponseDeclaration.chatBackgroundInfo`).
  package static func serialize(_ background: Background) -> any ResponseShape {
    switch background {
    case .available(let asset):
      ChatBackgroundAvailableResponse(
        identifier: asset.identifier, contentType: asset.contentType,
        byteSize: asset.imageData.count, luminance: asset.luminance,
        isHighKey: asset.isHighKey, extensionIdentifier: asset.extensionIdentifier)
    case .none:
      ChatBackgroundMissingResponse(identifier: nil)
    case .notDownloaded(let identifier, _):
      ChatBackgroundMissingResponse(identifier: identifier)
    }
  }

  /// `POST :guid/background/fetch`: what was asked for, and whether it has arrived.
  package static func serialize(_ fetch: BackgroundFetch) -> ChatBackgroundFetchResponse {
    ChatBackgroundFetchResponse(identifier: fetch.identifier, available: fetch.available)
  }
}
