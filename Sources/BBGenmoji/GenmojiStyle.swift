//  GenmojiStyle
//  The Image Playground style that makes a Genmoji, found by its identifier.
//
//  `ImagePlaygroundStyle.emoji` is declared by the macOS 27 SDK and by no earlier one, while
//  the framework has exported it since macOS 15.4. Naming it would make Xcode 27 the oldest
//  toolchain this package builds with, and the pull request gate and the release build use an
//  older one. The style is `Codable` with its identifier as the whole of its encoding, so it is
//  decoded from that instead, the same way under every SDK: a build that named it only where it
//  could would ship a path no development build runs.

import Foundation
import ImagePlayground

@available(macOS 15.4, *)
extension ImagePlaygroundStyle {

  static let genmojiIdentifier = "emoji"

  /// The Genmoji style, or a refusal a person can read where Image Playground no longer
  /// answers to the identifier.
  static func genmoji() throws -> ImagePlaygroundStyle {
    do {
      let encoded = try JSONEncoder().encode(["id": genmojiIdentifier])
      return try JSONDecoder().decode(ImagePlaygroundStyle.self, from: encoded)
    } catch {
      throw GenmojiGenerationError.creationFailed(
        "Image Playground does not offer the Genmoji style on this macOS")
    }
  }
}
